package clickhouse

import (
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ClickHouse/clickhouse-go/v2/lib/driver"
	"github.com/google/uuid"

	"github.com/towertail/sampler/pkg/schema"
	"github.com/towertail/towertail/server/config"
)

// fakeInserter fails the first fails calls, then keeps the bundles.
type fakeInserter struct {
	mu    sync.Mutex
	fails int
	calls int
	got   []IngestBundle
}

func (f *fakeInserter) insert(_ context.Context, b []IngestBundle) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls++
	if f.fails > 0 {
		f.fails--
		return errors.New("down")
	}
	f.got = append(f.got, b...)
	return nil
}

func (f *fakeInserter) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.got)
}

func testBatcher(t *testing.T, ins inserter) (*batcher, *spill) {
	t.Helper()
	sp, err := newSpill(t.TempDir(), 1<<20)
	if err != nil {
		t.Fatal(err)
	}
	b := newBatcher(config.ClickHouseConfig{BatchFlushPeriod: 10 * time.Millisecond}, ins, sp, slog.New(slog.NewTextHandler(io.Discard, nil)))
	b.delays = []time.Duration{time.Millisecond, time.Millisecond, time.Millisecond}
	return b, sp
}

func bundle() IngestBundle {
	return IngestBundle{
		Sample: SampleRow{TS: time.Now().UTC().Truncate(time.Millisecond), OrgID: uuid.New(), NodeID: uuid.New(), SchemaV: 1, HostName: "h", Errors: []string{}},
		Disks:  []DiskRow{{Mount: "/", Used: 1, Total: 2}},
	}
}

func TestEnqueueAllOrNothing(t *testing.T) {
	b, _ := testBatcher(t, &fakeInserter{})
	// No run loop, so the queue only fills.
	for range queueSize - 1 {
		if err := b.Enqueue(bundle()); err != nil {
			t.Fatal(err)
		}
	}
	if err := b.Enqueue(bundle(), bundle()); !errors.Is(err, ErrBusy) {
		t.Fatalf("err = %v, want ErrBusy", err)
	}
	if n := len(b.in); n != queueSize-1 {
		t.Fatalf("queue = %d, want %d", n, queueSize-1)
	}
	if err := b.Enqueue(bundle()); err != nil {
		t.Fatalf("last slot: %v", err)
	}
}

func TestFlushSpillsThenReplays(t *testing.T) {
	ins := &fakeInserter{fails: 4}
	b, sp := testBatcher(t, ins)

	first := bundle()
	b.flushPending("test", []IngestBundle{first})
	if ins.count() != 0 || ins.calls != 4 {
		t.Fatalf("calls = %d, rows = %d, want 4 calls and no rows", ins.calls, ins.count())
	}
	path, ok := sp.oldest()
	if !ok {
		t.Fatal("no spill file")
	}

	b.flushPending("test", []IngestBundle{bundle()})
	if ins.count() != 2 {
		t.Fatalf("rows = %d, want 2", ins.count())
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("spill file not removed: %v", err)
	}
	if got := ins.got[1]; got.Sample.NodeID != first.Sample.NodeID || !got.Sample.TS.Equal(first.Sample.TS) || len(got.Disks) != 1 {
		t.Fatalf("replayed bundle = %+v, want %+v", got, first)
	}
}

func TestSpillRejectsBadFile(t *testing.T) {
	ins := &fakeInserter{}
	b, sp := testBatcher(t, ins)
	bad := filepath.Join(sp.dir, "00000000000000000001"+spillExt)
	if err := os.WriteFile(bad, []byte("not gzip"), 0o600); err != nil {
		t.Fatal(err)
	}
	b.flushPending("test", []IngestBundle{bundle()})
	if _, err := os.Stat(bad + ".bad"); err != nil {
		t.Fatalf("bad file not moved: %v", err)
	}
	if _, ok := sp.oldest(); ok {
		t.Fatal("bad file still listed")
	}
}

