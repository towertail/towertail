package scan

import (
	"context"
	"errors"
	"sort"
	"time"

	"github.com/google/uuid"
	bolt "go.etcd.io/bbolt"

	"github.com/towertail/towertail/server/internal/boltjson"
	"github.com/towertail/towertail/server/store"
)

// ErrActive is the error for a second job on a node that has a queued
// or running job.
var ErrActive = errors.New("scan: node has an active job")

// Retention of the results. A 7 day diff needs a full result that is 7
// days old, so the newest full result of each UTC day stays for KeepDays.
const (
	KeepResults = 3
	KeepDays    = 8
	ResultTTL   = KeepDays * 24 * time.Hour
)

var bucketJobs = boltjson.Bucket[Job]{Name: "scan_jobs", Missing: store.ErrNotFound}

const bucketResults = "scan_results"

// Store keeps the jobs and the gzip results in the Bolt file of the
// config store. Key = job id. A Postgres store comes with TOWERTAIL-29.
type Store struct {
	db *bolt.DB
}

// NewStore makes the buckets when they are not there.
func NewStore(db *bolt.DB) (*Store, error) {
	if err := boltjson.Create(db, bucketJobs.Name, bucketResults); err != nil {
		return nil, err
	}
	return &Store{db: db}, nil
}

// Create puts a new job. If the node has an active job, Create gives
// that job and ErrActive.
func (s *Store) Create(_ context.Context, j Job) (Job, error) {
	var active Job
	err := s.db.Update(func(tx *bolt.Tx) error {
		all, err := bucketJobs.All(tx, nil)
		if err != nil {
			return err
		}
		for _, o := range all {
			if o.OrgID == j.OrgID && o.NodeID == j.NodeID && !o.State.Final() {
				active = o
				return ErrActive
			}
		}
		return bucketJobs.Put(tx, j.ID[:], j)
	})
	if errors.Is(err, ErrActive) {
		return active, ErrActive
	}
	return j, err
}

// Get gives the job, or store.ErrNotFound.
func (s *Store) Get(_ context.Context, id uuid.UUID) (Job, error) {
	return bucketJobs.Load(s.db, id[:])
}

// ListForNode gives the jobs of the node, the newest first.
func (s *Store) ListForNode(_ context.Context, orgID, nodeID uuid.UUID) ([]Job, error) {
	return s.list(func(j Job) bool { return j.OrgID == orgID && j.NodeID == nodeID })
}

// ListActive gives the queued and running jobs of all nodes.
func (s *Store) ListActive(_ context.Context) ([]Job, error) {
	return s.list(func(j Job) bool { return !j.State.Final() })
}

func (s *Store) list(keep func(Job) bool) ([]Job, error) {
	all, err := bucketJobs.List(s.db, nil)
	out := []Job{}
	for _, j := range all {
		if keep(j) {
			out = append(out, j)
		}
	}
	sort.Slice(out, func(a, b int) bool { return out[a].CreatedTS.After(out[b].CreatedTS) })
	return out, err
}

// Update runs fn on the job in one transaction and keeps the result.
// If fn gives an error, the job does not change.
func (s *Store) Update(_ context.Context, id uuid.UUID, fn func(*Job) error) (Job, error) {
	return bucketJobs.Edit(s.db, id[:], fn)
}

// SaveResult runs fn on the job and keeps the job and the gzip result
// in one transaction.
func (s *Store) SaveResult(_ context.Context, id uuid.UUID, gz []byte, fn func(*Job) error) (Job, error) {
	var j Job
	err := s.db.Update(func(tx *bolt.Tx) error {
		var err error
		if j, err = bucketJobs.Get(tx, id[:]); err != nil {
			return err
		}
		if err := fn(&j); err != nil {
			return err
		}
		if err := bucketJobs.Put(tx, id[:], j); err != nil {
			return err
		}
		return tx.Bucket([]byte(bucketResults)).Put(id[:], gz)
	})
	return j, err
}

// Result gives the gzip result of the job, or store.ErrNotFound.
func (s *Store) Result(_ context.Context, id uuid.UUID) ([]byte, error) {
	var out []byte
	err := s.db.View(func(tx *bolt.Tx) error {
		v := tx.Bucket([]byte(bucketResults)).Get(id[:])
		if v == nil {
			return store.ErrNotFound
		}
		out = append([]byte(nil), v...)
		return nil
	})
	return out, err
}

// Prune keeps the last KeepResults jobs with a result for each node, and
// the newest done full job of each UTC day. It deletes the jobs in a final
// state that finished more than ResultTTL before now, with their results.
// It gives the number of deleted jobs.
func (s *Store) Prune(_ context.Context, now time.Time) (int, error) {
	deleted := 0
	err := s.db.Update(func(tx *bolt.Tx) error {
		all, err := bucketJobs.All(tx, nil)
		if err != nil {
			return err
		}
		sort.Slice(all, func(a, b int) bool { return all[a].CreatedTS.After(all[b].CreatedTS) })

		type nodeKey struct{ org, node uuid.UUID }
		type dayKey struct {
			nodeKey
			day string
		}
		withResult := map[nodeKey]int{}
		days := map[dayKey]bool{}
		for _, j := range all {
			if !j.State.Final() {
				continue
			}
			old := now.Sub(j.finishedOrCreated()) > ResultTTL
			drop := old
			if j.ResultBytes > 0 {
				k := nodeKey{j.OrgID, j.NodeID}
				withResult[k]++
				daily := false
				if j.State == StateDone && j.RefreshOf == "" {
					d := dayKey{k, j.finishedOrCreated().UTC().Format(time.DateOnly)}
					daily = !days[d]
					days[d] = true
				}
				drop = drop || withResult[k] > KeepResults && !daily
			}
			if !drop {
				continue
			}
			if err := bucketJobs.In(tx).Delete(j.ID[:]); err != nil {
				return err
			}
			if err := tx.Bucket([]byte(bucketResults)).Delete(j.ID[:]); err != nil {
				return err
			}
			deleted++
		}
		return nil
	})
	return deleted, err
}

func (j Job) finishedOrCreated() time.Time {
	if j.FinishedTS != nil {
		return *j.FinishedTS
	}
	return j.CreatedTS
}
