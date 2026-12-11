package cleanup

import (
	"context"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/wire"
)

// ScanReader gives the scan jobs and results of a node.
type ScanReader interface {
	List(ctx context.Context, orgID, nodeID uuid.UUID) ([]scan.Job, error)
	Result(ctx context.Context, id uuid.UUID) ([]byte, error)
}

// Gate tells if the plan of an org permits disk care.
type Gate interface {
	DiskCareAllowed(ctx context.Context, orgID uuid.UUID) bool
}

// Notifier tells the apps about a changed plan.
type Notifier interface {
	PublishCleanupPlan(orgID uuid.UUID, p wire.CleanupPlan)
}

// Request asks for a pending plan. A Digest that is not empty must match
// the digest of a new build.
type Request struct {
	JobID     *uuid.UUID
	Selection Selection
	Digest    string
	Source    string
	By        *uuid.UUID
	Client    string
	Note      string
}

// Manager makes, keeps and expires the plans. It has no method that
// approves a plan or orders a delete.
type Manager struct {
	store  *Store
	scans  ScanReader
	gate   Gate
	notify Notifier
	// policies marks the items that the host does not allow. Nil marks none.
	policies PolicyReader
	log      *slog.Logger
	now      func() time.Time
}

// NewManager makes a Manager. A nil gate permits all orgs. A nil notifier
// sends no frames. now can be nil, then the Manager uses time.Now.
func NewManager(st *Store, sc ScanReader, g Gate, n Notifier, log *slog.Logger, now func() time.Time) *Manager {
	if now == nil {
		now = time.Now
	}
	if log == nil {
		log = slog.Default()
	}
	return &Manager{store: st, scans: sc, gate: g, notify: n, log: log, now: func() time.Time { return now().UTC() }}
}

func (m *Manager) allowed(ctx context.Context, orgID uuid.UUID) error {
	if m.gate != nil && !m.gate.DiskCareAllowed(ctx, orgID) {
		return ErrPlan
	}
	return nil
}

// Draft builds a plan from the job, or from the newest done full scan of
// the node. It stores nothing. Errors: ErrPlan, ErrNoScan, ErrBadInput,
// ErrNoItems, store.ErrNotFound (a job of another node).
func (m *Manager) Draft(ctx context.Context, orgID, nodeID uuid.UUID, jobID *uuid.UUID, sel Selection) (Plan, error) {
	if err := m.allowed(ctx, orgID); err != nil {
		return Plan{}, err
	}
	job, err := m.job(ctx, orgID, nodeID, jobID)
	if err != nil {
		return Plan{}, err
	}
	gz, err := m.scans.Result(ctx, job.ID)
	if err != nil {
		return Plan{}, err
	}
	r, err := scan.ReadResult(gz)
	if err != nil {
		return Plan{}, err
	}
	p, err := Build(nodeID, job.ID, r, *job.FinishedTS, sel)
	p.OrgID = orgID
	if err != nil {
		return p, err
	}
	return p, m.markBlocked(ctx, &p)
}

// job gives the named job, or the newest done full job of the node.
func (m *Manager) job(ctx context.Context, orgID, nodeID uuid.UUID, id *uuid.UUID) (scan.Job, error) {
	jobs, err := m.scans.List(ctx, orgID, nodeID)
	if err != nil {
		return scan.Job{}, err
	}
	full := func(j scan.Job) bool {
		return j.State == scan.StateDone && j.RefreshOf == "" && j.FinishedTS != nil && j.ResultBytes > 0
	}
	for _, j := range jobs {
		switch {
		case id == nil && full(j):
			return j, nil
		case id != nil && j.ID == *id && !full(j):
			return scan.Job{}, fmt.Errorf("%w: job %s is not a finished full scan", ErrBadInput, j.ID)
		case id != nil && j.ID == *id:
			return j, nil
		}
	}
	if id != nil {
		return scan.Job{}, fmt.Errorf("%w: job %s is not a scan of this host", ErrBadInput, *id)
	}
	return scan.Job{}, ErrNoScan
}

// Request builds the plan again and stores it as pending. A pending plan
// of the node with the same digest wins: Request gives it and true, and
// stores nothing. Errors: ErrDigest, ErrTooMany and the errors of Draft.
func (m *Manager) Request(ctx context.Context, orgID, nodeID uuid.UUID, r Request) (Plan, bool, error) {
	p, err := m.Draft(ctx, orgID, nodeID, r.JobID, r.Selection)
	if err != nil {
		return Plan{}, false, err
	}
	if d := strings.ToLower(strings.TrimSpace(r.Digest)); d != "" && d != p.Digest {
		return Plan{}, false, ErrDigest
	}
	note := strings.TrimSpace(r.Note)
	if len(note) > MaxNoteLen {
		return Plan{}, false, fmt.Errorf("%w: the note is longer than %d bytes", ErrBadInput, MaxNoteLen)
	}
	now := m.now()
	p.ID, p.State, p.Source, p.RequestedBy, p.Client, p.Note = uuid.New(), StatePending, r.Source, r.By, r.Client, note
	p.CreatedTS, p.UpdatedTS, p.ExpiresTS = now, now, now.Add(PlanTTL)
	p, same, err := m.store.Create(ctx, p)
	if err != nil {
		return Plan{}, false, err
	}
	if !same {
		m.publish(p)
	}
	return p, same, nil
}

// Get gives the plan, or store.ErrNotFound.
func (m *Manager) Get(ctx context.Context, orgID, id uuid.UUID) (Plan, error) {
	if err := m.allowed(ctx, orgID); err != nil {
		return Plan{}, err
	}
	return m.store.Get(ctx, orgID, id)
}

// List gives the plans of the node, the newest first.
func (m *Manager) List(ctx context.Context, orgID, nodeID uuid.UUID) ([]Plan, error) {
	if err := m.allowed(ctx, orgID); err != nil {
		return nil, err
	}
	return m.store.ListForNode(ctx, orgID, nodeID)
}

// Dismiss moves a pending plan to dismissed. Errors: ErrFinal,
// store.ErrNotFound.
func (m *Manager) Dismiss(ctx context.Context, orgID, id, by uuid.UUID) (Plan, error) {
	if err := m.allowed(ctx, orgID); err != nil {
		return Plan{}, err
	}
	now := m.now()
	p, err := m.store.Update(ctx, orgID, id, func(p *Plan) error {
		if p.State != StatePending {
			return ErrFinal
		}
		p.State, p.UpdatedTS, p.DismissedBy = StateDismissed, now, &by
		return nil
	})
	if err != nil {
		return Plan{}, err
	}
	m.publish(p)
	return p, nil
}

// Sweep expires the old pending plans and deletes the old final plans.
func (m *Manager) Sweep(ctx context.Context) error {
	expired, err := m.store.Expire(ctx, m.now())
	for _, p := range expired {
		m.publish(p)
	}
	return err
}

// Run calls Sweep at each tick until ctx is done.
func (m *Manager) Run(ctx context.Context, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if err := m.Sweep(ctx); err != nil {
				m.log.Warn("cleanup: sweep", "err", err)
			}
		}
	}
}

func (m *Manager) publish(p Plan) {
	if m.notify != nil {
		m.notify.PublishCleanupPlan(p.OrgID, p.Wire())
	}
}
