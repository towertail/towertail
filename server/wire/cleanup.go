package wire

import (
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"
)

// CleanupPlan is a disk cleanup plan as the apps see it (docs/wire.md
// §3.5). A plan deletes nothing. A draft has the state draft and no id,
// created_ts or expires_ts.
type CleanupPlan struct {
	ID     uuid.UUID `json:"id,omitzero"`
	NodeID uuid.UUID `json:"node_id"`
	JobID  uuid.UUID `json:"job_id"`
	// State is draft, pending, ordered, done, dismissed or expired.
	State string `json:"state"`
	// Source is user, ai or rules. Empty for a draft.
	Source      string            `json:"source,omitempty"`
	RequestedBy *uuid.UUID        `json:"requested_by,omitempty"`
	Client      string            `json:"client,omitempty"`
	Note        string            `json:"note,omitempty"`
	Digest      string            `json:"digest"`
	TotalBytes  int64             `json:"total_bytes"`
	Items       []CleanupPlanItem `json:"items"`
	Skipped     []CleanupPlanSkip `json:"skipped"`
	// ScanFinishedTS is the finish time of the scan job.
	ScanFinishedTS time.Time  `json:"scan_finished_ts"`
	CreatedTS      time.Time  `json:"created_ts,omitzero"`
	ExpiresTS      time.Time  `json:"expires_ts,omitzero"`
	UpdatedTS      time.Time  `json:"updated_ts,omitzero"`
	DismissedBy    *uuid.UUID `json:"dismissed_by,omitempty"`
	OrderID        *uuid.UUID `json:"order_id,omitempty"`
}

// CleanupPlanItem is one row of a plan. The digest covers id, action,
// path, glob, bytes, fp and params. Blocked is a reason; a blocked item
// cannot go into an order.
type CleanupPlanItem struct {
	ID      string             `json:"id"`
	RecID   string             `json:"rec_id"`
	Label   string             `json:"label"`
	Group   string             `json:"group"`
	Kind    string             `json:"kind,omitempty"`
	Regen   string             `json:"regen,omitempty"`
	Action  string             `json:"action"`
	Path    string             `json:"path"`
	Glob    string             `json:"glob,omitempty"`
	Bytes   int64              `json:"bytes"`
	FP      schema.Fingerprint `json:"fp"`
	Params  map[string]int64   `json:"params,omitempty"`
	Blocked string             `json:"blocked,omitempty"`
}

// CleanupPlanSkip is a rec that the plan leaves out. Reason is elevated
// (needs root: copy the command), no_items (older sampler or a tool rec
// with no size), review (a review rec that was not chosen),
// not_selected or bad_item.
type CleanupPlanSkip struct {
	RecID  string `json:"rec_id"`
	Label  string `json:"label"`
	Path   string `json:"path"`
	Bytes  int64  `json:"bytes"`
	Reason string `json:"reason"`
}

// CleanupDraftRequest is the body of POST /v1/nodes/{id}/cleanup-plans/draft.
// No job_id takes the newest finished full scan.
type CleanupDraftRequest struct {
	JobID   *uuid.UUID `json:"job_id,omitempty"`
	RecIDs  []string   `json:"rec_ids,omitempty"`
	ItemIDs []string   `json:"item_ids,omitempty"`
	Review  bool       `json:"review,omitempty"`
}

// CleanupPlanRequest is the body of POST /v1/nodes/{id}/cleanup-plans. A
// digest that is not empty must match the digest of a new build, else 409.
type CleanupPlanRequest struct {
	CleanupDraftRequest
	Digest string `json:"digest,omitempty"`
	Note   string `json:"note,omitempty"`
	// Client is web, mac or windows. Other values give api.
	Client string `json:"client,omitempty"`
}

// CleanupPlanReply is the reply of POST /v1/nodes/{id}/cleanup-plans.
// Same is true when a pending plan with the same digest was there already.
type CleanupPlanReply struct {
	Plan CleanupPlan `json:"plan"`
	Same bool        `json:"same"`
}

// CleanupPlanList is the body of GET /v1/nodes/{id}/cleanup-plans.
type CleanupPlanList struct {
	Plans []CleanupPlan `json:"plans"`
}
