package scan

import (
	"context"
	"log/slog"
	"math"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/store"
)

func ptr[T any](v T) *T { return &v }

func TestDailyOn(t *testing.T) {
	on, off := ptr(true), ptr(false)
	for _, c := range []struct {
		name        string
		host, org   *bool
		incremental bool
		want        bool
	}{
		{"host wins over org", off, on, true, false},
		{"host on", on, off, false, true},
		{"org wins over the rule", nil, off, true, false},
		{"org on", nil, on, false, true},
		{"rule: incremental", nil, nil, true, true},
		{"rule: old sampler", nil, nil, false, false},
	} {
		n := store.Node{DailyScan: &store.DailyScan{On: c.host}}
		if got := DailyOn(n, store.ServerSettings{DailyScan: c.org}, c.incremental); got != c.want {
			t.Errorf("%s: got %v", c.name, got)
		}
	}
	if !DailyOn(store.Node{}, store.ServerSettings{}, true) {
		t.Error("nil DailyScan must follow the rule")
	}
}

const gb = 1_000_000_000

func TestSuggestDaily(t *testing.T) {
	now := time.Date(2026, 10, 15, 12, 0, 0, 0, time.UTC)
	series := func(mount string, total uint64, used func(h int) uint64) []MountUse {
		var out []MountUse
		for h := 48; h >= 0; h-- {
			out = append(out, MountUse{Mount: mount, At: now.Add(-time.Duration(h) * time.Hour), Used: used(48 - h), Total: total})
		}
		return out
	}
	flat := func(v uint64) func(int) uint64 { return func(int) uint64 { return v } }

	if h := SuggestDaily(series("/", 100*gb, flat(50*gb)), now); h != nil {
		t.Fatalf("healthy disk: %+v", h)
	}

	h := SuggestDaily(append(series("/", 100*gb, flat(86*gb)), series("/data", 100*gb, flat(10*gb))...), now)
	if h == nil || h.Mount != "/" || !slices.Equal(h.Reasons, []string{HintDiskFull}) || math.Abs(h.UsedRatio-0.86) > 1e-9 {
		t.Fatalf("full disk: %+v", h)
	}

	// +12 GB in the last 24 h, flat before.
	h = SuggestDaily(series("/", 1000*gb, func(i int) uint64 {
		if i <= 24 {
			return 100 * gb
		}
		return 100*gb + uint64(i-24)*gb/2
	}), now)
	if h == nil || !slices.Contains(h.Reasons, HintFastGrowth) || h.Growth24h != 12*gb {
		t.Fatalf("fast growth: %+v", h)
	}

	// 40 GB free, 8 GB a day: full in 5 days.
	perHour := uint64(8 * gb / 24)
	h = SuggestDaily(series("/", 100*gb, func(i int) uint64 { return 60*gb - 48*perHour + uint64(i)*perHour }), now)
	if h == nil || !slices.Equal(h.Reasons, []string{HintFillsSoon}) || h.DaysToFull == nil || math.Abs(*h.DaysToFull-5) > 0.01 {
		t.Fatalf("fills soon: %+v", h)
	}

	// Stale points give no hint.
	if h := SuggestDaily(series("/", 100*gb, flat(90*gb)), now.Add(48*time.Hour)); h != nil {
		t.Fatalf("stale: %+v", h)
	}
}

type fakeSettings struct{ s store.ServerSettings }

func (f fakeSettings) GetSettings(context.Context, uuid.UUID) (store.ServerSettings, error) {
	return f.s, nil
}

// logRecorder keeps the levels of the log records.
type logRecorder struct {
	mu     sync.Mutex
	levels []slog.Level
}

func (r *logRecorder) Enabled(context.Context, slog.Level) bool { return true }
func (r *logRecorder) Handle(_ context.Context, rec slog.Record) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.levels = append(r.levels, rec.Level)
	return nil
}
func (r *logRecorder) WithAttrs([]slog.Attr) slog.Handler { return r }
func (r *logRecorder) WithGroup(string) slog.Handler      { return r }

func (r *logRecorder) count(l slog.Level) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	n := 0
	for _, x := range r.levels {
		if x == l {
			n++
		}
	}
	return n
}

