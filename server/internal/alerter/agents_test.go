package alerter

import (
	"context"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

const agCores, agMem = 8, int64(16 << 30)

func agItem(cpu float64, rss int64) wire.AgentItem {
	return wire.AgentItem{
		PID: 812, StartTS: lpStarted.Format(time.RFC3339), Kind: "claude",
		Session: &wire.AgentSession{ID: "s1", Title: "Fix login", Model: "opus"},
		Drivers: []wire.AgentDriver{{Kind: "ssh", PID: 700}, {Kind: "cursor", PID: 701, Primary: true, Ctx: map[string]string{"workspace": "app"}}},
		Cwd:     "/home/dev/app", Repo: "app", CPUPct: cpu, RSS: rss, Procs: 4,
		Top: &wire.AgentTop{PID: 900, Name: "node", CPUPct: cpu / 2},
	}
}

func agSample(total float64, items ...wire.AgentItem) wire.Sample {
	var s wire.Sample
	s.CPU.Cores, s.Mem.Total = agCores, agMem
	s.Agents = &wire.AgentList{CPUPct: total, Items: items}
	for _, it := range items {
		s.Agents.RSS += it.RSS
	}
	if total == 0 {
		s.Agents.CPUPct = 0
		for _, it := range items {
			s.Agents.CPUPct += it.CPUPct
		}
	}
	return s
}

// agEnv is an engine with the default agent rule and one enabled node.
type agEnv struct {
	e    *Engine
	cfg  *fakeConfig
	sink *capturingSink
	st   *recordingStore
	org  uuid.UUID
	id   uuid.UUID
	node store.Node
	t0   time.Time
}

func newAgEnv(t *testing.T) *agEnv {
	t.Helper()
	cfg := newFakeConfig(instantSettings())
	v := &agEnv{cfg: cfg, sink: &capturingSink{}, st: &recordingStore{}, org: uuid.New(), id: uuid.New(), t0: lpT0}
	v.node = notifyNode(v.id)
	v.e = New(nil, newClock(), v.sink, v.st, cfg)
	return v
}

// run sends one sample each second from..through.
func (v *agEnv) run(from, through int, smp func(sec int) wire.Sample) {
	for s := from; s <= through; s++ {
		v.e.EvaluateAgents(context.Background(), v.org, v.id, &v.node, smp(s), v.t0.Add(time.Duration(s)*time.Second))
	}
}

func steady(smp wire.Sample) func(int) wire.Sample { return func(int) wire.Sample { return smp } }

func (v *agEnv) metrics() []string {
	var out []string
	v.st.mu.Lock()
	defer v.st.mu.Unlock()
	for _, e := range v.st.events {
		out = append(out, e.Metric+"="+e.Tint)
	}
	return out
}

func agKey(limit string) string {
	return "agent_session/812/" + "1799000000/" + limit
}

func TestAgentSessionCPUWarn(t *testing.T) {
	v := newAgEnv(t)
	hot := steady(agSample(0, agItem(150, 1<<20)))
	v.run(0, 299, hot)
	if got := v.sink.snapshot(); len(got) != 0 {
		t.Fatalf("at 299 s: %+v", got)
	}
	v.run(300, 310, hot)
	got := v.sink.snapshot()
	if len(got) != 1 || got[0].Kind != "agent_session" || got[0].Metric != "agent_session" || got[0].Tint != "warn" {
		t.Fatalf("events = %+v", got)
	}
	if m := v.metrics(); !slices.Equal(m, []string{agKey("sessionCpu") + "=warn"}) {
		t.Fatalf("keys = %v", m)
	}
}

func TestAgentSessionHostCritical(t *testing.T) {
	v := newAgEnv(t)
	v.run(0, 119, steady(agSample(0, agItem(450, 1<<20))))
	if got := v.sink.snapshot(); len(got) != 0 {
		t.Fatalf("at 119 s: %+v", got)
	}
	v.run(120, 120, steady(agSample(0, agItem(450, 1<<20))))
	if m := v.metrics(); !slices.Equal(m, []string{agKey("sessionHost") + "=critical"}) {
		t.Fatalf("keys = %v", m)
	}
}

func TestAgentSessionMemWarn(t *testing.T) {
	v := newAgEnv(t)
	hot := steady(agSample(0, agItem(10, agMem*30/100)))
	v.run(0, 119, hot)
	if got := v.sink.snapshot(); len(got) != 0 {
		t.Fatalf("at 119 s: %+v", got)
	}
	v.run(120, 120, hot)
	if m := v.metrics(); !slices.Equal(m, []string{agKey("sessionMem") + "=warn"}) {
		t.Fatalf("keys = %v", m)
	}
}

func TestAgentTotalWarn(t *testing.T) {
	v := newAgEnv(t)
	// 85 % of 8 cores, spread over small sessions.
	hot := steady(agSample(680, agItem(40, 1<<20)))
	v.run(0, 299, hot)
	if got := v.sink.snapshot(); len(got) != 0 {
		t.Fatalf("at 299 s: %+v", got)
	}
	v.run(300, 300, hot)
	got := v.sink.snapshot()
	if len(got) != 1 || got[0].Kind != "agent_session" || got[0].Metric != "agent_total" || got[0].Tint != "warn" {
		t.Fatalf("events = %+v", got)
	}
}

func TestAgentSessionGoneRecovers(t *testing.T) {
	v := newAgEnv(t)
	v.run(0, 300, steady(agSample(0, agItem(150, 1<<20))))
	v.run(301, 301, steady(agSample(0)))
	if m := v.metrics(); !slices.Equal(m, []string{agKey("sessionCpu") + "=warn", agKey("sessionCpu") + "=ok"}) {
		t.Fatalf("keys = %v", m)
	}
	v.st.mu.Lock()
	defer v.st.mu.Unlock()
	if v.st.events[0].AlertID != v.st.events[1].AlertID {
		t.Error("the recovery has another alert id")
	}
}

func TestAgentExitTolerance(t *testing.T) {
	v := newAgEnv(t)
	hot, low := agSample(0, agItem(450, 1<<20)), agSample(0, agItem(1, 1<<20))
	v.run(0, 120, steady(hot))
	// 20 low seconds of a 120 s window is 83 % high: the alert stays.
	v.run(121, 140, steady(low))
	if m := v.metrics(); len(m) != 1 {
		t.Fatalf("after 20 s low: %v", m)
	}
	v.run(141, 160, steady(low))
	if m := v.metrics(); len(m) != 2 || m[1] != agKey("sessionHost")+"=ok" {
		t.Fatalf("after 40 s low: %v", m)
	}
}

func TestAgentIdleRowKeepsWindow(t *testing.T) {
	v := newAgEnv(t)
	v.run(0, 120, steady(agSample(0, agItem(450, 1<<20))))
	idle := agSample(0)
	idle.Agents.Idle.Items = []wire.AgentIdleItem{{PID: 812, StartTS: lpStarted.Format(time.RFC3339), Kind: "claude", CPUPct: 1}}
	v.run(121, 130, steady(idle))
	if m := v.metrics(); len(m) != 1 {
		t.Fatalf("an idle row closed the alert: %v", m)
	}
}

func TestAgentRuleOffAndMuted(t *testing.T) {
	hot := steady(agSample(800, agItem(450, agMem/2)))
	v := newAgEnv(t)
	cfg := instantSettings()
	cfg.Agents.Enabled = false
	v.cfg.def = cfg
	v.run(0, 400, hot)
	if got := v.sink.snapshot(); len(got) != 0 {
		t.Fatalf("rule off: %+v", got)
	}

	v = newAgEnv(t)
	cfg = instantSettings()
	cfg.Muted = store.MutedSignals{store.MetricAgents}
	v.cfg.def = cfg
	v.run(0, 400, hot)
	if got := v.sink.snapshot(); len(got) != 0 {
		t.Fatalf("muted: %+v", got)
	}

	// A mute closes the open alerts, with no notification.
	v = newAgEnv(t)
	v.run(0, 400, hot)
	open := len(v.sink.snapshot())
	if open == 0 {
		t.Fatal("no alert opened")
	}
	cfg = instantSettings()
	cfg.Muted = store.MutedSignals{store.MetricAgents}
	v.cfg.def = cfg
	v.e.InvalidateSettings(v.org)
	v.run(401, 401, hot)
	got := v.sink.snapshot()
	if len(got) != 2*open {
		t.Fatalf("want %d close events, got %d", open, len(got)-open)
	}
	for _, e := range got[open:] {
		if e.Tint != "ok" || e.Notify {
			t.Errorf("close event: %+v", e)
		}
	}
	if len(v.e.AgentOver(v.org, v.id)) != 0 {
		t.Error("open rows after the mute")
	}
}

type fakeDetail struct {
	mu    sync.Mutex
	calls []detailCall
}

type detailCall struct {
	pid   int32
	start time.Time
	alert uuid.UUID
}

func (f *fakeDetail) RequestForAlert(_ context.Context, _, _ uuid.UUID, pid int32, start time.Time, alert uuid.UUID) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, detailCall{pid, start, alert})
	return nil
}

