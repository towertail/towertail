// Package cleanup makes disk cleanup plans from stored scan results
// (docs/wire.md §3.5). A plan deletes nothing. Only a later signed order
// can delete, and no code of this package makes one.
package cleanup

import (
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/wire"
)

// State is the state of a plan.
type State string

const (
	StatePending   State = "pending"
	StateOrdered   State = "ordered"
	StateDone      State = "done"
	StateDismissed State = "dismissed"
	StateExpired   State = "expired"
	// StateDraft is the state of a plan that is not stored.
	StateDraft State = "draft"
)

// Final is true for a state that does not change.
func (s State) Final() bool {
	return s == StateDone || s == StateDismissed || s == StateExpired
}

// Sources of a plan.
const (
	SourceUser  = "user"
	SourceAI    = "ai"
	SourceRules = "rules"
)

// Reasons of a Skip.
const (
	SkipElevated    = "elevated"
	SkipNoItems     = "no_items"
	SkipReview      = "review"
	SkipNotSelected = "not_selected"
	SkipBadItem     = "bad_item"
)

// PlanTTL is the time after which a pending plan expires.
const PlanTTL = 7 * 24 * time.Hour

// FinalTTL is the time that the store keeps a plan in a final state.
const FinalTTL = 30 * 24 * time.Hour

// MaxPending is the limit of pending plans for each node.
const MaxPending = 20

// MaxNoteLen is the limit of a note, in bytes.
const MaxNoteLen = 500

var (
	// ErrNoItems: the selection holds no item.
	ErrNoItems = errors.New("cleanup: the plan has no items")
	// ErrNoScan: the node has no done full scan.
	ErrNoScan = errors.New("cleanup: no finished full disk scan")
	// ErrDigest: the digest of the caller does not match a new build.
	ErrDigest = errors.New("cleanup: the scan or the items changed; make the plan again")
	// ErrPlan: the plan of the org has no disk care.
	ErrPlan = errors.New("cleanup: cleanup plans need a paid plan")
	// ErrFinal: a change to a plan that is not pending.
	ErrFinal = errors.New("cleanup: the plan is not pending")
	// ErrBadInput: an unknown rec or item id, or a bad request.
	ErrBadInput = errors.New("cleanup: bad input")
	// ErrTooMany: the node has MaxPending pending plans.
	ErrTooMany = errors.New("cleanup: too many pending plans for the node")
)

// Item is one row of a plan. Blocked is a reason text. A blocked item
// cannot go into an order.
type Item struct {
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

func (it Item) schema() schema.CleanupItem {
	return schema.CleanupItem{ID: it.ID, Action: it.Action, Path: it.Path, Glob: it.Glob, Bytes: it.Bytes, FP: it.FP, Params: it.Params}
}

// Skip is a rec that the plan leaves out.
type Skip struct {
	RecID  string `json:"rec_id"`
	Label  string `json:"label"`
	Path   string `json:"path"`
	Bytes  int64  `json:"bytes"`
	Reason string `json:"reason"`
}

// Plan is a list of items from one stored scan result.
type Plan struct {
	ID             uuid.UUID  `json:"id"`
	OrgID          uuid.UUID  `json:"org_id"`
	NodeID         uuid.UUID  `json:"node_id"`
	JobID          uuid.UUID  `json:"job_id"`
	State          State      `json:"state"`
	Source         string     `json:"source"`
	RequestedBy    *uuid.UUID `json:"requested_by,omitempty"`
	Client         string     `json:"client,omitempty"`
	Note           string     `json:"note,omitempty"`
	Items          []Item     `json:"items"`
	Skipped        []Skip     `json:"skipped"`
	TotalBytes     int64      `json:"total_bytes"`
	Digest         string     `json:"digest"`
	ScanFinishedTS time.Time  `json:"scan_finished_ts"`
	CreatedTS      time.Time  `json:"created_ts"`
	ExpiresTS      time.Time  `json:"expires_ts"`
	UpdatedTS      time.Time  `json:"updated_ts"`
	DismissedBy    *uuid.UUID `json:"dismissed_by,omitempty"`
	OrderID        *uuid.UUID `json:"order_id,omitempty"`
}

// Wire gives the plan as the apps see it. Times have a precision of one second.
func (p Plan) Wire() wire.CleanupPlan {
	sec := func(t time.Time) time.Time {
		if t.IsZero() {
			return t
		}
		return t.UTC().Truncate(time.Second)
	}
	out := wire.CleanupPlan{
		ID: p.ID, NodeID: p.NodeID, JobID: p.JobID, State: string(p.State), Source: p.Source,
		RequestedBy: p.RequestedBy, Client: p.Client, Note: p.Note, Digest: p.Digest, TotalBytes: p.TotalBytes,
		Items: make([]wire.CleanupPlanItem, 0, len(p.Items)), Skipped: make([]wire.CleanupPlanSkip, 0, len(p.Skipped)),
		ScanFinishedTS: sec(p.ScanFinishedTS), CreatedTS: sec(p.CreatedTS), ExpiresTS: sec(p.ExpiresTS), UpdatedTS: sec(p.UpdatedTS),
		DismissedBy: p.DismissedBy, OrderID: p.OrderID,
	}
	for _, it := range p.Items {
		out.Items = append(out.Items, wire.CleanupPlanItem{
			ID: it.ID, RecID: it.RecID, Label: it.Label, Group: it.Group, Kind: it.Kind, Regen: it.Regen, Action: it.Action,
			Path: it.Path, Glob: it.Glob, Bytes: it.Bytes, FP: it.FP, Params: it.Params, Blocked: it.Blocked,
		})
	}
	for _, s := range p.Skipped {
		out.Skipped = append(out.Skipped, wire.CleanupPlanSkip{RecID: s.RecID, Label: s.Label, Path: s.Path, Bytes: s.Bytes, Reason: s.Reason})
	}
	return out
}