type dailyFixture struct {
	*fixture
	s    *Scheduler
	logs *logRecorder
	node store.Node
}

// newDailyFixture is a fixture at 2026-10-15 03:01 UTC with a node that has
// the daily scan on at 03:00 UTC.
func newDailyFixture(t *testing.T, plan, fresh bool) *dailyFixture {
	t.Helper()
	f := &dailyFixture{fixture: newFixture(t), logs: &logRecorder{}}
	f.clock.t = time.Date(2026, 10, 15, 3, 1, 0, 0, time.UTC)
	f.gated(fakeGate(plan), fakeVersions(fresh))
	f.node = store.Node{ID: f.fixture.node, AllowDiskScan: true, DailyScan: &store.DailyScan{On: ptr(true)}}
	f.s = NewScheduler(f.m, fakeSettings{}, fakeVersions(fresh), slog.New(f.logs), f.clock.Now)
	return f
}

// seen calls Seen and waits for the check.
func (f *dailyFixture) seen() {
	f.s.Seen(context.Background(), f.org, f.node)
	f.s.wait()
}

// put adds a job of the node with the state and the create time.
func (f *dailyFixture) put(t *testing.T, state State, created time.Time, root string) Job {
	t.Helper()
	j := Job{ID: uuid.New(), OrgID: f.org, NodeID: f.fixture.node, State: state, Root: root, CreatedTS: created}
	if state.Final() {
		end := created.Add(time.Minute)
		j.FinishedTS = &end
	}
	j, err := f.store.Create(context.Background(), j)
	if err != nil {
		t.Fatal(err)
	}
	return j
}

func (f *dailyFixture) jobs(t *testing.T) []Job {
	t.Helper()
	jobs, err := f.store.ListForNode(context.Background(), f.org, f.fixture.node)
	if err != nil {
		t.Fatal(err)
	}
	return jobs
}

func TestSchedulerDue(t *testing.T) {
	f := newDailyFixture(t, true, true)
	f.put(t, StateDone, time.Date(2026, 10, 14, 3, 1, 0, 0, time.UTC), "/")

	f.clock.t = time.Date(2026, 10, 15, 2, 50, 0, 0, time.UTC)
	f.seen()
	if len(f.queue.msgs) != 0 {
		t.Fatalf("before the slot: %v", f.queue.msgs)
	}
	f.clock.t = time.Date(2026, 10, 15, 3, 1, 0, 0, time.UTC)
	f.seen()
	if len(f.queue.msgs) != 1 {
		t.Fatalf("at the slot: %v", f.queue.msgs)
	}
	if j := f.jobs(t)[0]; j.Origin != OriginDaily || j.Wire().Origin != "daily" {
		t.Fatalf("job = %+v", j)
	}
	f.clock.Advance(time.Minute)
	f.seen()
	if len(f.queue.msgs) != 1 {
		t.Fatalf("second sample: %v", f.queue.msgs)
	}

	// A host that was offline at the slot gets its scan at its first sample.
	g := newDailyFixture(t, true, true)
	g.put(t, StateDone, time.Date(2026, 10, 14, 3, 1, 0, 0, time.UTC), "/")
	g.clock.t = time.Date(2026, 10, 15, 9, 0, 0, 0, time.UTC)
	g.seen()
	if len(g.queue.msgs) != 1 || g.jobs(t)[0].CreatedTS != g.clock.t {
		t.Fatalf("offline host: %v", g.queue.msgs)
	}
}

func TestSchedulerSkipsRecentScan(t *testing.T) {
	f := newDailyFixture(t, true, true)
	f.put(t, StateDone, time.Date(2026, 10, 14, 20, 0, 0, 0, time.UTC), "/")
	f.seen()
	if len(f.queue.msgs) != 0 {
		t.Fatalf("queue = %v", f.queue.msgs)
	}
	// A cancelled scan does not count.
	g := newDailyFixture(t, true, true)
	g.put(t, StateCancelled, time.Date(2026, 10, 14, 20, 0, 0, 0, time.UTC), "/")
	g.seen()
	if len(g.queue.msgs) != 1 {
		t.Fatalf("cancelled: %v", g.queue.msgs)
	}
}

