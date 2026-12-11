package scan

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

type fakeClock struct{ t time.Time }

func (c *fakeClock) Now() time.Time          { return c.t }
func (c *fakeClock) Advance(d time.Duration) { c.t = c.t.Add(d) }

type fakeQueue struct {
	mu       sync.Mutex
	msgs     []string
	payloads []json.RawMessage
}

func (q *fakeQueue) EnqueueControl(_ context.Context, msg store.ControlMessage) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.msgs = append(q.msgs, msg.Kind)
	q.payloads = append(q.payloads, msg.Payload)
	return nil
}

type fakeGate bool

func (g fakeGate) DiskCareAllowed(context.Context, uuid.UUID) bool { return bool(g) }

type fakeVersions bool

func (v fakeVersions) AtLeast(_ context.Context, _, _ uuid.UUID, min string) bool {
	return bool(v) && min == MinIncrementalSampler
}

type fakeNotifier struct {
	jobs []wire.DiskScanJob
}

func (n *fakeNotifier) PublishDiskScan(_ uuid.UUID, j wire.DiskScanJob) { n.jobs = append(n.jobs, j) }

type fixture struct {
	clock  *fakeClock
	store  *Store
	queue  *fakeQueue
	notify *fakeNotifier
	m      *Manager
	org    uuid.UUID
	node   uuid.UUID
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	bs, err := store.OpenBolt(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = bs.Close() })
	st, err := NewStore(bs.DB())
	if err != nil {
		t.Fatal(err)
	}
	f := &fixture{
		clock:  &fakeClock{t: time.Date(2026, 10, 15, 9, 0, 0, 0, time.UTC)},
		store:  st,
		queue:  &fakeQueue{},
		notify: &fakeNotifier{},
		org:    uuid.New(),
		node:   uuid.New(),
	}
	f.m = NewManager(st, f.queue, f.notify, nil, nil, nil, f.clock.Now)
	return f
}

func (f *fixture) request(t *testing.T) Job {
	t.Helper()
	j, err := f.m.Request(context.Background(), f.org, f.node, wire.DiskScanRequest{Root: "/"})
	if err != nil {
		t.Fatalf("request: %v", err)
	}
	return j
}

func (f *fixture) get(t *testing.T, id uuid.UUID) Job {
	t.Helper()
	j, err := f.store.Get(context.Background(), id)
	if err != nil {
		t.Fatalf("get: %v", err)
	}
	return j
}

func resultGzip(t *testing.T) []byte {
	t.Helper()
	// The last line of testdata/scan-linux.ndjson of the sampler.
	return gzipFile(t, "testdata/scan-result.json")
}

func gzipFile(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile(name)
	if err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	_, _ = zw.Write(data)
	_ = zw.Close()
	return buf.Bytes()
}

const progressLine = `{"t":"progress","v":1,"files":10,"dirs":2,"bytes":100,"no_access_dirs":0,"current":"/var","elapsed_ms":2000,"used_bytes":0,"top":[]}`

func TestManagerRequestConflict(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	first := f.request(t)
	if first.State != StateQueued || len(f.queue.msgs) != 1 || f.queue.msgs[0] != "disk_scan" {
		t.Fatalf("job %+v, queue %v", first, f.queue.msgs)
	}
	active, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{})
	if !errors.Is(err, ErrActive) || active.ID != first.ID {
		t.Fatalf("want ErrActive with job %s, got %v %s", first.ID, err, active.ID)
	}
	// Another node is free.
	if _, err := f.m.Request(ctx, f.org, uuid.New(), wire.DiskScanRequest{}); err != nil {
		t.Fatal(err)
	}
	if _, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{MaxDepth: -1}); !errors.Is(err, ErrBadInput) {
		t.Fatalf("want ErrBadInput, got %v", err)
	}
}

