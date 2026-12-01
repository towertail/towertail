package api

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

func TestKillProcessChecksOrg(t *testing.T) {
	e := newScanEnv(t)
	path := "/v1/nodes/" + e.on.String() + "/kill-process?pid=42"
	wantCode(t, e.do(http.MethodPost, path, e.otherUser, nil), http.StatusNotFound)
	wantCode(t, e.do(http.MethodPost, path, e.user, nil), http.StatusAccepted)
}

func (e *agentEnv) kill(node uuid.UUID, token, query string) *httptest.ResponseRecorder {
	e.t.Helper()
	return e.do(http.MethodPost, "/v1/nodes/"+node.String()+"/kill-process?"+query, token, nil)
}

func (e *agentEnv) claim(token string) wire.KillProcessPayload {
	e.t.Helper()
	rec := e.do(http.MethodGet, "/v1/control/next", token, nil)
	wantCode(e.t, rec, http.StatusOK)
	var msg wire.ControlNextResponse
	decode(e.t, rec.Body.Bytes(), &msg)
	if msg.Kind != store.ControlKindKillProcess {
		e.t.Fatalf("kind = %q", msg.Kind)
	}
	var p wire.KillProcessPayload
	decode(e.t, msg.Payload, &p)
	return p
}

func TestKillProcessTreePayload(t *testing.T) {
	e := newAgentEnv(t)
	q := "pid=42&tree=1&grace_s=7&start_ts=" + url.QueryEscape(agentStart)
	wantCode(t, e.kill(e.node, e.admin, q), http.StatusAccepted)
	want := wire.KillProcessPayload{PID: 42, StartTS: agentStart, Tree: true, GraceS: 7}
	if got := e.claim(e.sampler); got != want {
		t.Fatalf("payload = %+v", got)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/control/next", e.sampler, nil), http.StatusNoContent)

	// Unix seconds, tree=true and the default grace.
	unix := strconv.FormatInt(time.Date(2026, 5, 1, 9, 0, 0, 0, time.UTC).Unix(), 10)
	wantCode(t, e.kill(e.node, e.admin, "pid=42&tree=true&start_ts="+unix), http.StatusAccepted)
	want.GraceS = 5
	if got := e.claim(e.sampler); got != want {
		t.Fatalf("payload = %+v", got)
	}
}

func TestKillProcessTreeNeedsStart(t *testing.T) {
	e := newAgentEnv(t)
	rec := e.kill(e.node, e.admin, "pid=42&tree=1")
	wantCode(t, rec, http.StatusBadRequest)
	if !strings.Contains(rec.Body.String(), "start_ts_required") {
		t.Fatalf("body = %s", rec.Body)
	}
	wantCode(t, e.kill(e.node, e.admin, "pid=42&tree=1&start_ts=bad"), http.StatusBadRequest)
}

func TestKillProcessTreeOldSampler(t *testing.T) {
	e := newAgentEnv(t)
	rec := e.kill(e.old, e.admin, "pid=42&tree=1&start_ts="+url.QueryEscape(agentStart))
	wantCode(t, rec, http.StatusConflict)
	if !strings.Contains(rec.Body.String(), "sampler_too_old") {
		t.Fatalf("body = %s", rec.Body)
	}
	oldSampler := e.issue(store.ZeroOrg, store.TokenKindSampler, &e.old)
	wantCode(t, e.do(http.MethodGet, "/v1/control/next", oldSampler, nil), http.StatusNoContent)
}

func TestKillProcessTreeRole(t *testing.T) {
	e := newAgentEnv(t)
	q := "pid=42&tree=1&start_ts=" + url.QueryEscape(agentStart)
	wantCode(t, e.kill(e.node, e.member, q), http.StatusForbidden)
	wantCode(t, e.kill(e.node, e.viewer, q), http.StatusForbidden)
}

func TestKillProcessGraceBounds(t *testing.T) {
	e := newAgentEnv(t)
	base := "pid=42&tree=1&start_ts=" + url.QueryEscape(agentStart) + "&grace_s="
	for _, g := range []string{"0", "61", "x"} {
		wantCode(t, e.kill(e.node, e.admin, base+g), http.StatusBadRequest)
	}
	for _, g := range []string{"1", "60"} {
		wantCode(t, e.kill(e.node, e.admin, base+g), http.StatusAccepted)
	}
}

func TestKillProcessPlain(t *testing.T) {
	e := newAgentEnv(t)
	wantCode(t, e.kill(e.old, e.admin, "pid=42"), http.StatusAccepted)
	if got := e.claim(e.issue(store.ZeroOrg, store.TokenKindSampler, &e.old)); got != (wire.KillProcessPayload{PID: 42}) {
		t.Fatalf("payload = %+v", got)
	}
	wantCode(t, e.kill(e.old, e.admin, "pid=0"), http.StatusBadRequest)
	// A plain stop with a start time keeps the time and gets no tree.
	wantCode(t, e.kill(e.node, e.admin, "pid=42&start_ts="+url.QueryEscape(agentStart)), http.StatusAccepted)
	if got := e.claim(e.sampler); got != (wire.KillProcessPayload{PID: 42, StartTS: agentStart}) {
		t.Fatalf("payload = %+v", got)
	}
}
