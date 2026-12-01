package agents

import (
	"context"
	"encoding/json"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

type detailQueue struct {
	mu   sync.Mutex
	msgs []store.ControlMessage
	err  error
}

func (q *detailQueue) EnqueueControl(_ context.Context, msg store.ControlMessage) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.err != nil {
		return q.err
	}
	q.msgs = append(q.msgs, msg)
	return nil
}

type detailNotifier struct{ jobs []wire.AgentDetailJob }

func (n *detailNotifier) PublishAgentDetail(_ uuid.UUID, j wire.AgentDetailJob) {
	n.jobs = append(n.jobs, j)
}

type traceCall struct {
	alert uuid.UUID
	d     wire.AgentDetail
}

type fakeTraces struct{ calls []traceCall }

func (f *fakeTraces) WriteAgentDetail(_ context.Context, _, _, alertID uuid.UUID, d wire.AgentDetail, _ time.Time) error {
	f.calls = append(f.calls, traceCall{alertID, d})
	return nil
}

type detailFixture struct {
	now    time.Time
	queue  *detailQueue
	notify *detailNotifier
	traces *fakeTraces
	m      *DetailManager
	org    uuid.UUID
	node   uuid.UUID
	start  time.Time
}

func newDetailFixture() *detailFixture {
	f := &detailFixture{
		now:    time.Date(2026, 5, 1, 12, 0, 0, 0, time.UTC),
		queue:  &detailQueue{},
		notify: &detailNotifier{},
		traces: &fakeTraces{},
		org:    uuid.New(),
		node:   uuid.New(),
		start:  time.Date(2026, 5, 1, 9, 0, 0, 0, time.UTC),
	}
	f.m = NewDetailManager(f.queue, f.notify, f.traces, nil, func() time.Time { return f.now })
	return f
}

func (f *detailFixture) request(t *testing.T) wire.AgentDetailJob {
	t.Helper()
	j, err := f.m.Request(context.Background(), f.org, f.node, 42, f.start, uuid.New())
	if err != nil {
		t.Fatal(err)
	}
	return j
}

func TestRequestEnqueues(t *testing.T) {
	f := newDetailFixture()
	j := f.request(t)
	if j.State != wire.AgentJobQueued || j.NodeID != f.node || j.PID != 42 {
		t.Fatalf("job = %+v", j)
	}
	if len(f.queue.msgs) != 1 {
		t.Fatalf("messages = %d, want 1", len(f.queue.msgs))
	}
	msg := f.queue.msgs[0]
	if msg.Kind != "agent_detail" || msg.NodeID != f.node {
		t.Fatalf("message = %+v", msg)
	}
	var got map[string]any
	if err := json.Unmarshal(msg.Payload, &got); err != nil {
		t.Fatal(err)
	}
	if got["job_id"] != j.ID.String() || got["pid"] != float64(42) || got["start_ts"] != j.StartTS || len(got) != 3 {
		t.Fatalf("payload = %v", got)
	}
}

func TestRequestEnqueueError(t *testing.T) {
	f := newDetailFixture()
	f.queue.err = errors.New("down")
	if _, err := f.m.Request(context.Background(), f.org, f.node, 42, f.start, uuid.New()); err == nil {
		t.Fatal("want the enqueue error")
	}
	f.queue.err = nil
	j := f.request(t)
	if len(f.queue.msgs) != 1 || j.State != wire.AgentJobQueued {
		t.Fatalf("a failed enqueue must leave no job: %+v", f.queue.msgs)
	}
}

func TestRequestReusesRecentJob(t *testing.T) {
	f := newDetailFixture()
	first := f.request(t)
	f.now = f.now.Add(9 * time.Second)
	if again := f.request(t); again.ID != first.ID {
		t.Fatal("a job under 10 s old must be reused")
	}
	if len(f.queue.msgs) != 1 {
		t.Fatalf("messages = %d, want 1", len(f.queue.msgs))
	}
	f.now = f.now.Add(2 * time.Second)
	if later := f.request(t); later.ID == first.ID || len(f.queue.msgs) != 2 {
		t.Fatal("a job over 10 s old must not be reused")
	}
	other, err := f.m.Request(context.Background(), f.org, f.node, 43, f.start, uuid.New())
	if err != nil || other.ID == first.ID {
		t.Fatalf("another pid must get its own job: %v", err)
	}
}

func TestResultDone(t *testing.T) {
	f := newDetailFixture()
	j := f.request(t)
	f.now = f.now.Add(3 * time.Second)
	d := wire.AgentDetail{V: 1, PID: 42, StartTS: j.StartTS, Tree: []schema.ProcSample{{PID: 42}}}
	got, err := f.m.Result(context.Background(), f.org, f.node, j.ID, d)
	if err != nil {
		t.Fatal(err)
	}
	if got.State != wire.AgentJobDone || got.Detail == nil || got.Detail.PID != 42 || got.Done == nil || !got.Done.Equal(f.now) {
		t.Fatalf("job = %+v", got)
	}
	if len(f.notify.jobs) != 1 || f.notify.jobs[0].State != wire.AgentJobDone {
		t.Fatalf("published = %+v", f.notify.jobs)
	}
	if read, err := f.m.Job(f.org, j.ID); err != nil || read.State != wire.AgentJobDone {
		t.Fatalf("Job = %+v, %v", read, err)
	}
	if _, err := f.m.Job(uuid.New(), j.ID); !errors.Is(err, ErrJobNotFound) {
		t.Fatalf("other org: %v", err)
	}
}