func TestSpillMax(t *testing.T) {
	sp, err := newSpill(t.TempDir(), 10)
	if err != nil {
		t.Fatal(err)
	}
	if err := sp.write([]IngestBundle{bundle()}); err == nil {
		t.Fatal("write over max: want error")
	}
	if _, ok := sp.oldest(); ok {
		t.Fatal("file kept over max")
	}
}

func TestStopSpillsWithoutDelay(t *testing.T) {
	ins := &fakeInserter{fails: 100}
	b, sp := testBatcher(t, ins)
	b.delays = []time.Duration{time.Hour}
	b.cfg.BatchFlushPeriod = time.Hour
	b.start()
	if err := b.Enqueue(bundle()); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { b.stop(); close(done) }()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("stop waits for the retry delay")
	}
	if _, ok := sp.oldest(); !ok {
		t.Fatal("no spill file after stop")
	}
}

// batchCall is one prepared batch of a fake connection.
type batchCall struct {
	query string
	rows  [][]any
}

// fakeConn keeps the batches that flush writes. Other methods panic.
type fakeConn struct {
	driver.Conn
	calls []*batchCall
}

func (f *fakeConn) PrepareBatch(_ context.Context, query string, _ ...driver.PrepareBatchOption) (driver.Batch, error) {
	call := &batchCall{query: query}
	f.calls = append(f.calls, call)
	return &fakeBatch{call: call}, nil
}

type fakeBatch struct {
	driver.Batch
	call *batchCall
}

func (b *fakeBatch) Append(v ...any) error { b.call.rows = append(b.call.rows, v); return nil }
func (b *fakeBatch) Send() error           { return nil }

var (
	columnList  = regexp.MustCompile(`(?s)\(([^)]*)\)\s*$`)
	createTable = `(?s)CREATE TABLE IF NOT EXISTS \{\{\.DB\}\}\.%s\n\((.*?)\n\)\nENGINE`
)

// migrationColumns gives the column names of a table in migration 00016.
func migrationColumns(t *testing.T, table string) []string {
	t.Helper()
	body, err := migrationsFS.ReadFile("migrations/00016_agents.sql")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(strings.Replace(createTable, "%s", table, 1)).FindSubmatch(body)
	if m == nil {
		t.Fatalf("table %s not in 00016_agents.sql", table)
	}
	var cols []string
	for _, line := range strings.Split(string(m[1]), "\n") {
		if f := strings.Fields(line); len(f) > 0 {
			cols = append(cols, f[0])
		}
	}
	return cols
}

func TestFlushColumnsAgents(t *testing.T) {
	now := time.Now().UTC()
	fc := &fakeConn{}
	c := &Client{db: "t", conn: fc}
	set := flushSet{
		samples: []SampleRow{{TS: now}},
		procs:   []ProcRow{{TS: now, AgentPID: 7}},
		agents:  []AgentRow{{TS: now, PID: 7}},
		ctx:     []AgentCtxRow{{PID: 7, LastTS: now}},
	}
	if err := c.flush(context.Background(), set); err != nil {
		t.Fatal(err)
	}
	calls := map[string]*batchCall{}
	for _, call := range fc.calls {
		table := strings.Fields(call.query)[2]
		calls[strings.TrimPrefix(table, "t.")] = call
	}
	for _, tc := range []struct {
		table string
		want  []string
	}{
		{"samples_raw", []string{"agent_total", "agent_active", "agent_cpu_pct", "agent_rss", "agent_procs", "agent_idle_count"}},
		{"procs_topn", []string{"agent_pid"}},
	} {
		call := calls[tc.table]
		if call == nil {
			t.Fatalf("no insert into %s", tc.table)
		}
		var cols []string
		for _, c := range strings.Split(columnList.FindStringSubmatch(call.query)[1], ",") {
			cols = append(cols, strings.TrimSpace(c))
		}
		if len(cols) != len(call.rows[0]) {
			t.Errorf("%s: %d columns, %d values", tc.table, len(cols), len(call.rows[0]))
		}
		for _, w := range tc.want {
			if !slices.Contains(cols, w) {
				t.Errorf("%s: column %s not in the insert", tc.table, w)
			}
		}
	}
	// These inserts have no column list, so the values must match the table.
	for _, table := range []string{"agent_sessions", "agent_session_ctx"} {
		call := calls[table]
		if call == nil {
			t.Fatalf("no insert into %s", table)
		}
		if cols := migrationColumns(t, table); len(cols) != len(call.rows[0]) {
			t.Errorf("%s: %d columns %v, %d values", table, len(cols), cols, len(call.rows[0]))
		}
	}
}

