package api

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/internal/agents"
	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

const agentStart = "2026-05-01T09:00:00Z"

type agentEnv struct {
	*testEnv
	node, hidden, old     uuid.UUID
	viewer, member, admin string
	sampler, samplerHide  string
	details               *agents.DetailManager
}

func newAgentEnv(t *testing.T) *agentEnv {
	t.Helper()
	e := &agentEnv{testEnv: newTestEnv(t), node: uuid.New(), hidden: uuid.New(), old: uuid.New()}
	reg := agents.NewRegistry(nil, nil)
	reg.Observe(e.node, "1.8.0+abc", nil)
	reg.Observe(e.hidden, "1.8.0+abc", nil)
	reg.Observe(e.old, "1.7.0+abc", nil)
	e.details = agents.NewDetailManager(e.st, nil, nil, nil, nil)
	viewer, member, admin := uuid.New(), uuid.New(), uuid.New()
	e.serve(Deps{
		Agents:  reg,
		Details: e.details,
		Roles:   mapRoles{viewer: store.RoleViewer, member: store.RoleMember, admin: store.RoleAdmin},
	})
	for _, n := range []store.Node{
		{ID: e.node, DisplayName: "a", Kind: "ssh"},
		{ID: e.hidden, DisplayName: "b", Kind: "ssh", HideProcFolders: true},
		{ID: e.old, DisplayName: "c", Kind: "ssh"},
	} {
		if err := e.st.PutNode(context.Background(), store.ZeroOrg, n); err != nil {
			t.Fatal(err)
		}
	}
	user := func(u uuid.UUID) string {
		raw, _, err := e.issuer.Issue(context.Background(), store.ZeroOrg, store.TokenKindUser, "test", nil, &u)
		if err != nil {
			t.Fatal(err)
		}
		return raw
	}
	e.viewer, e.member, e.admin = user(viewer), user(member), user(admin)
	e.sampler = e.issue(store.ZeroOrg, store.TokenKindSampler, &e.node)
	e.samplerHide = e.issue(store.ZeroOrg, store.TokenKindSampler, &e.hidden)
	return e
}

func (e *agentEnv) path(node uuid.UUID) string {
	return "/v1/nodes/" + node.String() + "/agents/detail?pid=42&start_ts=" + url.QueryEscape(agentStart)
}

func (e *agentEnv) request(node uuid.UUID) wire.AgentDetailJob {
	e.t.Helper()
	rec := e.do(http.MethodPost, e.path(node), e.member, nil)
	wantCode(e.t, rec, http.StatusAccepted)
	var j wire.AgentDetailJob
	decode(e.t, rec.Body.Bytes(), &j)
	return j
}

func (e *agentEnv) put(token string, job uuid.UUID, body string) *httptest.ResponseRecorder {
	return e.do(http.MethodPut, "/v1/agents/"+job.String()+"/detail", token, gzipBytes([]byte(body)), "Content-Encoding", "gzip")
}

func TestRequestAgentDetailRoles(t *testing.T) {
	e := newAgentEnv(t)
	wantCode(t, e.do(http.MethodPost, e.path(e.node), e.viewer, nil), http.StatusForbidden)
	j := e.request(e.node)
	if j.State != wire.AgentJobQueued || j.NodeID != e.node || j.PID != 42 {
		t.Fatalf("job = %+v", j)
	}

	rec := e.do(http.MethodGet, "/v1/control/next", e.sampler, nil)
	wantCode(t, rec, http.StatusOK)
	var msg wire.ControlNextResponse
	decode(t, rec.Body.Bytes(), &msg)
	var p wire.AgentDetailPayload
	decode(t, msg.Payload, &p)
	if msg.Kind != "agent_detail" || p.JobID != j.ID.String() || p.PID != 42 {
		t.Fatalf("control = %+v %+v", msg, p)
	}

	rec = e.do(http.MethodGet, "/v1/agents/details/"+j.ID.String(), e.viewer, nil)
	wantCode(t, rec, http.StatusOK)
	wantCode(t, e.do(http.MethodGet, "/v1/agents/details/"+uuid.NewString(), e.viewer, nil), http.StatusNotFound)
}

func TestRequestAgentDetailBadInput(t *testing.T) {
	e := newAgentEnv(t)
	base := "/v1/nodes/" + e.node.String() + "/agents/detail"
	for _, q := range []string{"", "?pid=0&start_ts=" + agentStart, "?pid=x&start_ts=" + agentStart, "?pid=42", "?pid=42&start_ts=yesterday"} {
		wantCode(t, e.do(http.MethodPost, base+q, e.member, nil), http.StatusBadRequest)
	}
	wantCode(t, e.do(http.MethodPost, e.path(uuid.New()), e.member, nil), http.StatusNotFound)
}