func TestAgentAlertRequestsDetail(t *testing.T) {
	v := newAgEnv(t)
	d := &fakeDetail{}
	v.e.SetDetailRequester(d)
	hot := steady(agSample(0, agItem(150, 1<<20)))
	v.run(0, 300, hot)
	if len(d.calls) != 1 {
		t.Fatalf("calls = %+v", d.calls)
	}
	v.st.mu.Lock()
	id := v.st.events[0].AlertID
	v.st.mu.Unlock()
	if c := d.calls[0]; c.alert != id || c.pid != 812 || !c.start.Equal(lpStarted) {
		t.Fatalf("call = %+v, want alert %s", c, id)
	}

	// A new level of the same alert asks again for nothing.
	cfg := instantSettings()
	cfg.Agents.SessionCPU.Level = wire.TintCritical
	v.cfg.def = cfg
	v.e.InvalidateSettings(v.org)
	v.run(301, 302, hot)
	if m := v.metrics(); !slices.Equal(m, []string{agKey("sessionCpu") + "=warn", agKey("sessionCpu") + "=critical"}) {
		t.Fatalf("keys = %v", m)
	}
	if len(d.calls) != 1 {
		t.Fatalf("a level change asked again: %+v", d.calls)
	}
	// The total limit has no session to trace.
	v2 := newAgEnv(t)
	d2 := &fakeDetail{}
	v2.e.SetDetailRequester(d2)
	v2.run(0, 300, steady(agSample(680, agItem(40, 1<<20))))
	if len(d2.calls) != 0 {
		t.Fatalf("total alert asked for a trace: %+v", d2.calls)
	}
}

