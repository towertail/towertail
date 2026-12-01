package mcp

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/wire"
)

func agentStat(pid, parent int32, cpu float64) wire.AgentSessionStat {
	return wire.AgentSessionStat{
		PID: pid, StartTS: "2026-11-20T10:00:00Z", Kind: "claude", ParentPID: parent,
		Session: &wire.AgentSession{ID: "s1", Title: "Fix the build", Model: "opus"},
		Drivers: []wire.AgentDriver{{Kind: "tmux", PID: 5}, {Kind: "ssh", PID: 6, Primary: true, Ctx: map[string]string{"from": "10.0.0.2"}}},
		Cwd:     "/srv/app", Repo: "app", CPUAvg: cpu, CPUMax: cpu * 2, RSSMax: 1 << 30, ProcsMax: 4, TopName: "node",
	}
}

func TestAISessionsHost(t *testing.T) {
	f := newFake()
	alert := uuid.New()
	top, sub := agentStat(100, 0, 80), agentStat(101, 100, 20)
	top.AlertID = &alert
	f.agents = wire.NodeAgents{From: now.Add(-time.Hour), To: now, Clamped: true, Sessions: []wire.AgentSessionStat{top, sub}}
	cs := connect(t, f, tokenA())
	out := decode[AISessionsOut](t, call(t, cs, "ai_sessions", map[string]any{"host": "web-1", "by": "mem", "limit": 5}))
	if r := f.gotAgents; r.OrgID != orgA || r.NodeID != f.nodes[0].ID || r.By != "mem" || r.Limit != 5 || !r.To.Equal(now) || !r.From.Equal(now.Add(-time.Hour)) {
		t.Fatalf("request = %+v", r)
	}
	if out.Range == nil || out.Range.To != "2026-11-20T12:00:00Z" || !out.Clamped || out.Idle != nil || len(out.Sessions) != 2 {
		t.Fatalf("out = %+v", out)
	}
	a, b := out.Sessions[0], out.Sessions[1]
	if a.Host != "web-1" || a.Title != "Fix the build" || a.SessionID != "s1" || a.Model != "opus" || a.Driver != "ssh" || a.DriverCtx["from"] != "10.0.0.2" ||
		a.Cwd != "/srv/app" || a.CPUAvg != 80 || a.CPUMax != 160 || a.MemMax != 1<<30 || a.Procs != 4 || a.Top != "node" || a.AlertID != alert.String() || a.Sub {
		t.Errorf("top = %+v", a)
	}
	if !b.Sub || b.AlertID != "" {
		t.Errorf("sub = %+v", b)
	}
}

func TestAISessionsFleet(t *testing.T) {
	f := newFake()
	f.fleetAgents = wire.FleetAgents{From: now.Add(-24 * time.Hour), To: now, Sessions: []wire.FleetAgentSession{
		{AgentSessionStat: agentStat(7, 0, 50), NodeID: f.nodes[1].ID, Host: "db-1"},
		{AgentSessionStat: agentStat(8, 0, 10), NodeID: f.nodes[0].ID, Host: "web-1"},
	}}
	cs := connect(t, f, tokenA())
	out := decode[AISessionsOut](t, call(t, cs, "ai_sessions", map[string]any{"range": "24h"}))
	if r := f.gotFleet; r.OrgID != orgA || r.Limit != 20 || r.By != "" || !r.From.Equal(now.Add(-24*time.Hour)) {
		t.Fatalf("request = %+v", r)
	}
	if len(out.Sessions) != 2 || out.Sessions[0].Host != "db-1" || out.Sessions[1].Host != "web-1" || out.Sessions[1].Sub {
		t.Fatalf("out = %+v", out)
	}
	empty := newFake()
	if got := decode[AISessionsOut](t, call(t, connect(t, empty, tokenA()), "ai_sessions", nil)); got.Sessions == nil || len(got.Sessions) != 0 {
		t.Fatalf("empty = %+v", got)
	}
}

type fakeLive map[uuid.UUID]*wire.AgentList

func (l fakeLive) Latest(id uuid.UUID) *wire.AgentList { return l[id] }

