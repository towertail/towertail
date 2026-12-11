package cleanup

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	digest "github.com/towertail/sampler/pkg/cleanup"
)

// Selection picks the items of a plan. With no ItemIDs, the plan has the
// items of the safe recs, of the review recs when Review is true, and of
// the recs in RecIDs. ItemIDs names the items: then only those items go in,
// also from a review rec.
type Selection struct {
	RecIDs  []string
	ItemIDs []string
	Review  bool
}

// Build makes an unsaved plan from a scan result. Elevated recs (they need
// root and stay a command to copy) and recs without items go to Skipped.
// Errors: ErrBadInput (unknown rec or item id, or a named item that the
// plan cannot hold), ErrNoItems.
func Build(nodeID, jobID uuid.UUID, r schema.ScanResult, finished time.Time, sel Selection) (Plan, error) {
	p := Plan{NodeID: nodeID, JobID: jobID, State: StateDraft, ScanFinishedTS: finished.UTC(), Items: []Item{}, Skipped: []Skip{}}
	recs := map[string]bool{}
	items := map[string]bool{}
	for _, rec := range r.Recs {
		recs[rec.ID] = true
		for _, it := range rec.Items {
			items[it.ID] = true
		}
	}
	for _, id := range sel.RecIDs {
		if !recs[id] {
			return p, fmt.Errorf("%w: unknown rec id %q", ErrBadInput, id)
		}
	}
	for _, id := range sel.ItemIDs {
		if !items[id] {
			return p, fmt.Errorf("%w: unknown item id %q", ErrBadInput, id)
		}
	}
	byItem := len(sel.ItemIDs) > 0
	for _, rec := range r.Recs {
		skip := Skip{RecID: rec.ID, Label: rec.Label, Path: rec.Path, Bytes: rec.Bytes}
		switch {
		case rec.Elevated:
			skip.Reason = SkipElevated
		case len(rec.Items) == 0:
			skip.Reason = SkipNoItems
		case !byItem && rec.Group != schema.ScanGroupSafe && !sel.Review && !slices.Contains(sel.RecIDs, rec.ID):
			skip.Reason = SkipReview
		}
		if skip.Reason != "" {
			p.Skipped = append(p.Skipped, skip)
			continue
		}
		n := 0
		bad := false
		for _, it := range rec.Items {
			if byItem && !slices.Contains(sel.ItemIDs, it.ID) {
				continue
			}
			if why := checkItem(rec, it); why != "" {
				if byItem {
					return p, fmt.Errorf("%w: item %q: %s", ErrBadInput, it.ID, why)
				}
				bad = true
				continue
			}
			p.Items = append(p.Items, Item{
				ID: it.ID, RecID: rec.ID, Label: rec.Label, Group: rec.Group, Kind: rec.Kind, Regen: rec.Regen,
				Action: it.Action, Path: it.Path, Glob: it.Glob, Bytes: it.Bytes, FP: it.FP, Params: it.Params,
			})
			p.TotalBytes += it.Bytes
			n++
		}
		if n == 0 {
			skip.Reason = SkipNotSelected
			if bad {
				skip.Reason = SkipBadItem
			}
			p.Skipped = append(p.Skipped, skip)
		}
	}
	if len(p.Items) == 0 {
		return p, ErrNoItems
	}
	p.Digest = p.digest()
	return p, nil
}

// checkItem gives why a plan cannot hold the item, or "".
func checkItem(rec schema.ScanRec, it schema.CleanupItem) string {
	spec, ok := schema.KnownActions[it.Action]
	switch {
	case !ok:
		return "unknown action " + it.Action
	case !strings.HasPrefix(it.ID, rec.ID+"/"):
		return "the id is not below the rec"
	case spec.NeedsPath && !absolute(it.Path):
		return "the path is not absolute"
	case (it.Action == schema.ActionDeleteGlob) != (it.Glob != ""):
		return "a glob goes with delete_glob only"
	case it.Bytes < 0:
		return "negative bytes"
	}
	for k := range it.Params {
		if !slices.Contains(spec.Params, k) {
			return "unknown param " + k
		}
	}
	return ""
}

// absolute is true for a Unix path or a Windows drive path.
func absolute(p string) bool {
	if strings.HasPrefix(p, "/") {
		return true
	}
	return len(p) >= 3 && p[1] == ':' && (p[2] == '\\' || p[2] == '/')
}

func (p Plan) digest() string {
	items := make([]schema.CleanupItem, len(p.Items))
	for i, it := range p.Items {
		items[i] = it.schema()
	}
	return digest.PlanDigest(p.NodeID.String(), p.JobID.String(), items)
}
