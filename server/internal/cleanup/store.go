package cleanup

import (
	"context"
	"encoding/json"
	"errors"
	"sort"
	"time"

	"github.com/google/uuid"
	bolt "go.etcd.io/bbolt"

	"github.com/towertail/towertail/server/store"
)

var (
	bucketPlans     = []byte("cleanup_plans")
	bucketApprovers = []byte("cleanup_approvers")
	bucketPairings  = []byte("cleanup_pairings")
	bucketOrders    = []byte("cleanup_orders")
	bucketPolicies  = []byte("cleanup_policies")
	bucketStops     = []byte("cleanup_stops")
)

// Store keeps the plans, approver keys, pairings, orders, stops and host
// policies in the Bolt file of the scan store. The key of each value is
// its id (a node id for a policy).
type Store struct {
	db *bolt.DB
}

// NewStore makes the bucket when it is not there.
func NewStore(db *bolt.DB) (*Store, error) {
	err := db.Update(func(tx *bolt.Tx) error {
		for _, b := range [][]byte{bucketPlans, bucketApprovers, bucketPairings, bucketOrders, bucketPolicies, bucketStops} {
			if _, err := tx.CreateBucketIfNotExists(b); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return &Store{db: db}, nil
}

// Put keeps the plan.
func (s *Store) Put(_ context.Context, p Plan) error {
	return s.db.Update(func(tx *bolt.Tx) error { return putPlan(tx.Bucket(bucketPlans), p) })
}

// Create keeps a pending plan. A pending plan of the node with the same
// digest wins: Create gives it and true. More than MaxPending pending
// plans of the node give ErrTooMany.
func (s *Store) Create(_ context.Context, p Plan) (Plan, bool, error) {
	var same *Plan
	err := s.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketPlans)
		pending := 0
		err := forEach(b, func(o Plan) error {
			if o.OrgID != p.OrgID || o.NodeID != p.NodeID || o.State != StatePending {
				return nil
			}
			if o.Digest == p.Digest {
				same = &o
			}
			pending++
			return nil
		})
		switch {
		case err != nil:
			return err
		case same != nil:
			return nil
		case pending >= MaxPending:
			return ErrTooMany
		}
		return putPlan(b, p)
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
		p, err = getPlan(tx.Bucket(bucketPlans), orgID, id)
		return err
	})
	return p, err
}

// Update runs fn on the plan in one transaction and keeps the result. If
// fn gives an error, the plan does not change.
func (s *Store) Update(_ context.Context, orgID, id uuid.UUID, fn func(*Plan) error) (Plan, error) {
	var p Plan
	err := s.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketPlans)
		var err error
		if p, err = getPlan(b, orgID, id); err != nil {
			return err
		}
		if err := fn(&p); err != nil {
			return err
		}
		return putPlan(b, p)
	})
	return p, err
}

// ListForNode gives the plans of the node, the newest first.
func (s *Store) ListForNode(_ context.Context, orgID, nodeID uuid.UUID) ([]Plan, error) {
	out := []Plan{}
	err := s.db.View(func(tx *bolt.Tx) error {
		return forEach(tx.Bucket(bucketPlans), func(p Plan) error {
			if p.OrgID == orgID && p.NodeID == nodeID {
				out = append(out, p)
			}
			return nil
		})
	})
	sort.Slice(out, func(a, b int) bool { return out[a].CreatedTS.After(out[b].CreatedTS) })
	return out, err
}

// Expire moves the pending plans past ExpiresTS to expired and gives them.
// It deletes the plans in a final state that changed more than FinalTTL
// before now.
func (s *Store) Expire(_ context.Context, now time.Time) ([]Plan, error) {
	var expired []Plan
	err := s.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketPlans)
		var all []Plan
		if err := forEach(b, func(p Plan) error { all = append(all, p); return nil }); err != nil {
			return err
		}
		for _, p := range all {
			switch {
			case p.State == StatePending && !now.Before(p.ExpiresTS):
				p.State, p.UpdatedTS = StateExpired, now
				if err := putPlan(b, p); err != nil {
					return err
				}
				expired = append(expired, p)
			case p.State.Final() && now.Sub(p.UpdatedTS) > FinalTTL:
				if err := b.Delete(p.ID[:]); err != nil {
					return err
				}
			}
		}
		return nil
	})
	return expired, err
}

func forEach(b *bolt.Bucket, fn func(Plan) error) error {
	return b.ForEach(func(_, v []byte) error {
		var p Plan
		if err := json.Unmarshal(v, &p); err != nil {
			return err
		}
		return fn(p)
	})
}

func getPlan(b *bolt.Bucket, orgID, id uuid.UUID) (Plan, error) {
	var p Plan
	v := b.Get(id[:])
	if v == nil {
		return p, store.ErrNotFound
	}
	if err := json.Unmarshal(v, &p); err != nil {
		return p, err
	}
	if p.OrgID != orgID {
		return Plan{}, store.ErrNotFound
	}
	return p, nil
}

func putPlan(b *bolt.Bucket, p Plan) error {
	if p.ID == uuid.Nil {
		return errors.New("cleanup: plan has no id")
	}
	data, err := json.Marshal(p)
	if err != nil {
		return err
	}
	return b.Put(p.ID[:], data)
}

// getJSON reads the value of id into v. A missing value gives store.ErrNotFound.
func getJSON(b *bolt.Bucket, id uuid.UUID, v any) error {
	data := b.Get(id[:])
	if data == nil {
		return store.ErrNotFound
	}
	return json.Unmarshal(data, v)
}

func putJSON(b *bolt.Bucket, id uuid.UUID, v any) error {
	if id == uuid.Nil {
		return errors.New("cleanup: value has no id")
	}
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return b.Put(id[:], data)
}

// all gives each value of the bucket.
func all[T any](b *bolt.Bucket) ([]T, error) {
	var out []T
	err := b.ForEach(func(_, data []byte) error {
		var v T
		if err := json.Unmarshal(data, &v); err != nil {
			return err
		}
		out = append(out, v)
		return nil
	})
	return out, err
}
