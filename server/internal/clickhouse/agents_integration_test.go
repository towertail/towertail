//go:build integration

package clickhouse

import (
	"context"
	"errors"
	"io/fs"
	"strings"
	"testing"
	"time"

	ch "github.com/ClickHouse/clickhouse-go/v2"
	"github.com/google/uuid"
	"github.com/pressly/goose/v3"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/wire"
)

func tableExists(t *testing.T, c *Client, name string) bool {
	t.Helper()
	var n uint8
	if err := c.conn.QueryRow(context.Background(), "EXISTS TABLE "+c.table(name)).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n == 1
}

func columnExists(t *testing.T, c *Client, table, col string) bool {
	t.Helper()
	var n uint64
	if err := c.conn.QueryRow(context.Background(),
		"SELECT count() FROM system.columns WHERE database = ? AND table = ? AND name = ?", c.db, table, col).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n == 1
}

var agentTables = []string{"agents_1m", "agents_5m", "agents_1h", "agent_sessions", "agent_sessions_1m", "agent_session_ctx", "agent_details"}

func TestAgentTablesAndTTL(t *testing.T) {
	t.Parallel()
	client, cleanup := startClickHouse(t)
	defer cleanup()
	ctx := context.Background()
	for _, tbl := range agentTables {
		if !tableExists(t, client, tbl) {
			t.Errorf("table %s missing", tbl)
		}
	}
	for tbl, ttl := range map[string]string{
		"agent_sessions": "toIntervalDay(7)", "agent_sessions_1m": "toIntervalDay(30)", "agent_session_ctx": "toIntervalDay(90)",
		"agent_details": "toIntervalDay(90)", "agents_1m": "toIntervalDay(30)", "agents_5m": "toIntervalDay(90)", "agents_1h": "toIntervalDay(365)",
	} {
		var ddl string
		if err := client.conn.QueryRow(ctx, "SELECT create_table_query FROM system.tables WHERE database = ? AND name = ?", client.db, tbl).Scan(&ddl); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(ddl, ttl) {
			t.Errorf("%s: want TTL %s in %s", tbl, ttl, ddl)
		}
	}
	for tbl, cols := range map[string][]string{
		"samples_raw": {"agent_total", "agent_active", "agent_cpu_pct", "agent_rss", "agent_procs", "agent_idle_count"},
		"procs_topn":  {"agent_pid"},
	} {
		for _, col := range cols {
			if !columnExists(t, client, tbl, col) {
				t.Errorf("column %s.%s missing", tbl, col)
			}
		}
	}
}

func TestMigration00016UpDown(t *testing.T) {
	t.Parallel()
	client, cleanup := startClickHouse(t)
	defer cleanup()
	ctx := context.Background()
	db := ch.OpenDB(client.options())
	defer db.Close()
	core, err := fs.Sub(migrationsFS, "migrations")
	if err != nil {
		t.Fatal(err)
	}
	rendered, err := renderMigrations(core, client.db)
	if err != nil {
		t.Fatal(err)
	}
	p, err := goose.NewProvider(goose.DialectClickHouse, db, rendered,
		goose.WithTableName(client.table(coreVersionTable)), goose.WithDisableGlobalRegistry(true), goose.WithIsolateDDL(true))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := p.DownTo(ctx, 15); err != nil {
		t.Fatalf("down: %v", err)
	}
	for _, tbl := range agentTables {
		if tableExists(t, client, tbl) {
			t.Errorf("table %s still exists after down", tbl)
		}
	}
	if columnExists(t, client, "samples_raw", "agent_cpu_pct") || columnExists(t, client, "procs_topn", "agent_pid") {
		t.Error("agent columns still exist after down")
	}
	if _, err := p.Up(ctx); err != nil {
		t.Fatalf("up again: %v", err)
	}
	for _, tbl := range agentTables {
		if !tableExists(t, client, tbl) {
			t.Errorf("table %s missing after up", tbl)
		}
	}
}

