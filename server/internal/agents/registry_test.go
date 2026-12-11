package agents

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/wire"
)

type fakeReader struct {
	sampler string
	found   bool
	err     error
	calls   int
}

func (f *fakeReader) HostFacts(context.Context, uuid.UUID, uuid.UUID, time.Time) (clickhouse.HostFacts, bool, error) {
	f.calls++
	return clickhouse.HostFacts{Sampler: f.sampler}, f.found, f.err
}

func TestSupportsVersion(t *testing.T) {
	cases := map[string]bool{
		"1.7.0+abc":  false,
		"1.7.99":     false,
		"1.8.0+abc":  true,
		"1.10.0":     true,
		"v2.0.0":     true,
		"0.0.0+dev":  true,
		"dev":        false,
		"":           false,
		"1.8.0-rc.1": true,
	}
	for v, want := range cases {
		r := NewRegistry(nil, nil)
		node := uuid.New()
		r.Observe(node, v, nil)
		if got := r.Supports(context.Background(), uuid.Nil, node); got != want {
			t.Errorf("Supports(%q) = %v, want %v", v, got, want)
		}
	}
}

func TestRegistryAtLeast(t *testing.T) {
	cases := map[string]bool{
		"1.10.1":     false,
		"1.11.0+abc": true,
		"1.12.0":     true,
		"0.0.0+dev":  true,
	}
	for v, want := range cases {
		r := NewRegistry(nil, nil)
		node := uuid.New()
		r.Observe(node, v, nil)
		if got := r.AtLeast(context.Background(), uuid.Nil, node, "1.11.0"); got != want {
			t.Errorf("AtLeast(%q, 1.11.0) = %v, want %v", v, got, want)
		}
	}
}

func TestSupportsMissReadsFacts(t *testing.T) {
	f := &fakeReader{sampler: "1.8.0", found: true}
	r := NewRegistry(f, nil)
	node := uuid.New()
	for range 2 {
		if !r.Supports(context.Background(), uuid.Nil, node) {
			t.Fatal("Supports = false, want true")
		}
	}
	if f.calls != 1 {
		t.Fatalf("reads = %d, want 1", f.calls)
	}
}

func TestSupportsReadFailure(t *testing.T) {
	node := uuid.New()
	for name, f := range map[string]*fakeReader{
		"error":  {err: errors.New("down")},
		"no row": {},
	} {
		if NewRegistry(f, nil).Supports(context.Background(), uuid.Nil, node) {
			t.Errorf("%s: Supports = true, want false", name)
		}
	}
}

func TestSupportsNoReader(t *testing.T) {
	if NewRegistry(nil, nil).Supports(context.Background(), uuid.Nil, uuid.New()) {
		t.Fatal("Supports = true, want false")
	}
}

func TestSessionFindsIdleItem(t *testing.T) {
	const ts = "2026-04-23T10:00:00.250Z"
	start, _ := time.Parse(time.RFC3339Nano, ts)
	r := NewRegistry(nil, nil)
	node := uuid.New()
	r.Observe(node, "1.8.0", &wire.AgentList{
		Items: []wire.AgentItem{{PID: 10, StartTS: ts, Kind: "claude", Session: &wire.AgentSession{Title: "busy"}}},
		Idle: wire.AgentIdle{Items: []wire.AgentIdleItem{
			{PID: 20, StartTS: ts, Kind: "codex", Session: &wire.AgentSession{Title: "quiet"}},
		}},
	})
	kind, title, ok := r.Session(node, SessionKey{PID: 20, Start: start.Unix()})
	if !ok || kind != "codex" || title != "quiet" {
		t.Fatalf("idle = %q %q %v", kind, title, ok)
	}
	if _, title, ok := r.Session(node, SessionKey{PID: 10, Start: start.Unix()}); !ok || title != "busy" {
		t.Fatalf("item = %q %v", title, ok)
	}
	if _, _, ok := r.Session(node, SessionKey{PID: 20, Start: start.Unix() + 1}); ok {
		t.Fatal("a reused pid must not match")
	}
	if _, _, ok := r.Session(uuid.New(), SessionKey{PID: 20, Start: start.Unix()}); ok {
		t.Fatal("unknown node must not match")
	}
}

func TestRegistrySweep(t *testing.T) {
	now := time.Now()
	r := NewRegistry(nil, func() time.Time { return now })
	old, fresh := uuid.New(), uuid.New()
	list := &wire.AgentList{Total: 1}
	r.Observe(old, "1.8.0", list)
	now = now.Add(50 * time.Minute)
	r.Observe(fresh, "1.8.0", list)
	now = now.Add(20 * time.Minute)
	r.Sweep(time.Hour)
	if r.Latest(old) != nil {
		t.Error("old node kept")
	}
	if r.Latest(fresh) == nil {
		t.Error("fresh node dropped")
	}
}
