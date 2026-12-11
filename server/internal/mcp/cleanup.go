package mcp

import (
	"context"
	"errors"
	"strings"

	"github.com/google/uuid"
	sdk "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/towertail/towertail/server/internal/cleanup"
	"github.com/towertail/towertail/server/store"
)

// CleanupPlans is the part of cleanup.Manager that the tools use. It has
// no method that approves a plan or orders a delete.
type CleanupPlans interface {
	Draft(ctx context.Context, orgID, nodeID uuid.UUID, jobID *uuid.UUID, sel cleanup.Selection) (cleanup.Plan, error)
	Request(ctx context.Context, orgID, nodeID uuid.UUID, r cleanup.Request) (cleanup.Plan, bool, error)
}

// PlanDiskCleanupIn is the input of plan_disk_cleanup.
type PlanDiskCleanupIn struct {
	Host    string   `json:"host" jsonschema:"host ID or name"`
	JobID   string   `json:"job_id,omitempty" jsonschema:"scan job ID. Default: the newest finished full scan."`
	RecIDs  []string `json:"rec_ids,omitempty" jsonschema:"recommendation IDs of disk_scans to add. Review recommendations go in only when named here or with review."`
	ItemIDs []string `json:"item_ids,omitempty" jsonschema:"item IDs: plan only these items. Give the same item_ids to request_cleanup_approval."`
	Review  bool     `json:"review,omitempty" jsonschema:"add all review recommendations. Default false: safe recommendations only."`
}

// CleanupItemOut is one item of a plan.
type CleanupItemOut struct {
	ID      string `json:"id"`
	RecID   string `json:"rec_id"`
	Label   string `json:"label"`
	Group   string `json:"group"`
	Kind    string `json:"kind,omitempty"`
	Regen   string `json:"regen,omitempty"`
	Action  string `json:"action"`
	Path    string `json:"path"`
	Glob    string `json:"glob,omitempty"`
	Bytes   int64  `json:"bytes"`
	Blocked string `json:"blocked,omitempty"`
}

// CleanupSkipOut is a recommendation that the plan leaves out.
type CleanupSkipOut struct {
	RecID  string `json:"rec_id"`
	Label  string `json:"label"`
	Bytes  int64  `json:"bytes"`
	Reason string `json:"reason"`
}

// PlanDiskCleanupOut is the output of plan_disk_cleanup.
type PlanDiskCleanupOut struct {
	Host         string           `json:"host"`
	HostID       string           `json:"host_id"`
	JobID        string           `json:"job_id"`
	ScanFinished string           `json:"scan_finished"`
	Digest       string           `json:"digest"`
	TotalBytes   int64            `json:"total_bytes"`
	Items        []CleanupItemOut `json:"items"`
	Skipped      []CleanupSkipOut `json:"skipped"`
	Next         string           `json:"next"`
}

const planNext = "Nothing is deleted. To ask an admin, call request_cleanup_approval with the item_ids and the digest of this result. An admin approves on a device with a passkey. Skipped items with reason elevated need root: disk_scans gives their command to copy."

func (s *Server) planDiskCleanup(ctx context.Context, _ *sdk.CallToolRequest, in PlanDiskCleanupIn) (*sdk.CallToolResult, PlanDiskCleanupOut, error) {
	c, err := callerOf(ctx)
	if err != nil {
		return nil, PlanDiskCleanupOut{}, err
	}
	if s.cleanup == nil {
		return nil, PlanDiskCleanupOut{}, badf("cleanup plans are off")
	}
	node, err := s.requireHost(ctx, c.Token.OrgID, in.Host)
	if err != nil {
		return nil, PlanDiskCleanupOut{}, s.toolError("plan_disk_cleanup", err)
	}
	jobID, err := optionalJob(in.JobID)
	if err != nil {
		return nil, PlanDiskCleanupOut{}, err
	}
	p, err := s.cleanup.Draft(ctx, c.Token.OrgID, node.ID, jobID, cleanup.Selection{RecIDs: in.RecIDs, ItemIDs: in.ItemIDs, Review: in.Review})
	if err != nil {
		return nil, PlanDiskCleanupOut{}, s.cleanupError("plan_disk_cleanup", node, err)
	}
	out := PlanDiskCleanupOut{
		Host: node.DisplayName, HostID: node.ID.String(), JobID: p.JobID.String(), ScanFinished: ts(p.ScanFinishedTS),
		Digest: p.Digest, TotalBytes: p.TotalBytes, Items: make([]CleanupItemOut, 0, len(p.Items)), Skipped: make([]CleanupSkipOut, 0, len(p.Skipped)), Next: planNext,
	}
	for _, it := range p.Items {
		out.Items = append(out.Items, CleanupItemOut{ID: it.ID, RecID: it.RecID, Label: it.Label, Group: it.Group, Kind: it.Kind, Regen: it.Regen, Action: it.Action, Path: it.Path, Glob: it.Glob, Bytes: it.Bytes, Blocked: it.Blocked})
	}
	for _, sk := range p.Skipped {
		out.Skipped = append(out.Skipped, CleanupSkipOut{RecID: sk.RecID, Label: sk.Label, Bytes: sk.Bytes, Reason: sk.Reason})
	}
	return nil, out, nil
}

