package clickhouse

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/wire"
)

// ErrNoAgentDetail is returned when the org has no trace for the alert.
var ErrNoAgentDetail = errors.New("clickhouse: agent detail not found")

const (
	// agentRawRetention is the TTL of agent_sessions (migration 00016).
	agentRawRetention = 7 * 24 * time.Hour
	agentRawBucket    = 10 * time.Second
)

// AgentSessionQuery selects the sessions of a range. A NodeID of uuid.Nil
// reads all nodes of the org. Limit is the most sessions. By is ProcByMem
// or, for any other value, ProcByCPU. Series is the most points of each
// session, or 0 for no series.
type AgentSessionQuery struct {
	RangeQuery
	Limit  int
	By     ProcOrder
	Series int
}

// AgentPoint is one bucket of a session series. TS is the start of the
// bucket.
type AgentPoint struct {
	TS     time.Time
	CPUPct float64
	RSS    uint64
}

// AgentSessionStat is one session over a range. A session is a pid and a
// start time. The CPU values count only the samples that list the session.
type AgentSessionStat struct {
	NodeID              uuid.UUID
	PID                 int32
	StartTS             time.Time
	Kind                string
	ParentPID           int32
	FirstSeen, LastSeen time.Time
	CPUAvg, CPUMax      float64
	RSSMax              uint64
	ProcsMax            uint32
	TopName             string
	// Ctx is the newest context. It is zero when the table has no row.
	Ctx    AgentCtxRow
	Series []AgentPoint
}

// agentSource is the table of a range and its aggregate expressions.
type agentSource struct {
	table, ts                  string
	bucket                     time.Duration
	kind, parent, avg, mx, rss string
	procs, top                 string
	seriesCPU, seriesRSS       string
}

// agentSourceFor chooses the table by the length of the range and the age
// of its start.
func agentSourceFor(span, age time.Duration) agentSource {
	if span <= time.Hour && age <= agentRawRetention {
		return agentSource{
			table: "agent_sessions", ts: "ts", bucket: agentRawBucket,
			kind: "argMax(kind, ts)", parent: "argMax(parent_pid, ts)",
			avg: "avg(cpu_pct)", mx: "max(cpu_pct)", rss: "max(rss)", procs: "max(procs)",
			top:       "argMax(top_name, top_cpu)",
			seriesCPU: "avg(cpu_pct)", seriesRSS: "max(rss)",
		}
	}
	return agentSource{
		table: "agent_sessions_1m", ts: "ts_minute", bucket: time.Minute,
		kind: "anyLast(kind)", parent: "anyLast(parent_pid)",
		avg: "avgMerge(avg_cpu)", mx: "max(max_cpu)", rss: "max(max_rss)", procs: "max(max_procs)",
		top:       "argMaxMerge(top)",
		seriesCPU: "avgMerge(avg_cpu)", seriesRSS: "max(max_rss)",
	}
}

