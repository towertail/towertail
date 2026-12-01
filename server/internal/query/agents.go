package query

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/wire"
)

// ErrBadAgentOrder is returned for an unknown order of the AI sessions.
var ErrBadAgentOrder = errors.New("query: by must be cpu or mem")

const (
	defaultAgents = 50
	// MaxAgents is the most sessions of one answer.
	MaxAgents = 200
	// MaxAgentSeries is the most points of the series of one session.
	MaxAgentSeries = 120
)

// AgentsRequest asks for the AI sessions of a node over a range. A zero To
// means now and a zero From means 1 h before To. A Limit of 0 gives 50. By
// is cpu (default) or mem. Series is the most points of each session, or 0
// for no series.
type AgentsRequest struct {
	OrgID, NodeID uuid.UUID
	From, To      time.Time
	Limit         int
	By            string
	Series        int
}

// Agents gives the busiest AI sessions of a node over a range. The plan
// clamps From. Each session has its open alert, if any.
func (s *Service) Agents(ctx context.Context, r AgentsRequest) (wire.NodeAgents, error) {
	w, err := s.agentWindow(ctx, r.OrgID, r.NodeID, r.From, r.To, r.Limit, r.By, r.Series)
	if err != nil {
		return wire.NodeAgents{}, err
	}
	out := wire.NodeAgents{From: w.from, To: w.to, Clamped: w.clamped, Sessions: []wire.AgentSessionStat{}}
	for _, row := range w.rows {
		out.Sessions = append(out.Sessions, w.stat(row))
	}
	return out, nil
}

// FleetAgentsRequest asks for the AI sessions of all nodes of an org over a
// range. The fields work as the fields of AgentsRequest, with no series.
type FleetAgentsRequest struct {
	OrgID    uuid.UUID
	From, To time.Time
	Limit    int
	By       string
}

// FleetAgents gives the busiest AI sessions of all nodes of an org over a
// range, each with its host name and open alert.
func (s *Service) FleetAgents(ctx context.Context, r FleetAgentsRequest) (wire.FleetAgents, error) {
	w, err := s.agentWindow(ctx, r.OrgID, uuid.Nil, r.From, r.To, r.Limit, r.By, 0)
	if err != nil {
		return wire.FleetAgents{}, err
	}
	out := wire.FleetAgents{From: w.from, To: w.to, Clamped: w.clamped, Sessions: []wire.FleetAgentSession{}}
	if len(w.rows) == 0 {
		return out, nil
	}
	names, err := s.nodeNames(ctx, r.OrgID)
	if err != nil {
		return wire.FleetAgents{}, err
	}
	for _, row := range w.rows {
		out.Sessions = append(out.Sessions, wire.FleetAgentSession{AgentSessionStat: w.stat(row), NodeID: row.NodeID, Host: names[row.NodeID]})
	}
	return out, nil
}

// agentRows is the answer of one session query. rows is empty for an empty
// range.
type agentRows struct {
	from, to time.Time
	clamped  bool
	rows     []clickhouse.AgentSessionStat
	links    map[agentKey]uuid.UUID
}

func (w agentRows) stat(row clickhouse.AgentSessionStat) wire.AgentSessionStat {
	st := agentStat(row)
	if id, ok := w.links[agentKey{row.NodeID, st.PID, row.StartTS.Unix()}]; ok {
		st.AlertID = &id
	}
	return st
}

// agentWindow reads the sessions of one node, or of all nodes with a nil
// nodeID, and links the open alerts.
func (s *Service) agentWindow(ctx context.Context, orgID, nodeID uuid.UUID, from, to time.Time, limit int, order string, series int) (agentRows, error) {
	var by clickhouse.ProcOrder
	switch order {
	case "", "cpu":
		by = clickhouse.ProcByCPU
	case "mem":
		by = clickhouse.ProcByMem
	default:
		return agentRows{}, ErrBadAgentOrder
	}
	if s.ch == nil {
		return agentRows{}, ErrNoHistory
	}
	now := s.now().UTC()
	if to.IsZero() {
		to = now
	}
	if from.IsZero() {
		from = to.Add(-time.Hour)
	}
	from, clamped := s.Clamp(ctx, orgID, from, now)
	if to.Before(from) {
		to = from
	}
	out := agentRows{from: from, to: to, clamped: clamped}
	if !from.Before(to) {
		return out, nil
	}
	if limit <= 0 {
		limit = defaultAgents
	}
	rows, err := s.ch.AgentSessions(ctx, clickhouse.AgentSessionQuery{
		RangeQuery: clickhouse.RangeQuery{OrgID: orgID, NodeID: nodeID, From: from, To: to},
		Limit:      min(limit, MaxAgents), By: by, Series: min(max(series, 0), MaxAgentSeries),
	})
	if err != nil || len(rows) == 0 {
		return out, err
	}
	open, err := s.Alerts(ctx, AlertsRequest{OrgID: orgID, NodeID: nodeID, Open: true})
	if err != nil {
		return agentRows{}, err
	}
	out.rows, out.links = rows, agentAlerts(open.Alerts)
	return out, nil
}

type agentKey struct {
	node  uuid.UUID
	pid   int32
	start int64
}

// agentAlerts gives the id of the open alert of each session. A critical
// alert wins over a warn alert. An alert of all sessions has no pid.
func agentAlerts(alerts []wire.Alert) map[agentKey]uuid.UUID {
	out := map[agentKey]uuid.UUID{}
	tint := map[agentKey]wire.Tint{}
	for _, a := range alerts {
		if a.Agent == nil || a.Agent.PID <= 0 {
			continue
		}
		start, err := time.Parse(time.RFC3339, a.Agent.StartTS)
		if err != nil {
			continue
		}
		k := agentKey{a.NodeID, a.Agent.PID, start.Unix()}
		if _, ok := out[k]; ok && (tint[k] == wire.TintCritical || a.Tint != wire.TintCritical) {
			continue
		}
		out[k], tint[k] = a.ID, a.Tint
	}
	return out
}

func agentStat(r clickhouse.AgentSessionStat) wire.AgentSessionStat {
	c := r.Ctx
	st := wire.AgentSessionStat{
		PID: r.PID, StartTS: r.StartTS.UTC().Format(time.RFC3339), Kind: r.Kind, ParentPID: r.ParentPID,
		Cwd: c.Cwd, Repo: c.Repo, FirstSeen: r.FirstSeen, LastSeen: r.LastSeen,
		CPUAvg: r.CPUAvg, CPUMax: r.CPUMax, RSSMax: int64(r.RSSMax), ProcsMax: int(r.ProcsMax), TopName: r.TopName,
	}
	if sess := (wire.AgentSession{ID: c.SessionID, Title: c.Title, Status: c.Status, Version: c.Version, Model: c.Model}); sess != (wire.AgentSession{}) {
		st.Session = &sess
	}
	if c.Drivers != "" {
		_ = json.Unmarshal([]byte(c.Drivers), &st.Drivers)
	}
	for _, p := range r.Series {
		st.Series = append(st.Series, wire.SeriesPoint{TS: p.TS, CPUPct: p.CPUPct, RSS: int64(p.RSS)})
	}
	return st
}