func TestMigration00017UpDown(t *testing.T) {
	t.Parallel()
	client, cleanup := startClickHouse(t)
	defer cleanup()
	ctx := context.Background()
	db := ch.OpenDB(client.options())
	defer db.Close()
	core, err := fs.Sub(migrationsFS, "migrations")
	if err != nil {
		t.Fatal(err)
	}
	rendered, err := renderMigrations(core, client.db)
	if err != nil {
		t.Fatal(err)
	}
	p, err := goose.NewProvider(goose.DialectClickHouse, db, rendered,
		goose.WithTableName(client.table(coreVersionTable)), goose.WithDisableGlobalRegistry(true), goose.WithIsolateDDL(true))
	if err != nil {
		t.Fatal(err)
	}
	org, node := uuid.New(), uuid.New()
	write := func(kind string) error {
		return client.WriteEvent(ctx, EventRow{
			TS: time.Now().UTC(), OrgID: org, NodeID: node, EventID: uuid.New(), Kind: kind,
			Metric: "agent_total", Tint: "warn", Payload: "{}",
		})
	}
	if err := write("agent_session"); err != nil {
		t.Fatalf("write agent_session: %v", err)
	}
	if _, err := p.DownTo(ctx, 16); err != nil {
		t.Fatalf("down: %v", err)
	}
	if err := write("agent_session"); err == nil {
		t.Error("agent_session is still a kind after down")
	}
	if err := write("long_process"); err != nil {
		t.Errorf("write long_process after down: %v", err)
	}
	if _, err := p.Up(ctx); err != nil {
		t.Fatalf("up again: %v", err)
	}
	if err := write("agent_session"); err != nil {
		t.Errorf("write agent_session after up: %v", err)
	}
}

// agentBundle makes one sample with the given agent rows.
func agentBundle(org, node uuid.UUID, ts time.Time, items []AgentRow, ctxs []AgentCtxRow) IngestBundle {
	return IngestBundle{
		Sample: SampleRow{
			TS: ts, OrgID: org, NodeID: node, SchemaV: 1, Errors: []string{},
			CPUCores: 4, MemTotal: 1000,
			AgentTotal: u16(3), AgentActive: u16(2), AgentIdle: u16(1), AgentCPU: f32(200), AgentRSS: u64(500), AgentProcs: u32(9),
		},
		Procs:    []ProcRow{{TS: ts, OrgID: org, NodeID: node, PID: 11, Name: "go", CPUPct: 90, StartTS: ts, AgentPID: 10}},
		Agents:   items,
		AgentCtx: ctxs,
	}
}

func u16(v uint16) *uint16 { return &v }