// gated sets the plan gate and the sampler versions of the manager.
func (f *fixture) gated(gate PlanGate, versions Versions) {
	f.m = NewManager(f.store, f.queue, f.notify, gate, versions, nil, f.clock.Now)
}

// lastPayload gives the payload of the last control message.
func (f *fixture) lastPayload(t *testing.T) wire.DiskScanPayload {
	t.Helper()
	var p wire.DiskScanPayload
	if err := json.Unmarshal(f.queue.payloads[len(f.queue.payloads)-1], &p); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestManagerRequestMode(t *testing.T) {
	f := newFixture(t)
	f.gated(fakeGate(true), fakeVersions(true))
	ctx := context.Background()
	j, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{Root: "/", Mode: "incremental"})
	if err != nil {
		t.Fatal(err)
	}
	if p := f.lastPayload(t); p.Mode != "incremental" || !p.Index {
		t.Fatalf("payload = %+v", p)
	}
	if j.Mode != "incremental" || j.Wire().Mode != "incremental" || f.get(t, j.ID).Mode != "incremental" {
		t.Fatalf("job = %+v", j)
	}
	if _, err := f.m.Cancel(ctx, j.ID); err != nil {
		t.Fatal(err)
	}

	// A full scan of a paid org with a new sampler keeps the index too.
	j, err = f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{Root: "/"})
	if err != nil {
		t.Fatal(err)
	}
	if p := f.lastPayload(t); p.Mode != "" || !p.Index {
		t.Fatalf("full payload = %+v", p)
	}
	if _, err := f.m.Cancel(ctx, j.ID); err != nil {
		t.Fatal(err)
	}

	n := len(f.queue.msgs)
	zero := 0.0
	for name, req := range map[string]wire.DiskScanRequest{
		"bad mode": {Root: "/", Mode: "fast"},
		"refresh":  {Root: "/home/dev/x", RefreshOf: "~", MinFrac: &zero, Mode: "incremental"},
	} {
		if _, err := f.m.Request(ctx, f.org, f.node, req); !errors.Is(err, ErrBadInput) {
			t.Errorf("%s: err = %v, want ErrBadInput", name, err)
		}
	}
	// A refresh has no index: its limits differ from the scan of the root.
	if _, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{Root: "/home/dev/x", RefreshOf: "~", MinFrac: &zero}); err != nil {
		t.Fatal(err)
	}
	if p := f.lastPayload(t); p.Index || p.Mode != "" {
		t.Fatalf("refresh payload = %+v", p)
	}
	if len(f.queue.msgs) != n+1 {
		t.Fatalf("messages = %d, want %d", len(f.queue.msgs), n+1)
	}
}

func TestManagerRequestPlanGate(t *testing.T) {
	f := newFixture(t)
	f.gated(fakeGate(false), fakeVersions(true))
	ctx := context.Background()
	if _, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{Mode: "incremental"}); !errors.Is(err, ErrPlan) {
		t.Fatalf("err = %v, want ErrPlan", err)
	}
	if len(f.queue.msgs) != 0 {
		t.Fatalf("messages = %v", f.queue.msgs)
	}
	j, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{Mode: "full"})
	if err != nil {
		t.Fatal(err)
	}
	if p := f.lastPayload(t); p.Mode != "full" || p.Index {
		t.Fatalf("payload = %+v", p)
	}
	if _, err := f.m.Cancel(ctx, j.ID); err != nil {
		t.Fatal(err)
	}

	// A nil gate (self-hosted) permits all.
	f.gated(nil, fakeVersions(true))
	if _, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{Mode: "incremental"}); err != nil {
		t.Fatalf("nil gate: %v", err)
	}
	if !f.m.DiskCareAllowed(ctx, f.org) {
		t.Fatal("DiskCareAllowed = false with a nil gate")
	}
}

