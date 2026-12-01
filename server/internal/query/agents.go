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
	var by clickhouse.ProcOrder
	switch r.By {
	case "", "cpu":
		by = clickhouse.ProcByCPU
	case "mem":
		by = clickhouse.ProcByMem
	default:
		return wire.NodeAgents{}, ErrBadAgentOrder
	}
	if s.ch == nil {
		return wire.NodeAgents{}, ErrNoHistory
	}
	now := s.now().UTC()
	to := r.To
	if to.IsZero() {
		to = now
	}
	from := r.From
	if from.IsZero() {
		from = to.Add(-time.Hour)
	}
	from, clamped := s.Clamp(ctx, r.OrgID, from, now)
	if to.Before(from) {
		to = from
	}
	out := wire.NodeAgents{From: from, To: to, Clamped: clamped, Sessions: []wire.AgentSessionStat{}}
	if !from.Before(to) {
		return out, nil
	}
	limit := r.Limit
	if limit <= 0 {
		limit = defaultAgents
	}
	rows, err := s.ch.AgentSessions(ctx, clickhouse.AgentSessionQuery{
		RangeQuery: clickhouse.RangeQuery{OrgID: r.OrgID, NodeID: r.NodeID, From: from, To: to},
		Limit:      min(limit, MaxAgents), By: by, Series: min(max(r.Series, 0), MaxAgentSeries),
	})
	if err != nil || len(rows) == 0 {
		return out, err
	}
	open, err := s.Alerts(ctx, AlertsRequest{OrgID: r.OrgID, NodeID: r.NodeID, Open: true})
	if err != nil {
		return wire.NodeAgents{}, err
	}
	links := agentAlerts(open.Alerts)
	for _, row := range rows {
		st := agentStat(row)
		if id, ok := links[agentKey{st.PID, row.StartTS.Unix()}]; ok {
			st.AlertID = &id
		}
		out.Sessions = append(out.Sessions, st)
	}
	return out, nil
}

type agentKey struct {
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
		k := agentKey{a.Agent.PID, start.Unix()}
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