func TestAISessionsAt(t *testing.T) {
	f := newFake()
	web := f.nodes[0]
	list := &wire.AgentList{
		Total: 4, Active: 2, Idle: wire.AgentIdle{Count: 2, CPUPct: 1.5, RSS: 2048, Items: []wire.AgentIdleItem{
			{PID: 300, StartTS: "2026-11-20T09:00:00Z", Kind: "codex", Driver: "tmux", CPUPct: 1, RSS: 1024, Session: &wire.AgentSession{Title: "Idle one"}},
		}},
		Items: []wire.AgentItem{
			{PID: 200, StartTS: "2026-11-20T10:00:00Z", Kind: "claude", ParentPID: 100, CPUPct: 90, RSS: 100, Procs: 2},
			{PID: 100, StartTS: "2026-11-20T09:00:00Z", Kind: "claude", CPUPct: 10, RSS: 900, Procs: 5, Top: &wire.AgentTop{PID: 101, Name: "go", CPUPct: 8}},
		},
	}
	cs := connectOpts(t, f, tokenA(), func(o *Options) { o.Agents = fakeLive{web.ID: list} })
	out := decode[AISessionsOut](t, call(t, cs, "ai_sessions", map[string]any{"host": "web-1", "at": "now"}))
	if out.Range != nil || out.At != "2026-11-20T12:00:00Z" || len(out.Sessions) != 2 || out.Idle == nil || out.Idle.Count != 2 || out.Idle.MemBytes != 2048 || len(out.Idle.Sessions) != 1 || out.Idle.Sessions[0].Title != "Idle one" {
		t.Fatalf("out = %+v", out)
	}
	if s := out.Sessions; s[0].PID != 200 || !s[0].Sub || s[1].PID != 100 || s[1].Sub || s[1].Top != "go" {
		t.Fatalf("sessions = %+v", out.Sessions)
	}
	byMem := decode[AISessionsOut](t, call(t, cs, "ai_sessions", map[string]any{"host": "web-1", "at": "now", "by": "mem", "limit": 1}))
	if len(byMem.Sessions) != 1 || byMem.Sessions[0].PID != 100 {
		t.Fatalf("by mem = %+v", byMem.Sessions)
	}
	for name, tc := range map[string]struct {
		args map[string]any
		want string
	}{
		"no host":   {map[string]any{"at": "now"}, "at needs host"},
		"not now":   {map[string]any{"host": "web-1", "at": "now-1h"}, "at must be now"},
		"and range": {map[string]any{"host": "web-1", "at": "now", "range": "1h"}, "not together"},
		"no data":   {map[string]any{"host": "db-1", "at": "now"}, "no live"},
	} {
		if res := call(t, cs, "ai_sessions", tc.args); !res.IsError || !strings.Contains(text(res), tc.want) {
			t.Errorf("%s: %q, want %q", name, text(res), tc.want)
		}
	}
}

func TestAISessionsBadBy(t *testing.T) {
	cs := connect(t, newFake(), tokenA())
	for name, tc := range map[string]struct {
		args map[string]any
		want string
	}{
		"by":      {map[string]any{"by": "io"}, "by must be cpu or mem"},
		"limit":   {map[string]any{"limit": 51}, "limit must be 1 to 50"},
		"host":    {map[string]any{"host": "ghost"}, "host not found"},
		"range":   {map[string]any{"range": "1m"}, "range must be"},
		"from/to": {map[string]any{"to": "2026-11-20T10:00:00Z"}, "to needs from"},
	} {
		if res := call(t, cs, "ai_sessions", tc.args); !res.IsError || !strings.Contains(text(res), tc.want) {
			t.Errorf("%s: %v %q, want %q", name, res.IsError, text(res), tc.want)
		}
	}
}

// The frozen set has no ai_sessions and no new output key.
func TestV1HasNoAgentFields(t *testing.T) {
	f := newFake()
	s := newServer(f)
	cs := connectSet(t, s, ToolSetV1, tokenA())
	list, err := cs.ListTools(t.Context(), nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, tl := range list.Tools {
		if tl.Name == "ai_sessions" {
			t.Fatal("v1 has ai_sessions")
		}
	}
	for tool, args := range map[string]map[string]any{
		"host_rules":    {"host": "web-1"},
		"top_processes": {"host": "web-1", "at": "now"},
		"reference":     {"topic": "thresholds"},
	} {
		res := call(t, cs, tool, args)
		raw, _ := json.Marshal(res.StructuredContent)
		if res.IsError || strings.Contains(string(raw), `"agents"`) || strings.Contains(string(raw), "agent_pid") {
			t.Errorf("%s: error %v, output %s", tool, res.IsError, raw)
		}
	}
}