func TestSchedulerGates(t *testing.T) {
	for name, mod := range map[string]func(*dailyFixture){
		"plan":       func(f *dailyFixture) { f.gated(fakeGate(false), fakeVersions(true)); f.s.m = f.m },
		"scans off":  func(f *dailyFixture) { f.node.AllowDiskScan = false },
		"daily off":  func(f *dailyFixture) { f.node.DailyScan.On = ptr(false) },
		"old, unset": func(f *dailyFixture) { f.node.DailyScan = nil; f.s.versions = fakeVersions(false) },
	} {
		f := newDailyFixture(t, true, true)
		mod(f)
		f.seen()
		if len(f.queue.msgs) != 0 {
			t.Errorf("%s: queue = %v", name, f.queue.msgs)
		}
	}
}

func TestSchedulerMode(t *testing.T) {
	for fresh, want := range map[bool]string{true: "incremental", false: "full"} {
		f := newDailyFixture(t, true, fresh)
		f.seen()
		if len(f.queue.msgs) != 1 {
			t.Fatalf("fresh %v: queue = %v", fresh, f.queue.msgs)
		}
		if p := f.lastPayload(t); p.Mode != want {
			t.Errorf("fresh %v: mode = %q, want %q", fresh, p.Mode, want)
		}
	}
}

func TestSchedulerRoot(t *testing.T) {
	f := newDailyFixture(t, true, true)
	f.put(t, StateDone, time.Date(2026, 10, 13, 9, 0, 0, 0, time.UTC), "/data")
	f.put(t, StateFailed, time.Date(2026, 10, 14, 9, 0, 0, 0, time.UTC), "/other")
	f.seen()
	if j := f.jobs(t)[0]; j.Root != "/data" || j.Origin != OriginDaily {
		t.Fatalf("job = %+v", j)
	}
}

func TestSchedulerActive(t *testing.T) {
	f := newDailyFixture(t, true, true)
	f.put(t, StateQueued, time.Date(2026, 10, 13, 9, 0, 0, 0, time.UTC), "/")
	f.seen()
	if len(f.queue.msgs) != 0 || f.logs.count(slog.LevelWarn) != 0 || f.logs.count(slog.LevelDebug) != 1 {
		t.Fatalf("queue %v, logs %v", f.queue.msgs, f.logs.levels)
	}
}

func TestSchedulerState(t *testing.T) {
	f := newDailyFixture(t, true, true)
	ctx := context.Background()
	full := []MountUse{{Mount: "/", At: f.clock.t, Used: 90 * gb, Total: 100 * gb}}

	st, err := f.s.State(ctx, f.org, f.node, full)
	if err != nil {
		t.Fatal(err)
	}
	// Due now: no scan since the slot.
	if !st.Effective || st.Next == nil || !st.Next.Equal(f.clock.t) || st.Hint != nil || st.HourUTC != 3 {
		t.Fatalf("state = %+v", st)
	}
	f.seen()
	st, _ = f.s.State(ctx, f.org, f.node, full)
	if st.Last == nil || st.Last.Origin != OriginDaily || !st.Next.Equal(time.Date(2026, 10, 16, 3, 0, 0, 0, time.UTC)) {
		t.Fatalf("after the scan: %+v", st)
	}

	f.node.DailyScan.On = nil
	f.s.settings = fakeSettings{s: store.ServerSettings{DailyScan: ptr(false)}}
	st, _ = f.s.State(ctx, f.org, f.node, full)
	if st.On || st.Effective || st.Next != nil || st.Hint == nil || st.Hint.Reasons[0] != HintDiskFull || *st.OrgDefault {
		t.Fatalf("off: %+v", st)
	}
	f.node.DailyScan.HintUntil = ptr(f.clock.t.Add(time.Hour))
	if st, _ = f.s.State(ctx, f.org, f.node, full); st.Hint != nil {
		t.Fatal("hint during later")
	}
	f.node.DailyScan.HintUntil = nil
	f.node.DailyScan.HintNever = true
	if st, _ = f.s.State(ctx, f.org, f.node, full); st.Hint != nil {
		t.Fatal("hint after never")
	}
}
