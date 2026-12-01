package agents

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"slices"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// Times of the detail jobs.
const (
	// reuseWindow is how long a job can serve a second request.
	reuseWindow = 10 * time.Second
	// jobTimeout is the time to wait for a result. The sampler polls each
	// 15 s, so this gives three polls.
	jobTimeout = 45 * time.Second
	// resultKeep is how long the server keeps a finished job.
	resultKeep = 10 * time.Minute
	// writeTimeout is the limit of one trace write.
	writeTimeout = 10 * time.Second

	// ReasonTimeout is the error of a job that got no result.
	ReasonTimeout = "timeout"
)

var (
	// ErrJobNotFound is the error for an unknown job.
	ErrJobNotFound = errors.New("agents: job not found")
	// ErrJobNode is the error for a result from a node that does not own
	// the job.
	ErrJobNode = errors.New("agents: job belongs to another node")
)

// Enqueuer puts a control message on the queue of a node.
type Enqueuer interface {
	EnqueueControl(ctx context.Context, msg store.ControlMessage) error
}

// Notifier tells the apps about a changed job.
type Notifier interface {
	PublishAgentDetail(orgID uuid.UUID, job wire.AgentDetailJob)
}

// TraceWriter keeps the trace of an alert.
type TraceWriter interface {
	WriteAgentDetail(ctx context.Context, orgID, nodeID, alertID uuid.UUID, d wire.AgentDetail, at time.Time) error
}

type detailJob struct {
	orgID  uuid.UUID
	job    wire.AgentDetailJob
	alerts []uuid.UUID
}

// DetailManager runs the detail jobs in memory: request, result and
// expiry. It keeps the result as the trace of the alerts that asked.
type DetailManager struct {
	queue  Enqueuer
	notify Notifier
	traces TraceWriter
	log    *slog.Logger
	now    func() time.Time

	mu   sync.Mutex
	jobs map[uuid.UUID]*detailJob
}

// NewDetailManager makes a DetailManager. notify, traces, log and now can
// be nil. With no traces, the trace of an alert stays in memory.
func NewDetailManager(q Enqueuer, notify Notifier, traces TraceWriter, log *slog.Logger, now func() time.Time) *DetailManager {
	if now == nil {
		now = time.Now
	}
	if log == nil {
		log = slog.Default()
	}
	return &DetailManager{
		queue:  q,
		notify: notify,
		traces: traces,
		log:    log,
		now:    func() time.Time { return now().UTC() },
		jobs:   map[uuid.UUID]*detailJob{},
	}
}

// Request gives a job for the process. It reuses a job of the same node,
// pid and start that is less than 10 s old. Else it makes a queued job and
// puts an agent_detail message on the control queue of the node.
func (m *DetailManager) Request(ctx context.Context, orgID, nodeID uuid.UUID, pid int32, start time.Time, by uuid.UUID) (wire.AgentDetailJob, error) {
	j, _, err := m.request(ctx, orgID, nodeID, pid, start, uuid.Nil)
	return j, err
}

// RequestForAlert is Request, and it links the job to the alert. The result
// becomes the trace of the alert.
func (m *DetailManager) RequestForAlert(ctx context.Context, orgID, nodeID uuid.UUID, pid int32, start time.Time, alertID uuid.UUID) error {
	j, finished, err := m.request(ctx, orgID, nodeID, pid, start, alertID)
	if err != nil {
		return err
	}
	if finished {
		go m.writeTrace(context.WithoutCancel(ctx), orgID, j, alertID)
	}
	return nil
}

// request returns finished = true when the job reused had a result before
// it got the alert.
func (m *DetailManager) request(ctx context.Context, orgID, nodeID uuid.UUID, pid int32, start time.Time, alertID uuid.UUID) (wire.AgentDetailJob, bool, error) {
	startTS := schema.FormatTS(start)
	now := m.now()
	m.mu.Lock()
	for _, e := range m.jobs {
		if e.orgID != orgID || e.job.NodeID != nodeID || e.job.PID != pid || e.job.StartTS != startTS ||
			now.Sub(e.job.Created) >= reuseWindow {
			continue
		}
		finished := false
		if alertID != uuid.Nil && !slices.Contains(e.alerts, alertID) {
			e.alerts = append(e.alerts, alertID)
			finished = e.job.Detail != nil
		}
		j := e.job
		m.mu.Unlock()
		return j, finished, nil
	}
	e := &detailJob{orgID: orgID, job: wire.AgentDetailJob{
		ID: uuid.New(), NodeID: nodeID, PID: pid, StartTS: startTS, State: wire.AgentJobQueued, Created: now,
	}}
	if alertID != uuid.Nil {
		e.alerts = []uuid.UUID{alertID}
	}
	m.jobs[e.job.ID] = e
	m.mu.Unlock()

	payload, err := json.Marshal(wire.AgentDetailPayload{JobID: e.job.ID.String(), PID: pid, StartTS: startTS})
	if err == nil {
		err = m.queue.EnqueueControl(ctx, store.ControlMessage{NodeID: nodeID, Kind: store.ControlKindAgentDetail, Payload: payload})
	}
	if err != nil {
		m.mu.Lock()
		delete(m.jobs, e.job.ID)
		m.mu.Unlock()
		return wire.AgentDetailJob{}, false, err
	}
	return e.job, false, nil
}