func TestAgentTwoLimitsAskOnce(t *testing.T) {
	v := newAgEnv(t)
	d := &fakeDetail{}
	v.e.SetDetailRequester(d)
	cfg := instantSettings()
	cfg.Agents.SessionCPU.SustainSeconds = 120
	v.cfg.def = cfg
	v.run(0, 120, steady(agSample(0, agItem(450, 1<<20))))
	if len(v.metrics()) != 2 || len(d.calls) != 1 {
		t.Fatalf("keys %v, calls %d", v.metrics(), len(d.calls))
	}
}

func TestAgentPayloadFields(t *testing.T) {
	it := agItem(150, 2<<20)
	c := agentChange{
		key: agKey("sessionCpu"), item: &it, limit: limitSessionCPU, from: TintOK, to: TintWarn,
		value: 150, limitValue: 100, since: lpT0, at: lpT0.Add(5 * time.Minute),
	}
	p := c.payload()
	want := []string{
		"cpu_pct", "cwd", "high_since", "kind", "limit", "limit_value", "model", "pid", "primary", "procs",
		"repo", "rss", "session_id", "start_ts", "title", "top",
	}
	var got []string
	for k := range p {
		got = append(got, k)
	}
	slices.Sort(got)
	if !slices.Equal(got, want) {
		t.Fatalf("keys = %v, want %v", got, want)
	}
	if p["title"] != "Fix login" || p["model"] != "opus" {
		t.Errorf("session keys: %v %v", p["title"], p["model"])
	}
	pd, _ := p["primary"].(map[string]any)
	ctx, _ := pd["ctx"].(map[string]string)
	if pd["kind"] != "cursor" || ctx["workspace"] != "app" || len(pd) != 2 {
		t.Errorf("primary = %v", p["primary"])
	}
	want = []string{"cpu_pct", "high_since", "limit", "limit_value", "pid", "procs", "rss"}
	tc := agentChange{key: "agent_total", item: &wire.AgentItem{CPUPct: 680}, limit: limitTotalCPU, to: TintWarn}
	got = nil
	for k := range tc.payload() {
		got = append(got, k)
	}
	slices.Sort(got)
	if !slices.Equal(got, want) {
		t.Errorf("total keys = %v, want %v", got, want)
	}
	if got := c.detail(); got != `AI session "Fix login" (claude, pid 812, via cursor) uses 150% CPU for 5m. Top process: node (pid 900) at 75% CPU.` {
		t.Errorf("detail = %q", got)
	}
}