func TestResultErrorFails(t *testing.T) {
	f := newDetailFixture()
	j := f.request(t)
	got, err := f.m.Result(context.Background(), f.org, f.node, j.ID, wire.AgentDetail{PID: 42, Error: "process gone"})
	if err != nil {
		t.Fatal(err)
	}
	if got.State != wire.AgentJobFailed || got.Error != "process gone" {
		t.Fatalf("job = %+v", got)
	}
}

func TestResultWrongNode(t *testing.T) {
	f := newDetailFixture()
	j := f.request(t)
	if _, err := f.m.Result(context.Background(), f.org, uuid.New(), j.ID, wire.AgentDetail{}); !errors.Is(err, ErrJobNode) {
		t.Fatalf("err = %v, want ErrJobNode", err)
	}
	if _, err := f.m.Result(context.Background(), f.org, f.node, uuid.New(), wire.AgentDetail{}); !errors.Is(err, ErrJobNotFound) {
		t.Fatalf("err = %v, want ErrJobNotFound", err)
	}
	if read, _ := f.m.Job(f.org, j.ID); read.State != wire.AgentJobQueued {
		t.Fatalf("state = %q, want queued", read.State)
	}
}

func TestSecondResultChangesNothing(t *testing.T) {
	f := newDetailFixture()
	j := f.request(t)
	_, _ = f.m.Result(context.Background(), f.org, f.node, j.ID, wire.AgentDetail{PID: 42})
	got, err := f.m.Result(context.Background(), f.org, f.node, j.ID, wire.AgentDetail{PID: 42, Error: "late"})
	if err != nil || got.State != wire.AgentJobDone || len(f.notify.jobs) != 1 {
		t.Fatalf("job = %+v, err = %v, published = %d", got, err, len(f.notify.jobs))
	}
}

func TestSweepTimeout(t *testing.T) {
	f := newDetailFixture()
	j := f.request(t)
	f.now = f.now.Add(44 * time.Second)
	f.m.Sweep()
	if len(f.notify.jobs) != 0 {
		t.Fatal("a job under 45 s old must wait")
	}
	f.now = f.now.Add(time.Second)
	f.m.Sweep()
	f.m.Sweep()
	got, _ := f.m.Job(f.org, j.ID)
	if got.State != wire.AgentJobFailed || got.Error != "timeout" {
		t.Fatalf("job = %+v", got)
	}
	if len(f.notify.jobs) != 1 {
		t.Fatalf("published = %d, want 1", len(f.notify.jobs))
	}
}

func TestSweepRemovesOldJobs(t *testing.T) {
	f := newDetailFixture()
	j := f.request(t)
	_, _ = f.m.Result(context.Background(), f.org, f.node, j.ID, wire.AgentDetail{PID: 42})
	f.now = f.now.Add(9 * time.Minute)
	f.m.Sweep()
	if _, err := f.m.Job(f.org, j.ID); err != nil {
		t.Fatalf("job removed too early: %v", err)
	}
	f.now = f.now.Add(2 * time.Minute)
	f.m.Sweep()
	if _, err := f.m.Job(f.org, j.ID); !errors.Is(err, ErrJobNotFound) {
		t.Fatalf("err = %v, want ErrJobNotFound", err)
	}
}

func TestRequestForAlertWritesTrace(t *testing.T) {
	f := newDetailFixture()
	alert := uuid.New()
	if err := f.m.RequestForAlert(context.Background(), f.org, f.node, 42, f.start, alert); err != nil {
		t.Fatal(err)
	}
	job, ok := f.m.Trace(f.org, alert)
	if !ok || job.State != wire.AgentJobQueued {
		t.Fatalf("trace = %+v, %v", job, ok)
	}
	if _, err := f.m.Result(context.Background(), f.org, f.node, job.ID, wire.AgentDetail{PID: 42}); err != nil {
		t.Fatal(err)
	}
	if len(f.traces.calls) != 1 || f.traces.calls[0].alert != alert || f.traces.calls[0].d.PID != 42 {
		t.Fatalf("trace writes = %+v", f.traces.calls)
	}
}

func TestSweepTimeoutWritesFailedTrace(t *testing.T) {
	f := newDetailFixture()
	alert := uuid.New()
	_ = f.m.RequestForAlert(context.Background(), f.org, f.node, 42, f.start, alert)
	f.now = f.now.Add(time.Minute)
	f.m.Sweep()
	if len(f.traces.calls) != 1 || f.traces.calls[0].d.Error != "timeout" {
		t.Fatalf("trace writes = %+v", f.traces.calls)
	}
}

func TestNilTracesKeepsMemoryTrace(t *testing.T) {
	f := newDetailFixture()
	m := NewDetailManager(f.queue, nil, nil, nil, func() time.Time { return f.now })
	alert := uuid.New()
	if err := m.RequestForAlert(context.Background(), f.org, f.node, 42, f.start, alert); err != nil {
		t.Fatal(err)
	}
	job, _ := m.Trace(f.org, alert)
	if _, err := m.Result(context.Background(), f.org, f.node, job.ID, wire.AgentDetail{PID: 42}); err != nil {
		t.Fatal(err)
	}
	if got, ok := m.Trace(f.org, alert); !ok || got.State != wire.AgentJobDone {
		t.Fatalf("trace = %+v, %v", got, ok)
	}
}