// Result applies the result of the sampler. A body with an error gives
// state failed. It gives ErrJobNotFound for an unknown job and ErrJobNode
// when the job is of another node. A second result changes nothing.
func (m *DetailManager) Result(ctx context.Context, orgID, nodeID, jobID uuid.UUID, d wire.AgentDetail) (wire.AgentDetailJob, error) {
	now := m.now()
	m.mu.Lock()
	e := m.jobs[jobID]
	if e == nil || e.orgID != orgID {
		m.mu.Unlock()
		return wire.AgentDetailJob{}, ErrJobNotFound
	}
	if e.job.NodeID != nodeID {
		m.mu.Unlock()
		return wire.AgentDetailJob{}, ErrJobNode
	}
	if e.job.Detail != nil {
		j := e.job
		m.mu.Unlock()
		return j, nil
	}
	e.job.State, e.job.Error = wire.AgentJobDone, ""
	if d.Error != "" {
		e.job.State, e.job.Error = wire.AgentJobFailed, d.Error
	}
	e.job.Done, e.job.Detail = &now, &d
	j, alerts := e.job, slices.Clone(e.alerts)
	m.mu.Unlock()

	for _, id := range alerts {
		m.writeTrace(ctx, orgID, j, id)
	}
	m.publish(orgID, j)
	return j, nil
}

// Job gives the job, or ErrJobNotFound.
func (m *DetailManager) Job(orgID, jobID uuid.UUID) (wire.AgentDetailJob, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if e := m.jobs[jobID]; e != nil && e.orgID == orgID {
		return e.job, nil
	}
	return wire.AgentDetailJob{}, ErrJobNotFound
}

// Trace gives the job that is linked to the alert and is still in memory.
func (m *DetailManager) Trace(orgID, alertID uuid.UUID) (wire.AgentDetailJob, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var best *detailJob
	for _, e := range m.jobs {
		if e.orgID == orgID && slices.Contains(e.alerts, alertID) && (best == nil || e.job.Created.After(best.job.Created)) {
			best = e
		}
	}
	if best == nil {
		return wire.AgentDetailJob{}, false
	}
	return best.job, true
}

// Sweep fails the jobs with no result after 45 s and removes the finished
// jobs after 10 min.
func (m *DetailManager) Sweep() {
	now := m.now()
	type expired struct {
		org uuid.UUID
		job wire.AgentDetailJob
		ids []uuid.UUID
	}
	var late []expired
	m.mu.Lock()
	for id, e := range m.jobs {
		switch {
		case e.job.State == wire.AgentJobQueued && now.Sub(e.job.Created) >= jobTimeout:
			e.job.State, e.job.Error, e.job.Done = wire.AgentJobFailed, ReasonTimeout, &now
			late = append(late, expired{e.orgID, e.job, slices.Clone(e.alerts)})
		case e.job.Done != nil && now.Sub(*e.job.Done) >= resultKeep:
			delete(m.jobs, id)
		}
	}
	m.mu.Unlock()

	for _, x := range late {
		d := wire.AgentDetail{V: schema.AgentDetailVersion, TS: schema.FormatTS(now), PID: x.job.PID, StartTS: x.job.StartTS, Error: ReasonTimeout}
		for _, id := range x.ids {
			m.writeTrace(context.Background(), x.org, wire.AgentDetailJob{NodeID: x.job.NodeID, Detail: &d}, id)
		}
		m.publish(x.org, x.job)
	}
}

// Run calls Sweep at each tick until ctx is done.
func (m *DetailManager) Run(ctx context.Context, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			m.Sweep()
		}
	}
}

func (m *DetailManager) writeTrace(ctx context.Context, orgID uuid.UUID, j wire.AgentDetailJob, alertID uuid.UUID) {
	if m.traces == nil || j.Detail == nil {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, writeTimeout)
	defer cancel()
	if err := m.traces.WriteAgentDetail(ctx, orgID, j.NodeID, alertID, *j.Detail, m.now()); err != nil {
		m.log.Warn("agents: write trace", "alert_id", alertID, "err", err)
	}
}

func (m *DetailManager) publish(orgID uuid.UUID, j wire.AgentDetailJob) {
	if m.notify != nil {
		m.notify.PublishAgentDetail(orgID, j)
	}
}