func TestRequestAgentDetailOldSampler(t *testing.T) {
	e := newAgentEnv(t)
	rec := e.do(http.MethodPost, e.path(e.old), e.member, nil)
	wantCode(t, rec, http.StatusConflict)
	var env wire.APIErrorEnvelope
	decode(t, rec.Body.Bytes(), &env)
	if env.Error.Code != "sampler_too_old" || env.Error.Message != "The sampler of this host is too old. Update it in the Towertail app." {
		t.Fatalf("error = %+v", env.Error)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/control/next", e.issue(store.ZeroOrg, store.TokenKindSampler, &e.old), nil), http.StatusNoContent)
}

func TestAgentDetailResultOtherNode(t *testing.T) {
	e := newAgentEnv(t)
	j := e.request(e.node)
	wantCode(t, e.put(e.samplerHide, j.ID, `{"v":1,"pid":42}`), http.StatusForbidden)
	wantCode(t, e.put(e.sampler, uuid.New(), `{"v":1,"pid":42}`), http.StatusNotFound)
	wantCode(t, e.do(http.MethodPut, "/v1/agents/"+j.ID.String()+"/detail", e.member, []byte(`{}`)), http.StatusForbidden)
	if got, _ := e.details.Job(store.ZeroOrg, j.ID); got.State != wire.AgentJobQueued {
		t.Fatalf("state = %q, want queued", got.State)
	}
}

func TestAgentDetailResultBody(t *testing.T) {
	e := newAgentEnv(t)
	j := e.request(e.node)
	body := `{"v":1,"ts":"2026-05-01T12:00:00Z","pid":42,"start_ts":"` + agentStart + `",` +
		`"agent":{"pid":42,"start_ts":"` + agentStart + `","kind":"claude","headless":false,"cpu_pct":3,"rss":1000,"procs":2},` +
		`"chain":[{"pid":1,"name":"init","cpu_pct":0,"rss":1}],` +
		`"tree":[{"pid":42,"ppid":1,"name":"claude","cpu_pct":3,"rss":1000,"cwd":"/src/x","repo":"x"}]}`
	wantCode(t, e.put(e.sampler, j.ID, body), http.StatusNoContent)

	rec := e.do(http.MethodGet, "/v1/agents/details/"+j.ID.String(), e.viewer, nil)
	wantCode(t, rec, http.StatusOK)
	var got wire.AgentDetailJob
	decode(t, rec.Body.Bytes(), &got)
	if got.State != wire.AgentJobDone || got.Done == nil || got.Detail == nil {
		t.Fatalf("job = %+v", got)
	}
	d := got.Detail
	if d.PID != 42 || d.StartTS != agentStart || d.Agent == nil || d.Agent.Kind != "claude" ||
		len(d.Chain) != 1 || len(d.Tree) != 1 || d.Tree[0].Cwd != "/src/x" || d.Tree[0].Repo != "x" {
		t.Fatalf("detail = %+v", d)
	}

	// A plain body with no gzip works too, and an error gives failed.
	j2, err := e.details.Request(context.Background(), store.ZeroOrg, e.node, 43, mustTime(t, agentStart), uuid.New())
	if err != nil {
		t.Fatal(err)
	}
	rec = e.do(http.MethodPut, "/v1/agents/"+j2.ID.String()+"/detail", e.sampler, []byte(`{"error":"process gone"}`))
	wantCode(t, rec, http.StatusNoContent)
	if got, _ := e.details.Job(store.ZeroOrg, j2.ID); got.State != wire.AgentJobFailed || got.Error != "process gone" {
		t.Fatalf("job = %+v", got)
	}
	wantCode(t, e.do(http.MethodPut, "/v1/agents/"+j2.ID.String()+"/detail", e.sampler, []byte(`not json`)), http.StatusBadRequest)
}

func TestAgentDetailResultHidesFolders(t *testing.T) {
	e := newAgentEnv(t)
	j, err := e.details.Request(context.Background(), store.ZeroOrg, e.hidden, 42, mustTime(t, agentStart), uuid.New())
	if err != nil {
		t.Fatal(err)
	}
	body := `{"v":1,"pid":42,"start_ts":"` + agentStart + `",` +
		`"agent":{"pid":42,"start_ts":"` + agentStart + `","kind":"claude","cwd":"/src/x","repo":"x","cpu_pct":0,"rss":0,"procs":1},` +
		`"chain":[{"pid":1,"name":"sh","cwd":"/a","repo":"a","cpu_pct":0,"rss":0}],` +
		`"tree":[{"pid":42,"name":"claude","cwd":"/src/x","repo":"x","cpu_pct":0,"rss":0}]}`
	wantCode(t, e.put(e.samplerHide, j.ID, body), http.StatusNoContent)
	got, err := e.details.Job(store.ZeroOrg, j.ID)
	if err != nil || got.Detail == nil {
		t.Fatalf("job = %+v, %v", got, err)
	}
	d := got.Detail
	for _, r := range append(append([]schema.ProcSample{}, d.Chain...), d.Tree...) {
		if r.Cwd != "" || r.Repo != "" {
			t.Fatalf("row keeps a folder: %+v", r)
		}
	}
	if d.Agent == nil || d.Agent.Cwd != "" || d.Agent.Repo != "" || d.Agent.Kind != "claude" {
		t.Fatalf("agent = %+v", d.Agent)
	}
}

func mustTime(t *testing.T, s string) time.Time {
	t.Helper()
	v, err := time.Parse(time.RFC3339, s)
	if err != nil {
		t.Fatal(err)
	}
	return v
}

// agentsReader gives the sessions of the agents route. The other methods of
// query.Reader panic.
type agentsReader struct {
	query.Reader
	sessions []clickhouse.AgentSessionStat
	got      clickhouse.AgentSessionQuery
}

func (r *agentsReader) AgentSessions(_ context.Context, q clickhouse.AgentSessionQuery) ([]clickhouse.AgentSessionStat, error) {
	r.got = q
	return r.sessions, nil
}

func (r *agentsReader) OpenAlerts(context.Context, uuid.UUID) ([]clickhouse.AlertRow, error) {
	return nil, nil
}

func (r *agentsReader) AlertMarks(context.Context, uuid.UUID, []uuid.UUID) (map[uuid.UUID]clickhouse.AlertMark, error) {
	return nil, nil
}

func TestNodeAgentsRange(t *testing.T) {
	e := newAgentEnv(t)
	start := time.Now().Add(-2 * time.Hour).UTC().Truncate(time.Second)
	r := &agentsReader{sessions: []clickhouse.AgentSessionStat{
		{NodeID: e.node, PID: 7, StartTS: start, Kind: "claude", FirstSeen: start, LastSeen: start, CPUAvg: 90, RSSMax: 5},
	}}
	e.srv.query = query.NewService(r, e.st, fixedLimits(1), nil)
	get := func(q string) *httptest.ResponseRecorder {
		return e.do(http.MethodGet, "/v1/nodes/"+e.node.String()+"/agents"+q, e.viewer, nil)
	}

	rec := get("?by=mem&limit=500&series=30&from=now-72h")
	wantCode(t, rec, http.StatusOK)
	var got wire.NodeAgents
	decode(t, rec.Body.Bytes(), &got)
	if !got.Clamped || len(got.Sessions) != 1 || got.Sessions[0].PID != 7 || got.Sessions[0].CPUAvg != 90 {
		t.Errorf("body = %+v", got)
	}
	if r.got.By != clickhouse.ProcByMem || r.got.Limit != query.MaxAgents || r.got.Series != 30 || r.got.NodeID != e.node {
		t.Errorf("query = %+v", r.got)
	}

	rec = get("")
	wantCode(t, rec, http.StatusOK)
	if r.got.By != clickhouse.ProcByCPU || r.got.Limit != 50 || r.got.To.Sub(r.got.From) != time.Hour {
		t.Errorf("default query = %+v", r.got)
	}

	for _, q := range []string{"?by=x", "?limit=0", "?limit=x", "?series=121", "?series=-1"} {
		wantCode(t, get(q), http.StatusBadRequest)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/nodes/"+uuid.NewString()+"/agents", e.viewer, nil), http.StatusNotFound)
	wantCode(t, e.do(http.MethodGet, "/v1/nodes/bad/agents", e.viewer, nil), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodGet, "/v1/nodes/"+e.node.String()+"/agents", "", nil), http.StatusUnauthorized)

	// No ClickHouse reader gives 503.
	e.srv.query = query.NewService(nil, e.st, nil, nil)
	wantCode(t, get(""), http.StatusServiceUnavailable)
}
