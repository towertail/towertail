package mcp

import (
	"context"
	"sort"
	"strings"

	"github.com/google/uuid"
	sdk "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/wire"
)

const aiSessionsDescription = "List the AI agent sessions (for example Claude Code and Codex) on one host or on the whole fleet. " +
	"A session is one top-level agent with its sub-agents. Each row has the title, model, driver (the app that runs the agent), working directory, repo, CPU (percent of one core, 100 is one core), peak memory (bytes), process count, the process with the most CPU, and the open alert. " +
	"Use host and range for history, ordered by CPU or memory. Use host with at=now for the live list, which also counts the idle sessions. " +
	"Use top_processes with at and the agent_pid of a process to find the session that owns it."

const maxAISessions = 50

// AISessionsIn is the input of ai_sessions.
type AISessionsIn struct {
	Host  string `json:"host,omitempty" jsonschema:"host ID or name. Empty means the whole fleet."`
	Range string `json:"range,omitempty" jsonschema:"span up to now, 15m to 365d, for example 1h, 24h or 7d. Default 1h. Do not use with from or at."`
	From  string `json:"from,omitempty" jsonschema:"start of the range in RFC 3339. Use it with to, instead of range."`
	To    string `json:"to,omitempty" jsonschema:"end of the range in RFC 3339. Default now."`
	At    string `json:"at,omitempty" jsonschema:"only now: the live list of one host, with the idle sessions. Needs host. Do not use with range or from."`
	By    string `json:"by,omitempty" jsonschema:"order: cpu (average CPU) or mem (peak memory). Default cpu."`
	Limit int    `json:"limit,omitempty" jsonschema:"most sessions to return, 1 to 50. Default 20."`
}

// AISessionOut is one AI session. CPU is in percent of one core. Sub is
// true for a sub-agent of another session in the answer. Driver is the
// kind of the primary driver, with its context in DriverCtx.
type AISessionOut struct {
	Host      string            `json:"host"`
	PID       int32             `json:"pid"`
	StartedAt string            `json:"started_at"`
	Kind      string            `json:"kind"`
	Title     string            `json:"title,omitempty"`
	SessionID string            `json:"session_id,omitempty"`
	Model     string            `json:"model,omitempty"`
	Driver    string            `json:"driver,omitempty"`
	DriverCtx map[string]string `json:"driver_ctx,omitempty"`
	Cwd       string            `json:"cwd,omitempty"`
	Repo      string            `json:"repo,omitempty"`
	CPUAvg    float64           `json:"cpu_avg"`
	CPUMax    float64           `json:"cpu_max"`
	MemMax    int64             `json:"mem_max_bytes"`
	Procs     int               `json:"procs"`
	Top       string            `json:"top,omitempty"`
	AlertID   string            `json:"alert_id,omitempty"`
	Sub       bool              `json:"sub,omitempty"`
}

// RangeOut is the range of an answer.
type RangeOut struct {
	From string `json:"from"`
	To   string `json:"to"`
}

// IdleOut sums the live sessions that are below the item limits.
type IdleOut struct {
	Count    int            `json:"count"`
	CPUPct   float64        `json:"cpu_pct"`
	MemBytes int64          `json:"mem_bytes"`
	Sessions []AISessionOut `json:"sessions,omitempty"`
}

// AISessionsOut is the output of ai_sessions. A call with at gives At and
// the idle sessions, and no Range. Sessions come in the order of by.
type AISessionsOut struct {
	Range    *RangeOut      `json:"range,omitempty"`
	At       string         `json:"at,omitempty"`
	Clamped  bool           `json:"clamped,omitempty"`
	Sessions []AISessionOut `json:"sessions"`
	Idle     *IdleOut       `json:"idle,omitempty"`
}

