package query

import (
	"context"
	"errors"
	"strconv"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

func TestAgentsLinksOpenAlert(t *testing.T) {
	node, warn, crit := uuid.New(), uuid.New(), uuid.New()
	start := now.Add(-3 * time.Hour).Truncate(time.Second)
	other := start.Add(time.Minute)
	row := func(id uuid.UUID, tint string, pid int32, st time.Time) clickhouse.AlertRow {
		return clickhouse.AlertRow{
			EventID: id, AlertID: id, NodeID: node, Kind: "agent_session", Metric: "agent_session/x", Tint: tint, TS: now,
			Payload: `{"pid":` + strconv.Itoa(int(pid)) + `,"start_ts":"` + st.Format(time.RFC3339) + `","limit":"sessionCpu"}`,
		}
	}
	r := &fakeReader{
		open: []clickhouse.AlertRow{row(warn, "warn", 10, start), row(crit, "critical", 10, start), row(uuid.New(), "warn", 30, start), row(uuid.New(), "warn", 0, start)},
		sessions: []clickhouse.AgentSessionStat{
			{
				NodeID: node, PID: 10, StartTS: start, Kind: "claude", ParentPID: 4, FirstSeen: start, LastSeen: now,
				CPUAvg: 120, CPUMax: 300, RSSMax: 1 << 30, ProcsMax: 7, TopName: "go",
				Ctx: clickhouse.AgentCtxRow{
					SessionID: "s1", Title: "Fix tests", Model: "opus", Cwd: "/src", Repo: "app",
					Drivers: `[{"kind":"tmux","pid":9,"primary":true}]`,
				},
				Series: []clickhouse.AgentPoint{{TS: start, CPUPct: 100, RSS: 5}},
			},
			{NodeID: node, PID: 20, StartTS: other, Kind: "codex"},
			{NodeID: node, PID: 30, StartTS: other, Kind: "codex"},
		},
	}
	s := newService(r, nil, 0)
	got, err := s.Agents(context.Background(), AgentsRequest{OrgID: uuid.New(), NodeID: node, By: "mem", Series: 500})
	if err != nil {
		t.Fatal(err)
	}
	q := r.gotAgents
	if q.By != clickhouse.ProcByMem || q.Limit != defaultAgents || q.Series != MaxAgentSeries || q.NodeID != node ||
		!q.To.Equal(now) || !q.From.Equal(now.Add(-time.Hour)) {
		t.Errorf("query = %+v", q)
	}
	if len(got.Sessions) != 3 || got.Clamped {
		t.Fatalf("sessions = %+v", got)
	}
	a := got.Sessions[0]
	if a.AlertID == nil || *a.AlertID != crit {
		t.Errorf("alert = %v, want the critical one %v", a.AlertID, crit)
	}
	if a.StartTS != start.Format(time.RFC3339) || a.Session == nil || a.Session.Title != "Fix tests" || len(a.Drivers) != 1 ||
		a.RSSMax != 1<<30 || a.ProcsMax != 7 || a.TopName != "go" || len(a.Series) != 1 || a.Cwd != "/src" {
		t.Errorf("session = %+v", a)
	}
	if b := got.Sessions[1]; b.AlertID != nil || b.Session != nil || b.Drivers != nil {
		t.Errorf("session with no alert and no context = %+v", b)
	}
	// The same pid with another start time is another session.
	if c := got.Sessions[2]; c.AlertID != nil {
		t.Errorf("alert of another start = %v", c.AlertID)
	}
}

func TestAgentsRange(t *testing.T) {
	r := &fakeReader{}
	s := newService(r, nil, 1)
	ctx := context.Background()
	got, err := s.Agents(ctx, AgentsRequest{From: now.Add(-72 * time.Hour), To: now, Limit: 999})
	if err != nil || !got.Clamped || !got.From.Equal(now.Add(-24*time.Hour)) || got.Sessions == nil {
		t.Fatalf("clamped = %+v, %v", got, err)
	}
	if r.gotAgents.Limit != MaxAgents {
		t.Errorf("limit = %d, want %d", r.gotAgents.Limit, MaxAgents)
	}
	if _, err := s.Agents(ctx, AgentsRequest{By: "io"}); !errors.Is(err, ErrBadAgentOrder) {
		t.Errorf("by io: %v", err)
	}
	if _, err := NewService(nil, fakeNodes(nil), nil, nil).Agents(ctx, AgentsRequest{}); !errors.Is(err, ErrNoHistory) {
		t.Errorf("no ClickHouse: %v", err)
	}
}

func TestAgentsKeepsAlertOfAllSessionsOut(t *testing.T) {
	links := agentAlerts([]wire.Alert{{ID: uuid.New(), Agent: &wire.AlertAgent{PID: 0, StartTS: "bad"}}})
	if len(links) != 0 {
		t.Errorf("links = %v", links)
	}
}

func TestFleetAgents(t *testing.T) {
	a, b := uuid.New(), uuid.New()
	start := now.Add(-time.Hour).Truncate(time.Second)
	alert := uuid.New()
	r := &fakeReader{
		open: []clickhouse.AlertRow{{
			EventID: alert, AlertID: alert, NodeID: b, Kind: "agent_session", Metric: "agent_session/x", Tint: "warn", TS: now,
			Payload: `{"pid":10,"start_ts":"` + start.Format(time.RFC3339) + `","limit":"sessionCpu"}`,
		}},
		sessions: []clickhouse.AgentSessionStat{
			{NodeID: a, PID: 10, StartTS: start, Kind: "claude"},
			{NodeID: b, PID: 10, StartTS: start, Kind: "codex"},
		},
	}
	s := newService(r, []store.Node{{ID: a, DisplayName: "web-1"}, {ID: b, DisplayName: "web-2"}}, 0)
	got, err := s.FleetAgents(context.Background(), FleetAgentsRequest{OrgID: uuid.New(), By: "mem"})
	if err != nil {
		t.Fatal(err)
	}
	if r.gotAgents.NodeID != uuid.Nil || r.gotAgents.By != clickhouse.ProcByMem || r.gotAgents.Series != 0 {
		t.Errorf("query = %+v", r.gotAgents)
	}
	if len(got.Sessions) != 2 || got.Sessions[0].Host != "web-1" || got.Sessions[1].Host != "web-2" {
		t.Fatalf("sessions = %+v", got.Sessions)
	}
	// The same pid and start on two hosts: only the host of the alert links.
	if got.Sessions[0].AlertID != nil || got.Sessions[1].AlertID == nil || *got.Sessions[1].AlertID != alert {
		t.Errorf("alert links = %v, %v", got.Sessions[0].AlertID, got.Sessions[1].AlertID)
	}
	if _, err := s.FleetAgents(context.Background(), FleetAgentsRequest{By: "io"}); !errors.Is(err, ErrBadAgentOrder) {
		t.Errorf("by io: %v", err)
	}
}
