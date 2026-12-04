package alerter

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
)

var t0 = time.Unix(1700000000, 0).UTC()

// fill records one level each step from the start, with n points.
func fill(w *sustainWindow, t Tint, step time.Duration, n int, keep time.Duration) {
	for i := range n {
		w.record(t, t0.Add(time.Duration(i)*step), keep)
	}
}

func TestSustainWindow_NotReadyUntilCovered(t *testing.T) {
	var w sustainWindow
	keep := 5 * time.Minute
	fill(&w, TintCritical, 10*time.Second, 25, keep) // 0..240 s
	if _, ok := w.level(keep, 0.8); ok {
		t.Fatal("4 min of critical is ready for 5 min")
	}
	w.record(TintCritical, t0.Add(300*time.Second), keep)
	if got, ok := w.level(keep, 0.8); !ok || got != TintCritical {
		t.Fatalf("5 min: %v, %v", got, ok)
	}
}

func TestSustainWindow_Tolerance(t *testing.T) {
	var w sustainWindow
	keep := 5 * time.Minute
	// Critical for 255 s of 300 s (85 %), then ok for 45 s.
	w.record(TintCritical, t0, keep)
	w.record(TintOK, t0.Add(255*time.Second), keep)
	w.record(TintOK, t0.Add(300*time.Second), keep)
	if got, ok := w.level(keep, 0.8); !ok || got != TintCritical {
		t.Fatalf("tolerance 0.8: %v, %v", got, ok)
	}
	if got, ok := w.level(keep, 0.9); !ok || got != TintOK {
		t.Fatalf("tolerance 0.9: %v, %v", got, ok)
	}
}

func TestSustainWindow_WarnCountsInWarnLevel(t *testing.T) {
	var w sustainWindow
	keep := time.Minute
	w.record(TintWarn, t0, keep)
	w.record(TintCritical, t0.Add(30*time.Second), keep)
	w.record(TintCritical, t0.Add(60*time.Second), keep)
	if got, _ := w.level(keep, 0.8); got != TintWarn {
		t.Fatalf("half critical, all warn or worse: %v", got)
	}
}

func TestSustainWindow_TimeGoesBack(t *testing.T) {
	var w sustainWindow
	keep := time.Minute
	fill(&w, TintCritical, 10*time.Second, 7, keep)
	w.record(TintOK, t0.Add(5*time.Second), keep)
	if len(w.points) != 1 {
		t.Fatalf("points = %d, want 1", len(w.points))
	}
	if _, ok := w.level(keep, 0.8); ok {
		t.Fatal("a cleared window is ready")
	}
}

func TestSustainWindow_ZeroSustain(t *testing.T) {
	var w sustainWindow
	if _, ok := w.level(0, 0.8); ok {
		t.Fatal("an empty window is ready")
	}
	w.record(TintCritical, t0, 0)
	w.record(TintWarn, t0.Add(time.Second), 0)
	if got, ok := w.level(0, 0.8); !ok || got != TintWarn {
		t.Fatalf("zero sustain: %v, %v", got, ok)
	}
	if len(w.points) != 1 {
		t.Fatalf("points = %d, want 1", len(w.points))
	}
}

func TestNodeSeen_Timeout(t *testing.T) {
	for _, tc := range []struct {
		name                  string
		interval, order, prev time.Duration
		want                  time.Duration
	}{
		{"default", 10 * time.Second, 0, 0, 60 * time.Second},
		{"slow interval", 30 * time.Second, 0, 0, 100 * time.Second},
		{"live", 5 * time.Second, 5 * time.Second, 0, 60 * time.Second},
		{"idle order", 5 * time.Second, 10 * time.Second, 0, 60 * time.Second},
		{"slow order", 5 * time.Second, 30 * time.Second, 0, 100 * time.Second},
		{"idle to live", 5 * time.Second, 5 * time.Second, 30 * time.Second, 100 * time.Second},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := &nodeSeen{at: t0, interval: tc.interval, order: tc.order, prevOrder: tc.prev}
			if got := s.timeout(); got != tc.want {
				t.Fatalf("timeout = %v, want %v", got, tc.want)
			}
			if s.due(t0.Add(tc.want)) || !s.due(t0.Add(tc.want+time.Second)) {
				t.Fatal("due must switch after the timeout")
			}
		})
	}
	s := newNodeSeen(t0)
	s.graceUntil = t0.Add(5 * time.Minute)
	if s.due(t0.Add(4 * time.Minute)) {
		t.Fatal("due before graceUntil")
	}
	if !s.due(t0.Add(5 * time.Minute)) {
		t.Fatal("not due after graceUntil")
	}
}

func TestLoadSkipsAgentSession(t *testing.T) {
	clock := newClock()
	org, id := uuid.New(), uuid.New()
	at := clock.Now().Add(-time.Hour)
	st := restoredStore{rows: []clickhouse.TintRow{
		{OrgID: org, NodeID: id, Metric: "agent_session/812/1799000000/sessionCpu", Tint: "warn", TS: at, AlertID: uuid.New()},
		{OrgID: org, NodeID: id, Metric: "agent_total", Tint: "warn", TS: at, AlertID: uuid.New()},
	}}
	e := New(nil, clock, nil, st, newFakeConfig(instantSettings()))
	if err := e.Load(context.Background()); err != nil {
		t.Fatal(err)
	}
	session := stateKey{org: org, node: id, metric: "agent_session/812/1799000000/sessionCpu"}
	total := stateKey{org: org, node: id, metric: "agent_total"}
	if e.states[session] != nil || e.open[session] != nil {
		t.Error("a session state was restored")
	}
	if e.states[total] == nil || e.open[total] == nil {
		t.Error("the total state was not restored")
	}
}