func TestAgentEventPayloadStored(t *testing.T) {
	v := newAgEnv(t)
	v.run(0, 300, steady(agSample(0, agItem(150, 1<<20))))
	v.st.mu.Lock()
	defer v.st.mu.Unlock()
	body := v.st.events[0].Payload
	for _, k := range []string{`"title":"Fix login"`, `"model":"opus"`, `"primary":{"ctx":{"workspace":"app"},"kind":"cursor"}`, `"limit":"sessionCpu"`, `"metric":"agent_session"`} {
		if !strings.Contains(body, k) {
			t.Errorf("payload %s has no %s", body, k)
		}
	}
}

func TestAgentOverRows(t *testing.T) {
	v := newAgEnv(t)
	hot := agSample(0, agItem(450, 1<<20))
	v.run(0, 120, steady(hot))
	rows := v.e.AgentOver(v.org, v.id)
	if len(rows) != 1 {
		t.Fatalf("rows = %+v", rows)
	}
	r := rows[0]
	if r.PID != 812 || r.Limit != "sessionHost" || r.Level != wire.TintCritical || r.StartTS != lpStarted.Format(time.RFC3339) ||
		r.Since != v.t0.Add(120*time.Second).UTC().Format(time.RFC3339) {
		t.Fatalf("row = %+v", r)
	}
	if other := v.e.AgentOver(v.org, uuid.New()); len(other) != 0 {
		t.Fatalf("other node: %+v", other)
	}
	v.run(121, 121, steady(agSample(0)))
	if rows := v.e.AgentOver(v.org, v.id); len(rows) != 0 {
		t.Fatalf("after the recovery: %+v", rows)
	}
}

func TestAgentOverTotalHasPIDZero(t *testing.T) {
	v := newAgEnv(t)
	v.run(0, 300, steady(agSample(680, agItem(40, 1<<20))))
	rows := v.e.AgentOver(v.org, v.id)
	if len(rows) != 1 || rows[0].PID != 0 || rows[0].Limit != "totalCpu" || rows[0].Level != wire.TintWarn {
		t.Fatalf("rows = %+v", rows)
	}
}

func TestAgentNotifyLevel(t *testing.T) {
	v := newAgEnv(t)
	cfg := instantSettings()
	cfg.Agents.Notify = store.NotifyCritical
	v.cfg.def = cfg
	v.run(0, 300, steady(agSample(0, agItem(150, 1<<20))))
	got := v.sink.snapshot()
	if len(got) != 1 || got[0].Notify {
		t.Fatalf("warn with notify critical: %+v", got)
	}
}

func TestAgentHostRuleReplacesOrgRule(t *testing.T) {
	v := newAgEnv(t)
	host := store.DefaultAgentRule()
	host.SessionCPU = store.AgentLimit{Value: 100, SustainSeconds: 10, Level: wire.TintCritical}
	v.node.CustomAgents = &host
	v.run(0, 10, steady(agSample(0, agItem(150, 1<<20))))
	got := v.sink.snapshot()
	if len(got) != 1 || got[0].Tint != "critical" {
		t.Fatalf("events = %+v", got)
	}
}

func TestAgentTotalRestoredCloses(t *testing.T) {
	clock := newClock()
	org, id := uuid.New(), uuid.New()
	st := restoredStore{rows: []clickhouse.TintRow{
		{OrgID: org, NodeID: id, Metric: "agent_total", Tint: "warn", TS: clock.Now().Add(-time.Hour), AlertID: uuid.New()},
	}}
	sink := &capturingSink{}
	e := New(nil, clock, sink, st, newFakeConfig(instantSettings()))
	if err := e.Load(context.Background()); err != nil {
		t.Fatal(err)
	}
	if rows := e.AgentOver(org, id); len(rows) != 1 || rows[0].Limit != "totalCpu" {
		t.Fatalf("restored rows = %+v", rows)
	}
	node := notifyNode(id)
	// The total is still high: the alert stays open.
	e.EvaluateAgents(context.Background(), org, id, &node, agSample(680, agItem(40, 1<<20)), clock.Now())
	if got := sink.snapshot(); len(got) != 0 {
		t.Fatalf("high total closed the alert: %+v", got)
	}
	e.EvaluateAgents(context.Background(), org, id, &node, agSample(10, agItem(1, 1<<20)), clock.Now().Add(time.Second))
	for i := 2; i < 400; i++ {
		e.EvaluateAgents(context.Background(), org, id, &node, agSample(10, agItem(1, 1<<20)), clock.Now().Add(time.Duration(i)*time.Second))
	}
	got := sink.snapshot()
	if len(got) != 1 || got[0].Metric != "agent_total" || got[0].Tint != "ok" {
		t.Fatalf("events = %+v", got)
	}
}