// AgentSessions gives the busiest sessions in the range with their newest
// context. A range up to 1 h reads agent_sessions, a longer one reads the
// minute rollup.
func (c *Client) AgentSessions(ctx context.Context, q AgentSessionQuery) ([]AgentSessionStat, error) {
	src := agentSourceFor(q.To.Sub(q.From), time.Since(q.From))
	where, args := "org_id = ?", []any{q.OrgID}
	if q.NodeID != uuid.Nil {
		where += " AND node_id = ?"
		args = append(args, q.NodeID)
	}
	order := "s_avg DESC, s_rss DESC"
	if q.By == ProcByMem {
		order = "s_rss DESC, s_avg DESC"
	}
	stmt := fmt.Sprintf("SELECT node_id, pid, start_ts, %[1]s, %[2]s, min(%[3]s), max(%[3]s), toFloat64(%[4]s) AS s_avg, toFloat64(%[5]s), %[6]s AS s_rss, %[7]s, %[8]s "+
		"FROM %[9]s WHERE %[10]s AND %[3]s BETWEEN ? AND ? GROUP BY node_id, pid, start_ts ORDER BY %[11]s LIMIT ?",
		src.kind, src.parent, src.ts, src.avg, src.mx, src.rss, src.procs, src.top, c.table(src.table), where, order)
	args = append(args, q.From, q.To, max(q.Limit, 1))
	rows, err := c.conn.Query(ctx, stmt, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []AgentSessionStat
	for rows.Next() {
		var s AgentSessionStat
		if err := rows.Scan(&s.NodeID, &s.PID, &s.StartTS, &s.Kind, &s.ParentPID, &s.FirstSeen, &s.LastSeen,
			&s.CPUAvg, &s.CPUMax, &s.RSSMax, &s.ProcsMax, &s.TopName); err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	if err := rows.Err(); err != nil || len(out) == 0 {
		return out, err
	}
	if err := c.fillAgentCtx(ctx, q.OrgID, out); err != nil {
		return nil, err
	}
	if q.Series > 0 {
		if err := c.fillAgentSeries(ctx, src, q, out); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// AgentMinute is one minute of one session in the rollup. CPUPct is the
// average and RSS the maximum of the minute.
type AgentMinute struct {
	NodeID  uuid.UUID
	PID     int32
	StartTS time.Time
	TS      time.Time
	CPUPct  float64
	RSS     uint64
}

// AgentMinutes reads the minute rollup of all sessions of the nodes. Rows
// come by node, session and time, at most limit of them. The bool is true
// when the limit cut the rows.
func (c *Client) AgentMinutes(ctx context.Context, orgID uuid.UUID, nodes []uuid.UUID, from, to time.Time, limit int) ([]AgentMinute, bool, error) {
	if len(nodes) == 0 {
		return nil, false, nil
	}
	rows, err := c.conn.Query(ctx, "SELECT node_id, pid, start_ts, ts_minute, toFloat64(avgMerge(avg_cpu)), max(max_rss) FROM "+c.table("agent_sessions_1m")+
		" WHERE org_id = ? AND node_id IN ? AND ts_minute BETWEEN ? AND ? GROUP BY node_id, pid, start_ts, ts_minute"+
		" ORDER BY node_id, pid, start_ts, ts_minute LIMIT ?", orgID, nodes, from, to, limit+1)
	if err != nil {
		return nil, false, err
	}
	defer rows.Close()
	var out []AgentMinute
	for rows.Next() {
		var m AgentMinute
		if err := rows.Scan(&m.NodeID, &m.PID, &m.StartTS, &m.TS, &m.CPUPct, &m.RSS); err != nil {
			return nil, false, err
		}
		out = append(out, m)
	}
	if err := rows.Err(); err != nil {
		return nil, false, err
	}
	if len(out) > limit {
		return out[:limit], true, nil
	}
	return out, false, nil
}

// agentKeys gives the SQL tuple list of the sessions and its arguments.
func agentKeys(stats []AgentSessionStat) (string, []any) {
	marks := make([]string, len(stats))
	args := make([]any, 0, 3*len(stats))
	for i, s := range stats {
		marks[i] = "(?, ?, ?)"
		args = append(args, s.NodeID, s.PID, s.StartTS)
	}
	return strings.Join(marks, ", "), args
}

type agentKey struct {
	node  uuid.UUID
	pid   int32
	start int64
}

func (s AgentSessionStat) key() agentKey { return agentKey{s.NodeID, s.PID, s.StartTS.Unix()} }

func (c *Client) fillAgentCtx(ctx context.Context, org uuid.UUID, stats []AgentSessionStat) error {
	keys, keyArgs := agentKeys(stats)
	rows, err := c.conn.Query(ctx, "SELECT node_id, pid, start_ts, kind, headless, parent_pid, session_id, title, status, version, model, "+
		"drivers, primary_kind, cwd, repo, last_ts FROM "+c.table("agent_session_ctx")+" FINAL "+
		"WHERE org_id = ? AND (node_id, pid, start_ts) IN ("+keys+")", append([]any{org}, keyArgs...)...)
	if err != nil {
		return err
	}
	defer rows.Close()
	at := make(map[agentKey]AgentCtxRow, len(stats))
	for rows.Next() {
		x := AgentCtxRow{OrgID: org}
		var headless uint8
		if err := rows.Scan(&x.NodeID, &x.PID, &x.StartTS, &x.Kind, &headless, &x.ParentPID, &x.SessionID, &x.Title, &x.Status,
			&x.Version, &x.Model, &x.Drivers, &x.PrimaryKind, &x.Cwd, &x.Repo, &x.LastTS); err != nil {
			return err
		}
		x.Headless = headless != 0
		at[agentKey{x.NodeID, x.PID, x.StartTS.Unix()}] = x
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for i := range stats {
		stats[i].Ctx = at[stats[i].key()]
	}
	return nil
}

func (c *Client) fillAgentSeries(ctx context.Context, src agentSource, q AgentSessionQuery, stats []AgentSessionStat) error {
	span := q.To.Sub(q.From)
	step := max(src.bucket, (span/time.Duration(q.Series)+src.bucket-1)/src.bucket*src.bucket)
	secs := int64(step / time.Second)
	keys, keyArgs := agentKeys(stats)
	stmt := fmt.Sprintf("SELECT node_id, pid, start_ts, toInt64(intDiv(toUnixTimestamp(%[1]s), %[2]d) * %[2]d) AS b, toFloat64(%[3]s), %[4]s "+
		"FROM %[5]s WHERE org_id = ? AND %[1]s BETWEEN ? AND ? AND (node_id, pid, start_ts) IN (%[6]s) GROUP BY node_id, pid, start_ts, b ORDER BY b",
		src.ts, secs, src.seriesCPU, src.seriesRSS, c.table(src.table), keys)
	rows, err := c.conn.Query(ctx, stmt, append([]any{q.OrgID, q.From, q.To}, keyArgs...)...)
	if err != nil {
		return err
	}
	defer rows.Close()
	at := make(map[agentKey][]AgentPoint, len(stats))
	for rows.Next() {
		var (
			s AgentSessionStat
			b int64
			p AgentPoint
		)
		if err := rows.Scan(&s.NodeID, &s.PID, &s.StartTS, &b, &p.CPUPct, &p.RSS); err != nil {
			return err
		}
		p.TS = time.Unix(b, 0).UTC()
		at[s.key()] = append(at[s.key()], p)
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for i := range stats {
		stats[i].Series = at[stats[i].key()]
	}
	return nil
}

// AgentDetailOf gives the trace of an alert and the time that it was
// written. It gives ErrNoAgentDetail when the org has none.
func (c *Client) AgentDetailOf(ctx context.Context, orgID, alertID uuid.UUID) (wire.AgentDetail, time.Time, error) {
	var (
		body string
		at   time.Time
	)
	err := c.conn.QueryRow(ctx, "SELECT body, ts FROM "+c.table("agent_details")+
		" WHERE org_id = ? AND alert_id = ? ORDER BY ts DESC LIMIT 1", orgID, alertID).Scan(&body, &at)
	if errors.Is(err, sql.ErrNoRows) {
		return wire.AgentDetail{}, time.Time{}, ErrNoAgentDetail
	}
	if err != nil {
		return wire.AgentDetail{}, time.Time{}, err
	}
	var d wire.AgentDetail
	if err := json.Unmarshal([]byte(body), &d); err != nil {
		return wire.AgentDetail{}, time.Time{}, fmt.Errorf("agent detail: %w", err)
	}
	return d, at, nil
}

// WriteAgentDetail saves the trace of an alert.
func (c *Client) WriteAgentDetail(ctx context.Context, orgID, nodeID, alertID uuid.UUID, d wire.AgentDetail, at time.Time) error {
	body, err := json.Marshal(d)
	if err != nil {
		return err
	}
	start := time.Unix(0, 0).UTC()
	if t, err := time.Parse(time.RFC3339, d.StartTS); err == nil {
		start = t.UTC()
	}
	batch, err := c.conn.PrepareBatch(ctx, "INSERT INTO "+c.table("agent_details"))
	if err != nil {
		return err
	}
	if err := batch.Append(orgID, nodeID, alertID, d.PID, start, at, string(body)); err != nil {
		return err
	}
	return batch.Send()
}
