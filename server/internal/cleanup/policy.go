package cleanup

import (
	"context"
	"encoding/json"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"
	bolt "go.etcd.io/bbolt"
)

// Reasons of a blocked item.
const (
	BlockedOff    = "cleanup is off on this host"
	BlockedFolder = "not in an allowed folder on this host"
	BlockedAction = "this action is not allowed on this host"
)

// maxPolicyList is the limit of the allow roots, the actions and the
// approvers of a policy report.
const maxPolicyList = 256

// StoredPolicy is the last policy report of the sampler of a node.
type StoredPolicy struct {
	OrgID     uuid.UUID                  `json:"org_id"`
	NodeID    uuid.UUID                  `json:"node_id"`
	Report    schema.CleanupPolicyReport `json:"report"`
	UpdatedTS time.Time                  `json:"updated_ts"`
}

// PolicyReader gives the last policy report of a node.
type PolicyReader interface {
	Policy(ctx context.Context, nodeID uuid.UUID) (StoredPolicy, bool, error)
}

// PutPolicy keeps the policy report of the node.
func (s *Store) PutPolicy(_ context.Context, p StoredPolicy) error {
	return s.db.Update(func(tx *bolt.Tx) error { return putJSON(tx.Bucket(bucketPolicies), p.NodeID, p) })
}

// Policy gives the policy report of the node, and false when the sampler
// sent none.
func (s *Store) Policy(_ context.Context, nodeID uuid.UUID) (StoredPolicy, bool, error) {
	var p StoredPolicy
	var ok bool
	err := s.db.View(func(tx *bolt.Tx) error {
		data := tx.Bucket(bucketPolicies).Get(nodeID[:])
		if data == nil {
			return nil
		}
		ok = true
		return json.Unmarshal(data, &p)
	})
	return p, ok, err
}

// validPolicy checks the size of a policy report.
func validPolicy(r schema.CleanupPolicyReport) error {
	if r.V != schema.CleanupReportVersion {
		return badInput("unknown policy version")
	}
	if len(r.Allow) > maxPolicyList || len(r.Actions) > maxPolicyList || len(r.Approvers) > maxPolicyList {
		return badInput("the policy has too many entries")
	}
	return nil
}

// usable gives "" when the policy lets the host run orders, else a reason.
func usable(p StoredPolicy, ok bool) string {
	r := p.Report
	switch {
	case !ok:
		return "the host did not send a cleanup policy: run towertail-sampler cleanup init"
	case r.Error != "":
		return "the host file of cleanup is bad: " + r.Error
	case r.RunsAsRoot:
		return "the sampler runs as root; cleanup does not run as root"
	case !r.Enabled:
		return "cleanup is off in the host file"
	}
	return ""
}

// blocked gives why the host does not let the item run, or "".
func blocked(p StoredPolicy, ok bool, it Item) string {
	if usable(p, ok) != "" {
		return BlockedOff
	}
	if !slices.Contains(p.Report.Actions, it.Action) {
		return BlockedAction
	}
	if spec := schema.KnownActions[it.Action]; spec.Deletes && !inAllowRoot(p.Report, it.Path) {
		return BlockedFolder
	}
	return ""
}

// inAllowRoot tells if path is an allow root or below one. macOS and
// Windows compare with case folding, as the sampler does.
func inAllowRoot(r schema.CleanupPolicyReport, path string) bool {
	fold := r.OS == "darwin" || r.OS == "windows"
	for _, root := range r.Allow {
		root = strings.TrimRight(root, "/")
		if root == "" {
			continue
		}
		p, rt := path, root
		if fold {
			p, rt = strings.ToLower(p), strings.ToLower(rt)
		}
		if p == rt || strings.HasPrefix(p, rt+"/") {
			return true
		}
	}
	return false
}

// UsePolicies makes Draft mark the items that the host policy does not
// allow. Call it before the first Draft.
func (m *Manager) UsePolicies(p PolicyReader) { m.policies = p }

// markBlocked sets Blocked on the items of the plan from the policy of
// the node.
func (m *Manager) markBlocked(ctx context.Context, p *Plan) error {
	if m.policies == nil {
		return nil
	}
	pol, ok, err := m.policies.Policy(ctx, p.NodeID)
	if err != nil {
		return err
	}
	for i := range p.Items {
		p.Items[i].Blocked = blocked(pol, ok, p.Items[i])
	}
	return nil
}
