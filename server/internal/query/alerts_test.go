package query

import (
	"testing"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/wire"
)

func TestAlertFromRowProcKey(t *testing.T) {
	a := AlertFromRow(clickhouse.AlertRow{
		EventID: uuid.New(), Kind: "long_process",
		Payload: `{"pid":7,"name":"node","cmd":"node server.js","cpu_pct":88}`,
	}, clickhouse.AlertMark{})
	if a.Proc == nil {
		t.Fatal("no proc")
	}
	if want := wire.NewProcessKey("node", "node server.js"); a.Proc.Key != want {
		t.Fatalf("key = %+v, want %+v", a.Proc.Key, want)
	}
}

func TestAlertFromRowAgent(t *testing.T) {
	payload := `{"value":150,"previous":"ok","pid":812,"start_ts":"2027-01-03T18:13:20Z","kind":"claude","parent_pid":7,` +
		`"session_id":"s1","title":"Fix login","model":"opus","primary":{"kind":"cursor","ctx":{"workspace":"app"}},` +
		`"cwd":"/srv/app","repo":"app","cpu_pct":150,"rss":2048,"procs":4,"top":{"pid":900,"name":"node","cpu_pct":75},` +
		`"limit":"sessionCpu","limit_value":100,"high_since":"2027-01-15T08:00:00Z"}`
	a := AlertFromRow(clickhouse.AlertRow{
		Kind: "agent_session", Metric: "agent_session/812/1799000000/sessionCpu", Tint: "warn", Payload: payload,
	}, clickhouse.AlertMark{})
	g := a.Agent
	if a.Value != 150 || a.Proc != nil || g == nil {
		t.Fatalf("alert = %+v", a)
	}
	if g.PID != 812 || g.StartTS != "2027-01-03T18:13:20Z" || g.Kind != "claude" || g.ParentPID != 7 || g.SessionID != "s1" ||
		g.Title != "Fix login" || g.Model != "opus" || g.Cwd != "/srv/app" || g.Repo != "app" || g.CPUPct != 150 ||
		g.RSS != 2048 || g.Procs != 4 || g.Limit != "sessionCpu" || g.HighSince != "2027-01-15T08:00:00Z" {
		t.Fatalf("agent = %+v", g)
	}
	if g.Primary == nil || g.Primary.Kind != "cursor" || g.Primary.Ctx["workspace"] != "app" || g.Top == nil || g.Top.Name != "node" {
		t.Fatalf("primary %+v, top %+v", g.Primary, g.Top)
	}
	// A payload with no limit gives no agent.
	if a := AlertFromRow(clickhouse.AlertRow{Kind: "agent_session", Payload: `{"value":1}`}, clickhouse.AlertMark{}); a.Agent != nil {
		t.Errorf("agent = %+v", a.Agent)
	}
}

func TestAlertFromRowSource(t *testing.T) {
	a := AlertFromRow(clickhouse.AlertRow{
		Kind: "threshold_crossed", Metric: "nfs/OrbStack", Tint: "critical",
		Payload: `{"value":1408,"source":"OrbStack","mounts_per_h":1408,"resets_per_h":1402}`,
	}, clickhouse.AlertMark{})
	if a.Source != "OrbStack" || a.Metric != "nfs/OrbStack" || a.Value != 1408 {
		t.Errorf("alert = %+v", a)
	}
	if a := AlertFromRow(clickhouse.AlertRow{Kind: "threshold_crossed", Metric: "cpu", Payload: `{"value":1}`}, clickhouse.AlertMark{}); a.Source != "" {
		t.Errorf("source = %q, want empty", a.Source)
	}
}