func (s *Server) aiSessions(ctx context.Context, _ *sdk.CallToolRequest, in AISessionsIn) (*sdk.CallToolResult, AISessionsOut, error) {
	c, err := callerOf(ctx)
	if err != nil {
		return nil, AISessionsOut{}, err
	}
	orgID := c.Token.OrgID
	by := strings.TrimSpace(in.By)
	if by != "" && by != "cpu" && by != "mem" {
		return nil, AISessionsOut{}, badf("by must be cpu or mem")
	}
	if in.Limit < 0 || in.Limit > maxAISessions {
		return nil, AISessionsOut{}, badf("limit must be 1 to %d", maxAISessions)
	}
	limit := in.Limit
	if limit == 0 {
		limit = 20
	}
	host := strings.TrimSpace(in.Host)
	now := s.now().UTC()

	if strings.TrimSpace(in.At) != "" {
		if in.Range != "" || in.From != "" || in.To != "" {
			return nil, AISessionsOut{}, badf("use at, or range, or from and to, but not together")
		}
		if strings.TrimSpace(in.At) != "now" {
			return nil, AISessionsOut{}, badf("at must be now")
		}
		if host == "" {
			return nil, AISessionsOut{}, badf("at needs host")
		}
		node, err := s.q.ResolveHost(ctx, orgID, host)
		if err != nil {
			return nil, AISessionsOut{}, s.toolError("ai_sessions", err)
		}
		out, err := s.liveSessions(node.DisplayName, node.ID, by, limit, ts(now))
		return nil, out, err
	}

	from, to, err := parseRange(in.Range, in.From, in.To, now)
	if err != nil {
		return nil, AISessionsOut{}, err
	}
	var out AISessionsOut
	if host == "" {
		res, err := s.q.FleetAgents(ctx, query.FleetAgentsRequest{OrgID: orgID, From: from, To: to, Limit: limit, By: by})
		if err != nil {
			return nil, AISessionsOut{}, s.toolError("ai_sessions", err)
		}
		out.Range, out.Clamped = &RangeOut{From: ts(res.From), To: ts(res.To)}, res.Clamped
		pids := map[sessionRef]bool{}
		for _, r := range res.Sessions {
			pids[sessionRef{r.NodeID, r.PID}] = true
		}
		for _, r := range res.Sessions {
			row := historySession(r.Host, r.AgentSessionStat)
			row.Sub = r.ParentPID != 0 && pids[sessionRef{r.NodeID, r.ParentPID}]
			out.Sessions = append(out.Sessions, row)
		}
	} else {
		node, err := s.q.ResolveHost(ctx, orgID, host)
		if err != nil {
			return nil, AISessionsOut{}, s.toolError("ai_sessions", err)
		}
		res, err := s.q.Agents(ctx, query.AgentsRequest{OrgID: orgID, NodeID: node.ID, From: from, To: to, Limit: limit, By: by})
		if err != nil {
			return nil, AISessionsOut{}, s.toolError("ai_sessions", err)
		}
		out.Range, out.Clamped = &RangeOut{From: ts(res.From), To: ts(res.To)}, res.Clamped
		pids := map[sessionRef]bool{}
		for _, r := range res.Sessions {
			pids[sessionRef{node.ID, r.PID}] = true
		}
		for _, r := range res.Sessions {
			row := historySession(node.DisplayName, r)
			row.Sub = r.ParentPID != 0 && pids[sessionRef{node.ID, r.ParentPID}]
			out.Sessions = append(out.Sessions, row)
		}
	}
	if out.Sessions == nil {
		out.Sessions = []AISessionOut{}
	}
	return nil, out, nil
}

type sessionRef struct {
	node uuid.UUID
	pid  int32
}

func historySession(host string, r wire.AgentSessionStat) AISessionOut {
	o := AISessionOut{
		Host: host, PID: r.PID, StartedAt: r.StartTS, Kind: r.Kind, Cwd: r.Cwd, Repo: r.Repo,
		CPUAvg: r.CPUAvg, CPUMax: r.CPUMax, MemMax: r.RSSMax, Procs: r.ProcsMax, Top: r.TopName,
	}
	o.setSession(r.Session, r.Drivers)
	if r.AlertID != nil {
		o.AlertID = r.AlertID.String()
	}
	return o
}

func (o *AISessionOut) setSession(s *wire.AgentSession, drivers []wire.AgentDriver) {
	if s != nil {
		o.Title, o.SessionID, o.Model = s.Title, s.ID, s.Model
	}
	for i, d := range drivers {
		if d.Primary || i == 0 {
			o.Driver, o.DriverCtx = d.Kind, d.Ctx
		}
		if d.Primary {
			break
		}
	}
}

// liveSessions answers from the last list of the host. The list has the
// sessions above the item limits and the idle sum.
func (s *Server) liveSessions(host string, node uuid.UUID, by string, limit int, at string) (AISessionsOut, error) {
	var list *wire.AgentList
	if s.live != nil {
		list = s.live.Latest(node)
	}
	if list == nil {
		return AISessionsOut{}, badf("the host has no live AI session data")
	}
	pids := map[int32]bool{}
	for _, it := range list.Items {
		pids[it.PID] = true
	}
	rows := make([]AISessionOut, 0, len(list.Items))
	for _, it := range list.Items {
		o := AISessionOut{
			Host: host, PID: it.PID, StartedAt: it.StartTS, Kind: it.Kind, Cwd: it.Cwd, Repo: it.Repo,
			CPUAvg: it.CPUPct, CPUMax: it.CPUPct, MemMax: it.RSS, Procs: it.Procs,
			Sub: it.ParentPID != 0 && pids[it.ParentPID],
		}
		o.setSession(it.Session, it.Drivers)
		if it.Top != nil {
			o.Top = it.Top.Name
		}
		rows = append(rows, o)
	}
	sort.SliceStable(rows, func(i, j int) bool {
		if by == "mem" {
			return rows[i].MemMax > rows[j].MemMax
		}
		return rows[i].CPUAvg > rows[j].CPUAvg
	})
	if len(rows) > limit {
		rows = rows[:limit]
	}
	idle := &IdleOut{Count: list.Idle.Count, CPUPct: list.Idle.CPUPct, MemBytes: list.Idle.RSS}
	for _, it := range list.Idle.Items {
		o := AISessionOut{
			Host: host, PID: it.PID, StartedAt: it.StartTS, Kind: it.Kind, Driver: it.Driver,
			CPUAvg: it.CPUPct, CPUMax: it.CPUPct, MemMax: it.RSS,
			Sub: it.ParentPID != 0 && pids[it.ParentPID],
		}
		o.setSession(it.Session, nil)
		idle.Sessions = append(idle.Sessions, o)
	}
	return AISessionsOut{At: at, Sessions: rows, Idle: idle}, nil
}