func writeGzipLines(path string, lines ...[]byte) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()
	gz := gzip.NewWriter(f)
	for _, l := range lines {
		if _, err := gz.Write(append(l, '\n')); err != nil {
			return err
		}
	}
	return gz.Close()
}

func TestSpillOldBundle(t *testing.T) {
	sp, err := newSpill(t.TempDir(), 1<<20)
	if err != nil {
		t.Fatal(err)
	}
	// A bundle from before agents: the JSON has no agent keys.
	raw, err := json.Marshal(bundle())
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]json.RawMessage
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	delete(m, "Agents")
	delete(m, "AgentCtx")
	var sample map[string]json.RawMessage
	if err := json.Unmarshal(m["Sample"], &sample); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"AgentTotal", "AgentActive", "AgentIdle", "AgentCPU", "AgentRSS", "AgentProcs"} {
		delete(sample, k)
	}
	m["Sample"], _ = json.Marshal(sample)
	line, _ := json.Marshal(m)
	if err := writeGzipLines(filepath.Join(sp.dir, "00000000000000000001"+spillExt), line); err != nil {
		t.Fatal(err)
	}
	path, ok := sp.oldest()
	if !ok {
		t.Fatal("no spill file")
	}
	got, err := sp.read(path)
	if err != nil || len(got) != 1 {
		t.Fatalf("read = %v, %v", got, err)
	}
	if b := got[0]; b.Agents != nil || b.AgentCtx != nil || b.Sample.AgentCPU != nil || len(b.Disks) != 1 {
		t.Fatalf("old bundle = %+v", b)
	}
}

// A new bundle keeps its agent rows through the spill.
func TestSpillAgentRows(t *testing.T) {
	sp, err := newSpill(t.TempDir(), 1<<20)
	if err != nil {
		t.Fatal(err)
	}
	b := bundle()
	b.Sample.AgentCPU = ptr(float32(12.5))
	b.Agents = []AgentRow{{TS: b.Sample.TS, PID: 4, Kind: "claude"}}
	b.AgentCtx = []AgentCtxRow{{PID: 4, Title: "t", Drivers: "[]", LastTS: b.Sample.TS}}
	if err := sp.write([]IngestBundle{b}); err != nil {
		t.Fatal(err)
	}
	path, _ := sp.oldest()
	got, err := sp.read(path)
	if err != nil || len(got) != 1 {
		t.Fatalf("read = %v, %v", got, err)
	}
	if g := got[0]; len(g.Agents) != 1 || g.Agents[0].Kind != "claude" || g.AgentCtx[0].Title != "t" || g.Sample.AgentCPU == nil || *g.Sample.AgentCPU != 12.5 {
		t.Fatalf("bundle = %+v", g)
	}
}