func TestManagerRequestSamplerOld(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	for name, v := range map[string]Versions{"old": fakeVersions(false), "nil": nil} {
		f.gated(fakeGate(true), v)
		if _, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{Mode: "incremental"}); !errors.Is(err, ErrSamplerOld) {
			t.Fatalf("%s: err = %v, want ErrSamplerOld", name, err)
		}
	}
	j, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{})
	if err != nil {
		t.Fatal(err)
	}
	if p := f.lastPayload(t); p.Index {
		t.Fatalf("payload = %+v", p)
	}
	if j.Mode != "" {
		t.Fatalf("job mode = %q", j.Mode)
	}
}

func TestManagerSaveResultRan(t *testing.T) {
	ctx := context.Background()
	for _, tc := range []struct {
		file, ran, fallback string
		dirsRead            int64
	}{
		{"testdata/scan-result-incremental.json", "incremental", "", 12},
		{"testdata/scan-result-fallback.json", "full", "index_old", 0},
		{"testdata/scan-result.json", "", "", 0},
	} {
		f := newFixture(t)
		f.gated(fakeGate(true), fakeVersions(true))
		j, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{Mode: "incremental"})
		if err != nil {
			t.Fatal(err)
		}
		if j, err = f.m.SaveResult(ctx, j.ID, gzipFile(t, tc.file)); err != nil {
			t.Fatalf("%s: %v", tc.file, err)
		}
		j = f.get(t, j.ID)
		w := j.Wire()
		if j.Ran != tc.ran || j.Fallback != tc.fallback || w.Ran != tc.ran || w.Fallback != tc.fallback || w.Mode != "incremental" {
			t.Errorf("%s: job = %+v", tc.file, w)
		}
		if tc.ran == "" {
			if j.Incremental != nil {
				t.Errorf("%s: incremental = %+v", tc.file, j.Incremental)
			}
			continue
		}
		if inc := w.Incremental; inc == nil || inc.Source != "mtime" || inc.DirsRead != tc.dirsRead || inc.Fallback != tc.fallback || inc.BaseTS == "" {
			t.Errorf("%s: incremental = %+v", tc.file, inc)
		}
		if n := f.notify.jobs[len(f.notify.jobs)-1]; n.Ran != tc.ran {
			t.Errorf("%s: published ran = %q", tc.file, n.Ran)
		}
	}
}