func TestAgentSessionsRoundTrip(t *testing.T) {
	t.Parallel()
	client, cleanup := startClickHouse(t)
	defer cleanup()
	ctx := context.Background()
	org, node := uuid.New(), uuid.New()
	now := time.Now().UTC().Truncate(time.Second)
	startA, startB := now.Add(-3*time.Hour), now.Add(-2*time.Hour)

	var bundles []IngestBundle
	for i, cpu := range []float32{100, 200, 300} {
		ts := now.Add(time.Duration(i-3) * 10 * time.Second)
		title, model := "old title", "sonnet"
		if i == 2 {
			title, model = "new title", "opus"
		}
		bundles = append(bundles, agentBundle(org, node, ts,
			[]AgentRow{
				{TS: ts, OrgID: org, NodeID: node, PID: 10, StartTS: startA, Kind: "claude", CPUPct: cpu, RSS: uint64(i+1) << 20, Procs: uint32(i + 1), TopPID: 11, TopName: "go", TopCPU: cpu - 10, Status: "busy"},
				{TS: ts, OrgID: org, NodeID: node, PID: 20, StartTS: startB, Kind: "codex", ParentPID: 10, CPUPct: 10, RSS: 50 << 20, Procs: 1, TopPID: 21, TopName: "node", TopCPU: 5},
			},
			[]AgentCtxRow{
				{OrgID: org, NodeID: node, PID: 10, StartTS: startA, Kind: "claude", SessionID: "s1", Title: title, Status: "busy", Version: "2.1", Model: model,
					Drivers: `[{"kind":"tmux","pid":9}]`, PrimaryKind: "tmux", Cwd: "/src/app", Repo: "app", LastTS: ts},
				{OrgID: org, NodeID: node, PID: 20, StartTS: startB, Kind: "codex", Headless: true, ParentPID: 10, Drivers: "[]", LastTS: ts},
			}))
	}
	if err := client.insert(ctx, bundles); err != nil {
		t.Fatalf("insert: %v", err)
	}

	check := func(name string, from time.Time, series bool) {
		t.Helper()
		q := AgentSessionQuery{RangeQuery: RangeQuery{OrgID: org, NodeID: node, From: from, To: now.Add(time.Minute)}, Limit: 10, By: ProcByCPU}
		if series {
			q.Series = 4
		}
		got, err := client.AgentSessions(ctx, q)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if len(got) != 2 {
			t.Fatalf("%s: %d sessions, want 2: %+v", name, len(got), got)
		}
		a, b := got[0], got[1]
		if a.PID != 10 || a.Kind != "claude" || a.CPUAvg != 200 || a.CPUMax != 300 || a.RSSMax != 3<<20 || a.ProcsMax != 3 || a.TopName != "go" || !a.StartTS.Equal(startA) {
			t.Errorf("%s: session A = %+v", name, a)
		}
		if a.Ctx.Title != "new title" || a.Ctx.Model != "opus" || a.Ctx.SessionID != "s1" || a.Ctx.Version != "2.1" || a.Ctx.PrimaryKind != "tmux" || a.Ctx.Cwd != "/src/app" || a.Ctx.Headless {
			t.Errorf("%s: ctx A = %+v, want the newest title and model", name, a.Ctx)
		}
		if b.PID != 20 || b.CPUAvg != 10 || b.ParentPID != 10 || b.Kind != "codex" || !b.Ctx.Headless || b.Ctx.Drivers != "[]" {
			t.Errorf("%s: session B = %+v", name, b)
		}
		if series && (len(a.Series) == 0 || a.Series[0].CPUPct <= 0) {
			t.Errorf("%s: series = %+v", name, a.Series)
		}
	}
	check("raw", now.Add(-10*time.Minute), true)
	check("1m rollup", now.Add(-2*time.Hour), true)

	byMem, err := client.AgentSessions(ctx, AgentSessionQuery{RangeQuery: RangeQuery{OrgID: org, From: now.Add(-10 * time.Minute), To: now.Add(time.Minute)}, Limit: 1, By: ProcByMem})
	if err != nil || len(byMem) != 1 || byMem[0].PID != 20 || byMem[0].NodeID != node {
		t.Fatalf("by mem, all nodes = %+v, %v", byMem, err)
	}
	other, err := client.AgentSessions(ctx, AgentSessionQuery{RangeQuery: RangeQuery{OrgID: uuid.New(), NodeID: node, From: now.Add(-10 * time.Minute), To: now.Add(time.Minute)}, Limit: 10})
	if err != nil || len(other) != 0 {
		t.Fatalf("other org = %+v, %v", other, err)
	}

	mins, cut, err := client.AgentMinutes(ctx, org, []uuid.UUID{node}, now.Add(-time.Hour), now.Add(time.Minute), 100)
	if err != nil || cut || len(mins) < 2 || mins[0].PID != 10 || mins[0].CPUPct <= 0 || mins[0].RSS == 0 {
		t.Fatalf("minutes = %+v, cut %v, %v", mins, cut, err)
	}
	if _, cut, err = client.AgentMinutes(ctx, org, []uuid.UUID{node}, now.Add(-time.Hour), now.Add(time.Minute), 1); err != nil || !cut {
		t.Errorf("limit 1: cut %v, %v", cut, err)
	}

	// The sample columns, the proc column, the rollup and the node value.
	var (
		total, active, idle *uint16
		cpu                 *float32
		rss                 *uint64
		procs               *uint32
		agentPID            int32
	)
	if err := client.conn.QueryRow(ctx, "SELECT any(agent_total), any(agent_active), any(agent_idle_count), any(agent_cpu_pct), any(agent_rss), any(agent_procs) FROM "+client.table("samples_raw")+" WHERE node_id = ?", node).
		Scan(&total, &active, &idle, &cpu, &rss, &procs); err != nil {
		t.Fatal(err)
	}
	if *total != 3 || *active != 2 || *idle != 1 || *cpu != 200 || *rss != 500 || *procs != 9 {
		t.Errorf("sample agent columns = %v %v %v %v %v %v", *total, *active, *idle, *cpu, *rss, *procs)
	}
	if err := client.conn.QueryRow(ctx, "SELECT any(agent_pid) FROM "+client.table("procs_topn")+" WHERE node_id = ?", node).Scan(&agentPID); err != nil || agentPID != 10 {
		t.Errorf("agent_pid = %d, %v", agentPID, err)
	}
	var avgCPU float64
	if err := client.conn.QueryRow(ctx, "SELECT avgMerge(avg_agent_cpu) FROM "+client.table("agents_1m")+" WHERE node_id = ?", node).Scan(&avgCPU); err != nil || avgCPU != 50 {
		t.Errorf("agents_1m avg_agent_cpu = %v, %v; want 50 (200 of 4 cores)", avgCPU, err)
	}
	pts, _, err := client.QueryHistory(ctx, HistoryQuery{OrgID: org, NodeID: node, Metric: "agent_cpu", From: now.Add(-10 * time.Minute), To: now.Add(time.Minute)})
	if err != nil || len(pts) != 3 || pts[0].Value != 50 {
		t.Errorf("agent_cpu history = %+v, %v", pts, err)
	}
	pts, _, err = client.QueryHistory(ctx, HistoryQuery{OrgID: org, NodeID: node, Metric: "agent_mem", From: now.Add(-10 * time.Minute), To: now.Add(time.Minute)})
	if err != nil || len(pts) != 3 || pts[0].Value != 0.5 {
		t.Errorf("agent_mem history = %+v, %v", pts, err)
	}
	latest, err := client.LatestByNode(ctx, org, now.Add(-time.Hour))
	if err != nil || len(latest) != 1 || latest[0].AgentCPU == nil || *latest[0].AgentCPU != 50 {
		t.Errorf("latest = %+v, %v", latest, err)
	}
	// A node with no agents block has a nil value.
	bare := uuid.New()
	if err := client.insert(ctx, []IngestBundle{{Sample: SampleRow{TS: now, OrgID: org, NodeID: bare, SchemaV: 1, Errors: []string{}}}}); err != nil {
		t.Fatal(err)
	}
	latest, err = client.LatestByNode(ctx, org, now.Add(-time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	for _, l := range latest {
		if l.NodeID == bare && l.AgentCPU != nil {
			t.Errorf("node with no agents: AgentCPU = %v, want nil", *l.AgentCPU)
		}
	}
}

func TestAgentDetailRoundTrip(t *testing.T) {
	t.Parallel()
	client, cleanup := startClickHouse(t)
	defer cleanup()
	ctx := context.Background()
	org, node, alert := uuid.New(), uuid.New(), uuid.New()
	at := time.Now().UTC().Truncate(time.Millisecond)
	d := wire.AgentDetail{
		V: 1, TS: "2026-04-23T10:00:00Z", PID: 10, StartTS: "2026-04-23T09:00:00Z",
		Chain: []schema.ProcSample{{PID: 1, Name: "init"}}, Tree: []schema.ProcSample{{PID: 10, Name: "claude", CPUPct: 3}, {PID: 11, Name: "go", CPUPct: 300}},
	}
	if _, _, err := client.AgentDetailOf(ctx, org, alert); !errors.Is(err, ErrNoAgentDetail) {
		t.Fatalf("empty: err = %v, want ErrNoAgentDetail", err)
	}
	if err := client.WriteAgentDetail(ctx, org, node, alert, d, at); err != nil {
		t.Fatal(err)
	}
	got, ts, err := client.AgentDetailOf(ctx, org, alert)
	if err != nil {
		t.Fatal(err)
	}
	if got.PID != 10 || len(got.Tree) != 2 || got.Tree[1].Name != "go" || got.Tree[1].CPUPct != 300 || len(got.Chain) != 1 || !ts.Equal(at) {
		t.Fatalf("detail = %+v at %v", got, ts)
	}
	if _, _, err := client.AgentDetailOf(ctx, uuid.New(), alert); !errors.Is(err, ErrNoAgentDetail) {
		t.Fatalf("other org: err = %v, want ErrNoAgentDetail", err)
	}
}

func TestMigration00018UpDown(t *testing.T) {
	t.Parallel()
	client, cleanup := startClickHouse(t)
	defer cleanup()
	ctx := context.Background()
	db := ch.OpenDB(client.options())
	defer db.Close()
	core, err := fs.Sub(migrationsFS, "migrations")
	if err != nil {
		t.Fatal(err)
	}
	rendered, err := renderMigrations(core, client.db)
	if err != nil {
		t.Fatal(err)
	}
	p, err := goose.NewProvider(goose.DialectClickHouse, db, rendered,
		goose.WithTableName(client.table(coreVersionTable)), goose.WithDisableGlobalRegistry(true), goose.WithIsolateDDL(true))
	if err != nil {
		t.Fatal(err)
	}
	org, node := uuid.New(), uuid.New()
	ts := time.Now().UTC().Truncate(time.Hour).Add(-2 * time.Hour)
	if err := client.insert(ctx, []IngestBundle{
		{Sample: SampleRow{TS: ts, OrgID: org, NodeID: node, SchemaV: 1, Errors: []string{}}, Disks: []DiskRow{
			{TS: ts, OrgID: org, NodeID: node, Mount: "/", FS: "ext4", Used: 5, Total: 10},
		}},
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := p.DownTo(ctx, 17); err != nil {
		t.Fatalf("down: %v", err)
	}
	for _, tbl := range []string{"disks_1h", "disks_1h_mv"} {
		if tableExists(t, client, tbl) {
			t.Errorf("table %s still exists after down", tbl)
		}
	}
	if _, err := p.Up(ctx); err != nil {
		t.Fatalf("up again: %v", err)
	}
	// The backfill fills the rollup from the raw rows.
	waitCount(t, client, "SELECT count() FROM "+client.table("disks_1h")+" WHERE node_id = ?", node, 1)
	var used uint64
	if err := client.conn.QueryRow(ctx, "SELECT argMaxMerge(used) FROM "+client.table("disks_1h")+" WHERE node_id = ?", node).Scan(&used); err != nil || used != 5 {
		t.Fatalf("backfilled used = %d, err %v, want 5", used, err)
	}
}