// RequestCleanupApprovalIn is the input of request_cleanup_approval.
type RequestCleanupApprovalIn struct {
	Host    string   `json:"host" jsonschema:"host ID or name"`
	JobID   string   `json:"job_id,omitempty" jsonschema:"the job_id of plan_disk_cleanup. Default: the newest finished full scan."`
	ItemIDs []string `json:"item_ids" jsonschema:"the item IDs to ask for, from plan_disk_cleanup"`
	Digest  string   `json:"digest" jsonschema:"the digest of plan_disk_cleanup for these item_ids"`
	Note    string   `json:"note,omitempty" jsonschema:"short reason for the admin, 500 bytes at most"`
}

// CleanupPlanOut is a stored plan.
type CleanupPlanOut struct {
	ID         string `json:"id"`
	State      string `json:"state"`
	JobID      string `json:"job_id"`
	Digest     string `json:"digest"`
	Items      int    `json:"items"`
	TotalBytes int64  `json:"total_bytes"`
	Created    string `json:"created"`
	Expires    string `json:"expires"`
}

// RequestCleanupApprovalOut is the output of request_cleanup_approval.
// Same is true when the same plan waited already.
type RequestCleanupApprovalOut struct {
	Host   string         `json:"host"`
	HostID string         `json:"host_id"`
	Plan   CleanupPlanOut `json:"plan"`
	Same   bool           `json:"same,omitempty"`
	Change Change         `json:"change"`
}

func (s *Server) requestCleanupApproval(ctx context.Context, _ *sdk.CallToolRequest, in RequestCleanupApprovalIn) (*sdk.CallToolResult, RequestCleanupApprovalOut, error) {
	w, err := s.begin(ctx, "request_cleanup_approval", needAlerts)
	if err != nil {
		return nil, RequestCleanupApprovalOut{}, err
	}
	out, err := w.requestCleanupApproval(ctx, in)
	return nil, out, w.done(out.Change, err)
}

func (w *writeCall) requestCleanupApproval(ctx context.Context, in RequestCleanupApprovalIn) (RequestCleanupApprovalOut, error) {
	s := w.s
	if s.cleanup == nil {
		return RequestCleanupApprovalOut{}, badf("cleanup plans are off")
	}
	if len(in.ItemIDs) == 0 || strings.TrimSpace(in.Digest) == "" {
		return RequestCleanupApprovalOut{}, badf("item_ids and digest are required: call plan_disk_cleanup first")
	}
	node, err := s.requireHost(ctx, w.actor.OrgID, in.Host)
	if err != nil {
		return RequestCleanupApprovalOut{}, err
	}
	jobID, err := optionalJob(in.JobID)
	if err != nil {
		return RequestCleanupApprovalOut{}, err
	}
	by := w.actor.By
	p, same, err := s.cleanup.Request(ctx, w.actor.OrgID, node.ID, cleanup.Request{
		JobID: jobID, Selection: cleanup.Selection{ItemIDs: in.ItemIDs}, Digest: in.Digest,
		Source: cleanup.SourceAI, By: &by, Client: store.ClientAI, Note: in.Note,
	})
	if err != nil {
		return RequestCleanupApprovalOut{}, s.cleanupError("request_cleanup_approval", node, err)
	}
	out := RequestCleanupApprovalOut{
		Host: node.DisplayName, HostID: node.ID.String(), Same: same, Change: newChange(hostChangeTarget(node)),
		Plan: CleanupPlanOut{
			ID: p.ID.String(), State: string(p.State), JobID: p.JobID.String(), Digest: p.Digest, Items: len(p.Items),
			TotalBytes: p.TotalBytes, Created: ts(p.CreatedTS), Expires: ts(p.ExpiresTS),
		},
	}
	out.Change.Fields = append(out.Change.Fields, ChangeField{Target: node.ID.String(), Path: "cleanup_plan", After: p.ID.String()})
	return out, nil
}

func optionalJob(text string) (*uuid.UUID, error) {
	if strings.TrimSpace(text) == "" {
		return nil, nil
	}
	id, err := uuid.Parse(strings.TrimSpace(text))
	if err != nil {
		return nil, badf("job_id must be a scan job ID")
	}
	return &id, nil
}

// cleanupError gives the tool error of a failed plan call.
func (s *Server) cleanupError(tool string, node store.Node, err error) error {
	switch {
	case errors.Is(err, cleanup.ErrPlan):
		return badf("cleanup plans need a paid plan (Solo or Team)")
	case errors.Is(err, cleanup.ErrNoScan):
		return badf("host %s has no finished full disk scan: call start_disk_scan, then plan_disk_cleanup again", node.DisplayName)
	case errors.Is(err, cleanup.ErrNoItems):
		return badf("the selection has no items to plan on host %s. Items that need root stay a command to copy (disk_scans). A sampler older than 1.11.0 gives no items.", node.DisplayName)
	case errors.Is(err, cleanup.ErrDigest):
		return badf("the plan changed: call plan_disk_cleanup again")
	case errors.Is(err, cleanup.ErrTooMany):
		return badf("host %s has %d plans that wait for an admin. Ask an admin to approve or dismiss them.", node.DisplayName, cleanup.MaxPending)
	case errors.Is(err, cleanup.ErrBadInput):
		return &inputError{msg: strings.TrimPrefix(err.Error(), "cleanup: ")}
	case errors.Is(err, store.ErrNotFound):
		return errScanNotFound
	}
	return s.toolError(tool, err)
}
