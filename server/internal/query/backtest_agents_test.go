package query

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/store"
)

// agentMinutes gives n rows, one each minute, from the start of the range.
func agentMinutes(node uuid.UUID, pid int32, start time.Time, first, n int, cpu float64, rss uint64) []clickhouse.AgentMinute {
	var out []clickhouse.AgentMinute
	for i := first; i < first+n; i++ {
		out = append(out, clickhouse.AgentMinute{
			NodeID: node, PID: pid, StartTS: start, TS: now.Add(time.Duration(i-120) * time.Minute), CPUPct: cpu, RSS: rss,
		})
	}
	return out
}

func agentRequest(node uuid.UUID, k store.AgentLimitKind) SuggestRequest {
	return SuggestRequest{NodeID: node, Agent: k, From: now.Add(-2 * time.Hour)}
}

func TestSuggestAgentsSessionCPU(t *testing.T) {
	start := now.Add(-3 * time.Hour)
	// Session 10 is at 150 % for 10 minutes. Session 11 is at 150 % for
	// 2 minutes, then it has a gap, then 150 % for 2 minutes: no alert.
	rows := agentMinutes(hostA, 10, start, 20, 10, 150, 1<<20)
	rows = append(rows, agentMinutes(hostA, 11, start, 20, 2, 150, 1<<20)...)
	rows = append(rows, agentMinutes(hostA, 11, start, 30, 2, 150, 1<<20)...)
	r := &fakeReader{minutes: rows}
	s := newService(r, []store.Node{{ID: hostA, DisplayName: "web-1"}}, 0)
	req := agentRequest(hostA, store.AgentSessionCPU)
	req.Candidates = []store.ThresholdPair{{Warn: 200, Critical: 300}}
	got, err := s.SuggestThresholds(context.Background(), req)
	if err != nil {
		t.Fatal(err)
	}
	if got.Agent != store.AgentSessionCPU || got.Hosts != 1 || !got.Approximate {
		t.Fatalf("suggestion = %+v", got)
	}
	cur := got.Candidates[0]
	if !cur.Current || cur.Pair != (store.ThresholdPair{Warn: 100, Critical: 100}) || cur.Count.Alerts != 1 || cur.HostsAlerting != 1 || cur.SustainSeconds != 300 {
		t.Fatalf("current = %+v", cur)
	}
	if cur.Count.Critical != 0 || cur.Count.Notifications != 1 {
		t.Errorf("a warn rule that notifies on all: %+v", cur.Count)
	}
	if high := got.Candidates[1]; high.Pair.Warn != 200 || high.Count.Alerts != 0 {
		t.Errorf("asked pair = %+v", high)
	}
	if got.Percentiles["max"] != 150 {
		t.Errorf("percentiles = %v, want percents of one core", got.Percentiles)
	}
}

func TestSuggestAgentsHostRatio(t *testing.T) {
	start := now.Add(-3 * time.Hour)
	// 300 % of 4 cores is 0.75. The default limit is 0.5 at critical.
	r := &fakeReader{minutes: agentMinutes(hostA, 10, start, 20, 10, 300, 1<<20), facts: &clickhouse.HostFacts{Cores: 4, MemTotal: 1 << 30}}
	s := newService(r, []store.Node{{ID: hostA}}, 0)
	got, err := s.SuggestThresholds(context.Background(), agentRequest(hostA, store.AgentSessionHostCPU))
	if err != nil {
		t.Fatal(err)
	}
	if cur := got.Candidates[0]; cur.Pair.Warn != 0.5 || cur.Count.Alerts != 1 || cur.Count.Critical != 1 {
		t.Fatalf("current = %+v", cur)
	}
	if got.Percentiles["max"] != 0.75 {
		t.Errorf("percentiles = %v", got.Percentiles)
	}
	// No host facts: the host size is unknown, so there are no values.
	r.facts = nil
	got, err = s.SuggestThresholds(context.Background(), agentRequest(hostA, store.AgentSessionMem))
	if err != nil || got.Percentiles != nil || got.Candidates[0].Count.Alerts != 0 {
		t.Errorf("no facts: %+v, %v", got, err)
	}
}

func TestSuggestAgentsTotal(t *testing.T) {
	r := &fakeReader{minute: map[uuid.UUID]map[string][]clickhouse.HistoryPoint{hostA: {"agent_cpu": minuteSeries(10, 90, 40, 60)}}}
	s := newService(r, []store.Node{{ID: hostA}}, 0)
	got, err := s.SuggestThresholds(context.Background(), agentRequest(hostA, store.AgentTotalCPU))
	if err != nil {
		t.Fatal(err)
	}
	if len(r.gotMinute) != 1 || r.gotMinute[0].Metrics[0] != "agent_cpu" {
		t.Fatalf("read = %+v", r.gotMinute)
	}
	if cur := got.Candidates[0]; cur.Pair.Warn != 0.8 || cur.Count.Alerts != 1 {
		t.Fatalf("current = %+v", cur)
	}
	if got.Percentiles["max"] != 0.9 {
		t.Errorf("percentiles = %v, want ratios", got.Percentiles)
	}
}

func TestSuggestAgentsOrgHosts(t *testing.T) {
	own := uuid.New()
	rule := store.DefaultAgentRule()
	off := uuid.New()
	nodes := []store.Node{
		{ID: hostA, DisplayName: "a"},
		{ID: own, DisplayName: "own", CustomAgents: &rule},
		{ID: off, DisplayName: "off", MutedSignals: store.MutedSignals{store.MetricAgents}},
	}
	r := &fakeReader{minute: map[uuid.UUID]map[string][]clickhouse.HistoryPoint{hostA: {"agent_cpu": minuteSeries(10, 90, 40, 60)}}}
	s := newService(r, nodes, 0)
	got, err := s.SuggestThresholds(context.Background(), agentRequest(uuid.Nil, store.AgentTotalCPU))
	if err != nil {
		t.Fatal(err)
	}
	if got.Hosts != 1 || len(r.gotMinute[0].NodeIDs) != 1 || r.gotMinute[0].NodeIDs[0] != hostA {
		t.Errorf("hosts = %d, read = %+v: want only the host on the org rule that is not muted", got.Hosts, r.gotMinute)
	}
	if _, err := s.SuggestThresholds(context.Background(), agentRequest(hostA, "nope")); err == nil {
		t.Error("unknown agent limit gives no error")
	}
}