func TestSetHealthChecksFields(t *testing.T) {
	h := &schema.HealthInfo{
		Mounts:  &schema.MountInfo{Local: 5, Network: 282},
		Docker:  &schema.DockerInfo{VolumesUnused: 234, Reclaimable: schema.DockerBytes{Total: 38_700_000_000}},
		Sampler: &schema.SamplerInfo{SampleMs: 7500, Timeouts10m: 2},
	}
	var s SampleRow
	s.SetHealth(h)
	if s.DockerVolumesUnused == nil || *s.DockerVolumesUnused != 234 || s.DockerReclaim == nil || *s.DockerReclaim != 38_700_000_000 ||
		s.NetworkMounts == nil || *s.NetworkMounts != 282 || s.CollectorTimeouts == nil || *s.CollectorTimeouts != 2 ||
		s.SampleMs == nil || *s.SampleMs != 7500 {
		t.Errorf("row = %+v", s)
	}

	h.Docker.Error = "no socket"
	var e SampleRow
	e.SetHealth(h)
	if e.DockerVolumesUnused != nil || e.DockerReclaim != nil || e.NetworkMounts == nil || e.SampleMs == nil {
		t.Errorf("docker with error: %+v", e)
	}

	var none SampleRow
	none.SetHealth(&schema.HealthInfo{})
	if none.DockerVolumesUnused != nil || none.DockerReclaim != nil || none.NetworkMounts != nil || none.CollectorTimeouts != nil || none.SampleMs != nil {
		t.Errorf("empty health: %+v", none)
	}

	var big SampleRow
	big.SetHealth(&schema.HealthInfo{Sampler: &schema.SamplerInfo{Timeouts10m: 1 << 20, SampleMs: -5}})
	if *big.CollectorTimeouts != math.MaxUint16 || *big.SampleMs != 0 {
		t.Errorf("clamp: %d, %d", *big.CollectorTimeouts, *big.SampleMs)
	}
}

func TestSetHealthNFS(t *testing.T) {
	var s SampleRow
	s.SetHealth(&schema.HealthInfo{
		NFS: &schema.NFSInfo{Sources: []schema.NFSSource{
			{Source: "orbstack", MountsPerH: 120, ResetsPerH: 3},
			{Source: "nas", MountsPerH: 30, ResetsPerH: 4},
		}},
		Crashes: &schema.CrashInfo{Panics7d: 2},
	})
	if s.NFSMountsH == nil || *s.NFSMountsH != 150 || s.NFSResetsH == nil || *s.NFSResetsH != 7 || s.KernelPanics7d == nil || *s.KernelPanics7d != 2 {
		t.Errorf("row = %+v", s)
	}

	var empty SampleRow
	empty.SetHealth(&schema.HealthInfo{NFS: &schema.NFSInfo{}})
	if empty.NFSMountsH == nil || *empty.NFSMountsH != 0 || empty.NFSResetsH == nil || *empty.NFSResetsH != 0 || empty.KernelPanics7d != nil {
		t.Errorf("no sources: %+v", empty)
	}

	var none SampleRow
	none.SetHealth(&schema.HealthInfo{})
	if none.NFSMountsH != nil || none.NFSResetsH != nil || none.KernelPanics7d != nil {
		t.Errorf("no blocks: %+v", none)
	}

	var big SampleRow
	big.SetHealth(&schema.HealthInfo{Crashes: &schema.CrashInfo{Panics7d: 1000}})
	if *big.KernelPanics7d != math.MaxUint8 {
		t.Errorf("clamp: %d", *big.KernelPanics7d)
	}
}

func TestFlushColumnsChecks(t *testing.T) {
	fc := &fakeConn{}
	c := &Client{db: "t", conn: fc}
	row := SampleRow{TS: time.Now().UTC()}
	row.SetHealth(&schema.HealthInfo{Sampler: &schema.SamplerInfo{SampleMs: 10}})
	if err := c.flush(context.Background(), flushSet{samples: []SampleRow{row}}); err != nil {
		t.Fatal(err)
	}
	call := fc.calls[0]
	var cols []string
	for _, c := range strings.Split(columnList.FindStringSubmatch(call.query)[1], ",") {
		cols = append(cols, strings.TrimSpace(c))
	}
	if len(cols) != len(call.rows[0]) {
		t.Errorf("%d columns, %d values", len(cols), len(call.rows[0]))
	}
	for _, w := range []string{"docker_volumes_unused", "docker_reclaim_bytes", "network_mounts", "collector_timeouts", "sample_ms", "nfs_mounts_h", "nfs_resets_h", "kernel_panics_7d"} {
		if !slices.Contains(cols, w) {
			t.Errorf("column %s not in the insert", w)
		}
	}
}