func TestRefreshes(t *testing.T) {
	for _, tc := range []struct {
		scope, root string
		want        bool
	}{
		{"~", "/Users/dev/Library", true},
		{"~", "~/Library", true},
		{"~", `C:\Users\dev\AppData`, true},
		{"~", "", false},
		{"~", "Library", false},
		{"/", "/var", true},
		{"/home/dev", "/home/dev/x", true},
		{"/home/dev/", "/home/dev/x", true},
		{"/home/dev", "/home/devx", false},
		{"/home/dev", "/home/dev", false},
		{"/home/dev", "/srv", false},
		{`C:\Users\dev`, `c:\users\dev\Downloads`, true},
		{`C:\`, `C:\Users`, true},
		{"relative", "relative/x", false},
	} {
		if got := refreshes(tc.scope, tc.root); got != tc.want {
			t.Errorf("refreshes(%q, %q) = %v, want %v", tc.scope, tc.root, got, tc.want)
		}
	}
}

func TestStoreRefreshFields(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	zero := 0.0
	j, err := f.m.Request(ctx, f.org, f.node, wire.DiskScanRequest{Root: "/home/dev/x", MinBytes: 1000, MinFrac: &zero, RefreshOf: "~"})
	if err != nil {
		t.Fatal(err)
	}
	got := f.get(t, j.ID)
	if got.RefreshOf != "~" || got.MinFrac == nil || *got.MinFrac != 0 {
		t.Fatalf("job = %+v", got)
	}
	if w := got.Wire(); w.RefreshOf != "~" || w.MinFrac == nil {
		t.Fatalf("wire = %+v", w)
	}

	// A record from before the fields decodes with empty values.
	old := Job{}
	if err := json.Unmarshal([]byte(`{"id":"`+uuid.NewString()+`","state":"done","root":"/","max_depth":6,"min_bytes":0}`), &old); err != nil {
		t.Fatal(err)
	}
	if old.RefreshOf != "" || old.MinFrac != nil {
		t.Fatalf("old job = %+v", old)
	}
}

func TestManagerProgressFlow(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	j := f.request(t)

	f.clock.Advance(time.Second)
	cancel, err := f.m.Progress(ctx, j.ID, []byte(progressLine))
	if err != nil || cancel {
		t.Fatalf("progress: %v %v", cancel, err)
	}
	j = f.get(t, j.ID)
	if j.State != StateRunning || j.StartedTS == nil || j.Progress == nil || j.Progress.Files != 10 {
		t.Fatalf("job after progress: %+v", j)
	}

	if _, err := f.m.Progress(ctx, j.ID, []byte(`{"t":"result","v":1}`)); !errors.Is(err, ErrBadInput) {
		t.Fatalf("result line on progress: %v", err)
	}
	if _, err := f.m.Progress(ctx, j.ID, []byte(`{"t":"progress","v":9}`)); !errors.Is(err, ErrBadInput) {
		t.Fatalf("bad version: %v", err)
	}

	if _, err := f.m.SaveResult(ctx, j.ID, []byte("not gzip")); !errors.Is(err, ErrBadInput) {
		t.Fatalf("bad gzip: %v", err)
	}
	gz := resultGzip(t)
	j, err = f.m.SaveResult(ctx, j.ID, gz)
	if err != nil {
		t.Fatal(err)
	}
	if j.State != StateDone || j.ResultBytes != int64(len(gz)) || j.FinishedTS == nil {
		t.Fatalf("job after result: %+v", j)
	}
	got, err := f.m.Result(ctx, j.ID)
	if err != nil || !bytes.Equal(got, gz) {
		t.Fatalf("result: %v", err)
	}
	// A final job tells the sampler to stop, and does not change.
	cancel, err = f.m.Progress(ctx, j.ID, []byte(progressLine))
	if err != nil || !cancel {
		t.Fatalf("progress on done job: %v %v", cancel, err)
	}
	if _, err := f.m.SaveResult(ctx, j.ID, gz); !errors.Is(err, ErrFinal) {
		t.Fatalf("second result: %v", err)
	}
}

func TestManagerErrorLine(t *testing.T) {
	f := newFixture(t)
	j := f.request(t)
	_, err := f.m.Progress(context.Background(), j.ID, []byte(`{"t":"error","v":1,"message":"disk scans are off on this host"}`))
	if err != nil {
		t.Fatal(err)
	}
	j = f.get(t, j.ID)
	if j.State != StateFailed || j.Error != "disk scans are off on this host" {
		t.Fatalf("job: %+v", j)
	}
}

func TestManagerCancel(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()

	queued := f.request(t)
	j, err := f.m.Cancel(ctx, queued.ID)
	if err != nil || j.State != StateCancelled {
		t.Fatalf("cancel queued: %+v %v", j, err)
	}
	// Cancel on a final job changes nothing.
	j, err = f.m.Cancel(ctx, queued.ID)
	if err != nil || j.State != StateCancelled {
		t.Fatalf("cancel final: %+v %v", j, err)
	}

	running := f.request(t)
	if _, err := f.m.Progress(ctx, running.ID, []byte(progressLine)); err != nil {
		t.Fatal(err)
	}
	j, err = f.m.Cancel(ctx, running.ID)
	if err != nil || j.State != StateRunning || !j.CancelRequested {
		t.Fatalf("cancel running: %+v %v", j, err)
	}
	cancel, err := f.m.Progress(ctx, running.ID, []byte(progressLine))
	if err != nil || !cancel {
		t.Fatalf("progress after cancel: %v %v", cancel, err)
	}
	if _, err := f.m.Progress(ctx, running.ID, []byte(`{"t":"cancelled","v":1}`)); err != nil {
		t.Fatal(err)
	}
	if j = f.get(t, running.ID); j.State != StateCancelled {
		t.Fatalf("state: %s", j.State)
	}
}

func TestManagerSweepExpiry(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()

	queued := f.request(t)
	f.clock.Advance(QueuedTimeout - time.Second)
	if err := f.m.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if j := f.get(t, queued.ID); j.State != StateQueued {
		t.Fatalf("expired too early: %s", j.State)
	}
	f.clock.Advance(2 * time.Second)
	if err := f.m.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if j := f.get(t, queued.ID); j.State != StateExpired || j.Error == "" || j.FinishedTS == nil {
		t.Fatalf("not expired: %+v", j)
	}

	running := f.request(t)
	if _, err := f.m.Progress(ctx, running.ID, []byte(progressLine)); err != nil {
		t.Fatal(err)
	}
	f.clock.Advance(ProgressTimeout - time.Second)
	if _, err := f.m.Progress(ctx, running.ID, []byte(progressLine)); err != nil {
		t.Fatal(err)
	}
	f.clock.Advance(ProgressTimeout - time.Second)
	if err := f.m.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if j := f.get(t, running.ID); j.State != StateRunning {
		t.Fatalf("failed with recent progress: %s", j.State)
	}
	f.clock.Advance(2 * time.Second)
	if err := f.m.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if j := f.get(t, running.ID); j.State != StateFailed || j.Error == "" {
		t.Fatalf("not failed: %+v", j)
	}
}

func TestManagerNotifyThrottle(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	j := f.request(t) // queued: 1
	for i := 0; i < 5; i++ {
		// The first post changes the state: 2. The others are in 2 s: none.
		if _, err := f.m.Progress(ctx, j.ID, []byte(progressLine)); err != nil {
			t.Fatal(err)
		}
		f.clock.Advance(300 * time.Millisecond)
	}
	if n := len(f.notify.jobs); n != 2 {
		t.Fatalf("want 2 updates, got %d", n)
	}
	f.clock.Advance(NotifyInterval)
	if _, err := f.m.Progress(ctx, j.ID, []byte(progressLine)); err != nil {
		t.Fatal(err)
	}
	// A state change always goes out, also in the interval.
	if _, err := f.m.Cancel(ctx, j.ID); err != nil {
		t.Fatal(err)
	}
	if n := len(f.notify.jobs); n != 4 {
		t.Fatalf("want 4 updates, got %d", n)
	}
	last := f.notify.jobs[3]
	if !last.CancelRequested || last.NodeID != f.node {
		t.Fatalf("last update: %+v", last)
	}
}

func TestStorePrune(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	gz := resultGzip(t)

	var ids []uuid.UUID
	for i := 0; i < 5; i++ {
		j := f.request(t)
		if _, err := f.store.SaveResult(ctx, j.ID, gz, func(j *Job) error {
			j.ResultBytes = int64(len(gz))
			now := f.clock.Now()
			return j.finish(StateDone, now)
		}); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, j.ID)
		f.clock.Advance(time.Hour)
	}
	failed := f.request(t)
	if _, err := f.m.Progress(ctx, failed.ID, []byte(`{"t":"error","v":1,"message":"x"}`)); err != nil {
		t.Fatal(err)
	}
	active := f.request(t)

	n, err := f.store.Prune(ctx, f.clock.Now())
	if err != nil || n != 2 {
		t.Fatalf("prune: %d %v", n, err)
	}
	for i, id := range ids {
		_, err := f.store.Result(ctx, id)
		if keep := i >= 2; keep != (err == nil) {
			t.Errorf("job %d: keep=%v, result err=%v", i, keep, err)
		}
	}

	// After ResultTTL, all final jobs go. The active job stays.
	f.clock.Advance(ResultTTL + time.Hour)
	if _, err := f.store.Prune(ctx, f.clock.Now()); err != nil {
		t.Fatal(err)
	}
	jobs, err := f.store.ListForNode(ctx, f.org, f.node)
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs) != 1 || jobs[0].ID != active.ID {
		t.Fatalf("jobs after TTL: %+v", jobs)
	}
}

func TestStoreListNewestFirst(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	a := f.request(t)
	if _, err := f.m.Cancel(ctx, a.ID); err != nil {
		t.Fatal(err)
	}
	f.clock.Advance(time.Minute)
	b := f.request(t)
	jobs, err := f.store.ListForNode(ctx, f.org, f.node)
	if err != nil || len(jobs) != 2 || jobs[0].ID != b.ID || jobs[1].ID != a.ID {
		t.Fatalf("list: %+v %v", jobs, err)
	}
	if _, err := f.store.Get(ctx, uuid.New()); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("get missing: %v", err)
	}
}

func gzipResult(t *testing.T, r schema.ScanResult) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	if err := json.NewEncoder(zw).Encode(r); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

// done puts a done job of the node that finished ago before now.
func (f *fixture) done(t *testing.T, ago time.Duration, refreshOf string, r schema.ScanResult) Job {
	t.Helper()
	ctx := context.Background()
	at := f.clock.Now().Add(-ago)
	j, err := f.store.Create(ctx, Job{ID: uuid.New(), OrgID: f.org, NodeID: f.node, State: StateQueued, Root: r.Root, RefreshOf: refreshOf, CreatedTS: at.Add(-time.Minute)})
	if err != nil {
		t.Fatal(err)
	}
	gz := gzipResult(t, r)
	j, err = f.store.SaveResult(ctx, j.ID, gz, func(j *Job) error {
		j.ResultBytes = int64(len(gz))
		return j.finish(StateDone, at)
	})
	if err != nil {
		t.Fatal(err)
	}
	return j
}

func TestManagerDiffSelect(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	scanOf := func(b int64) schema.ScanResult { return result("/", dir("var", b)) }
	week := f.done(t, 8*24*time.Hour, "", scanOf(10))
	day := f.done(t, 25*time.Hour, "", scanOf(20))
	prev := f.done(t, 2*time.Hour, "", scanOf(30))
	refresh := f.done(t, time.Hour, "/", scanOf(1000))
	other := f.done(t, 30*time.Minute, "", result("/home/dev", dir("x", 5)))
	last := f.done(t, 0, "", scanOf(100))
	running := f.request(t)

	for _, tc := range []struct {
		name     string
		q        DiffQuery
		from, to Job
	}{
		{"previous", DiffQuery{}, prev, last},
		{"24h", DiffQuery{Since: 24 * time.Hour}, day, last},
		{"7d", DiffQuery{Since: 7 * 24 * time.Hour}, week, last},
		{"to", DiffQuery{To: prev.ID}, day, prev},
		{"from and to", DiffQuery{From: week.ID, To: day.ID}, week, day},
	} {
		t.Run(tc.name, func(t *testing.T) {
			d, err := f.m.Diff(ctx, f.org, f.node, tc.q)
			if err != nil {
				t.Fatal(err)
			}
			if d.From.ID != tc.from.ID || d.To.ID != tc.to.ID {
				t.Fatalf("from %s to %s", d.From.CreatedTS, d.To.CreatedTS)
			}
		})
	}
	d, err := f.m.Diff(ctx, f.org, f.node, DiffQuery{})
	if err != nil || d.Change != 70 || d.Path != "/" || rows(d.Entries) != "/var:grew:70" {
		t.Fatalf("delta = %+v %v", d, err)
	}

	for name, q := range map[string]DiffQuery{
		"refresh":         {From: refresh.ID},
		"not done":        {From: running.ID},
		"from with since": {From: week.ID, Since: time.Hour},
		"depth":           {Depth: 4},
		"negative since":  {Since: -time.Hour},
	} {
		if _, err := f.m.Diff(ctx, f.org, f.node, q); !errors.Is(err, ErrBadInput) {
			t.Errorf("%s: err = %v, want ErrBadInput", name, err)
		}
	}
	if _, err := f.m.Diff(ctx, f.org, f.node, DiffQuery{From: other.ID}); !errors.Is(err, ErrRootMismatch) {
		t.Errorf("other root: err = %v", err)
	}
	if _, err := f.m.Diff(ctx, f.org, f.node, DiffQuery{Path: "/etc"}); !errors.Is(err, ErrPathNotInScan) {
		t.Errorf("path: err = %v", err)
	}
}

func TestManagerDiffNoBase(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	var nb *NoBaseError
	if _, err := f.m.Diff(ctx, f.org, f.node, DiffQuery{}); !errors.As(err, &nb) || !nb.Oldest.IsZero() {
		t.Fatalf("no scan: err = %v", err)
	}
	j := f.done(t, time.Hour, "", result("/", dir("var", 1)))
	_, err := f.m.Diff(ctx, f.org, f.node, DiffQuery{})
	if !errors.Is(err, ErrNoBase) || !errors.As(err, &nb) || !nb.Oldest.Equal(*j.FinishedTS) || nb.Root != "/" {
		t.Fatalf("one scan: err = %v", err)
	}
	f.done(t, 0, "", result("/", dir("var", 2)))
	_, err = f.m.Diff(ctx, f.org, f.node, DiffQuery{Since: 24 * time.Hour})
	if !errors.As(err, &nb) || nb.Since != 24*time.Hour || !nb.Oldest.Equal(*j.FinishedTS) {
		t.Fatalf("since: err = %v", err)
	}
}

func TestManagerDiffOtherNode(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	f.done(t, 0, "", result("/", dir("var", 1)))
	mine := f.node
	f.node = uuid.New()
	theirs := f.done(t, time.Hour, "", result("/", dir("var", 2)))
	f.node = mine
	for _, q := range []DiffQuery{{From: theirs.ID}, {To: theirs.ID}, {From: uuid.New()}} {
		if _, err := f.m.Diff(ctx, f.org, f.node, q); !errors.Is(err, store.ErrNotFound) {
			t.Errorf("%+v: err = %v", q, err)
		}
	}
	if _, err := f.m.Diff(ctx, uuid.New(), f.node, DiffQuery{To: theirs.ID}); !errors.Is(err, store.ErrNotFound) {
		t.Errorf("other org: err = %v", err)
	}
}

func TestStorePruneKeepsDays(t *testing.T) {
	f := newFixture(t)
	ctx := context.Background()
	// 20 results, one each 12 h. The newest is at 09:00 and the others at
	// 21:00 and 09:00 of the days before.
	var jobs []Job
	for i := range 20 {
		jobs = append(jobs, f.done(t, time.Duration(i)*12*time.Hour, "", result("/", dir("var", 1))))
	}
	refresh := f.done(t, 30*time.Hour, "/", result("/", dir("var", 1)))
	if _, err := f.store.Prune(ctx, f.clock.Now()); err != nil {
		t.Fatal(err)
	}
	// The newest 3, and the newest of each UTC day that is not older than
	// ResultTTL: 0 (Oct 15), then 1, 3, … 15 (21:00 of Oct 14 to Oct 7).
	keep := map[int]bool{0: true, 1: true, 2: true, 3: true, 5: true, 7: true, 9: true, 11: true, 13: true, 15: true}
	for i, j := range jobs {
		_, err := f.store.Result(ctx, j.ID)
		if keep[i] != (err == nil) {
			t.Errorf("job %d (%s): keep=%v, result err=%v", i, j.FinishedTS, keep[i], err)
		}
	}
	if _, err := f.store.Result(ctx, refresh.ID); !errors.Is(err, store.ErrNotFound) {
		t.Errorf("refresh: err = %v, want deleted", err)
	}
}
