package cleanup

import (
	"context"
	"sort"
	"time"

	"github.com/google/uuid"
	bolt "go.etcd.io/bbolt"

	"github.com/towertail/towertail/server/internal/boltjson"
	"github.com/towertail/towertail/server/store"
)

var (
	bucketPlans     = boltjson.Bucket[Plan]{Name: "cleanup_plans", Missing: store.ErrNotFound}
	bucketApprovers = boltjson.Bucket[Approver]{Name: "cleanup_approvers", Missing: store.ErrNotFound}
	bucketPairings  = boltjson.Bucket[Pairing]{Name: "cleanup_pairings", Missing: store.ErrNotFound}
	bucketOrders    = boltjson.Bucket[Order]{Name: "cleanup_orders", Missing: store.ErrNotFound}
	bucketPolicies  = boltjson.Bucket[StoredPolicy]{Name: "cleanup_policies", Missing: store.ErrNotFound}
	bucketStops     = boltjson.Bucket[StopOrder]{Name: "cleanup_stops", Missing: store.ErrNotFound}
)

// Store keeps the plans, approver keys, pairings, orders, stops and host
// policies in the Bolt file of the scan store. The key of each value is
// its id (a node id for a policy).
type Store struct {
	db *bolt.DB
}

// NewStore makes the bucket when it is not there.
func NewStore(db *bolt.DB) (*Store, error) {
	if err := boltjson.Create(db, bucketPlans.Name, bucketApprovers.Name, bucketPairings.Name,
		bucketOrders.Name, bucketPolicies.Name, bucketStops.Name); err != nil {
		return nil, err
	}
	return &Store{db: db}, nil
}

// Put keeps the plan.
func (s *Store) Put(_ context.Context, p Plan) error {
	return bucketPlans.Save(s.db, p.ID[:], p)
}

// Create keeps a pending plan. A pending plan of the node with the same
// digest wins: Create gives it and true. More than MaxPending pending
// plans of the node give ErrTooMany.
func (s *Store) Create(_ context.Context, p Plan) (Plan, bool, error) {
	var same *Plan
	err := s.db.Update(func(tx *bolt.Tx) error {
		all, err := bucketPlans.All(tx, nil)
		if err != nil {
			return err
		}
		pending := 0
		for _, o := range all {
			if o.OrgID != p.OrgID || o.NodeID != p.NodeID || o.State != StatePending {
				continue
			}
			if o.Digest == p.Digest {
				same = &o
			}
			pending++
		}
		switch {
		case same != nil:
			return nil
		case pending >= MaxPending:
			return ErrTooMany
		}
		return bucketPlans.Put(tx, p.ID[:], p)
	})
	if same != nil {
		return *same, true, err
	}
	return p, false, err
}

// Get gives the plan, or store.ErrNotFound (also for a plan of another org).
func (s *Store) Get(_ context.Context, orgID, id uuid.UUID) (Plan, error) {
	var p Plan
	err := s.db.View(func(tx *bolt.Tx) error {
		var err error
		p, err = planOf(tx, orgID, id)
		return err
	})
	return p, err
}

// Update runs fn on the plan in one transaction and keeps the result. If
// fn gives an error, the plan does not change.
func (s *Store) Update(_ context.Context, orgID, id uuid.UUID, fn func(*Plan) error) (Plan, error) {
	return bucketPlans.Edit(s.db, id[:], func(p *Plan) error {
		if p.OrgID != orgID {
			*p = Plan{}
			return store.ErrNotFound
		}
		return fn(p)
	})
}

// ListForNode gives the plans of the node, the newest first.
func (s *Store) ListForNode(_ context.Context, orgID, nodeID uuid.UUID) ([]Plan, error) {
	all, err := bucketPlans.List(s.db, nil)
	out := []Plan{}
	for _, p := range all {
		if p.OrgID == orgID && p.NodeID == nodeID {
			out = append(out, p)
		}
	}
	sort.Slice(out, func(a, b int) bool { return out[a].CreatedTS.After(out[b].CreatedTS) })
	return out, err
}

// Expire moves the pending plans past ExpiresTS to expired and gives them.
// It deletes the plans in a final state that changed more than FinalTTL
// before now.
func (s *Store) Expire(_ context.Context, now time.Time) ([]Plan, error) {
	var expired []Plan
	err := s.db.Update(func(tx *bolt.Tx) error {
		all, err := bucketPlans.All(tx, nil)
		if err != nil {
			return err
		}
		for _, p := range all {
			switch {
			case p.State == StatePending && !now.Before(p.ExpiresTS):
				p.State, p.UpdatedTS = StateExpired, now
				if err := bucketPlans.Put(tx, p.ID[:], p); err != nil {
					return err
				}
				expired = append(expired, p)
			case p.State.Final() && now.Sub(p.UpdatedTS) > FinalTTL:
				if err := bucketPlans.In(tx).Delete(p.ID[:]); err != nil {
					return err
				}
			}
		}
		return nil
	})
	return expired, err
}

// planOf gives the plan of the org, or store.ErrNotFound.
func planOf(tx *bolt.Tx, orgID, id uuid.UUID) (Plan, error) {
	p, err := bucketPlans.Get(tx, id[:])
	if err == nil && p.OrgID != orgID {
		return Plan{}, store.ErrNotFound
	}
	return p, err
}
