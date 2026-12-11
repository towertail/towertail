package api

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/internal/hub"
	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

const progressLine = `{"t":"progress","v":1,"files":10,"dirs":2,"bytes":100,"no_access_dirs":0,"current":"/var","elapsed_ms":2000,"used_bytes":0,"top":[]}`

// scanEnv is a server with two nodes: on (allowDiskScan) and off.
type scanEnv struct {
	*testEnv
	user, otherUser       string
	on, off               uuid.UUID
	samplerOn, samplerOff string
}

func newScanEnv(t *testing.T) *scanEnv {
	t.Helper()
	return newGatedScanEnv(t, nil, nil)
}

type planGate bool

func (g planGate) DiskCareAllowed(context.Context, uuid.UUID) bool { return bool(g) }

type samplerVersions bool

func (v samplerVersions) AtLeast(context.Context, uuid.UUID, uuid.UUID, string) bool { return bool(v) }

// newGatedScanEnv is newScanEnv with a plan gate and sampler versions.
func newGatedScanEnv(t *testing.T, gate scan.PlanGate, versions scan.Versions) *scanEnv {
	t.Helper()
	e := &scanEnv{testEnv: newTestEnv(t), on: uuid.New(), off: uuid.New()}
	scanStore, err := scan.NewStore(e.st.DB())
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.DiscardHandler)
	h := hub.New(log, hub.Options{})
	scans := scan.NewManager(scanStore, e.st, h, gate, versions, log, nil)
	e.serve(Deps{
		Log:        log,
		Hub:        h,
		Scans:      scans,
		DailyScans: scan.NewScheduler(scans, e.st, versions, log, nil),
		Channels:   &fakeChannels{},
	})
	for _, n := range []store.Node{
		{ID: e.on, DisplayName: "on", Kind: "ssh", AllowDiskScan: true},
		{ID: e.off, DisplayName: "off", Kind: "ssh"},
	} {
		if err := e.st.PutNode(context.Background(), store.ZeroOrg, n); err != nil {
			t.Fatal(err)
		}
	}
	e.user = e.issue(store.ZeroOrg, store.TokenKindUser, nil)
	e.otherUser = e.issue(uuid.New(), store.TokenKindUser, nil)
	e.samplerOn = e.issue(store.ZeroOrg, store.TokenKindSampler, &e.on)
	e.samplerOff = e.issue(store.ZeroOrg, store.TokenKindSampler, &e.off)
	return e
}

func (e *scanEnv) request(node uuid.UUID) wire.DiskScanJob {
	e.t.Helper()
	rec := e.do(http.MethodPost, "/v1/nodes/"+node.String()+"/disk-scans", e.user, []byte(`{"root":"/","max_depth":6}`))
	if rec.Code != http.StatusAccepted {
		e.t.Fatalf("request: %d %s", rec.Code, rec.Body)
	}
	var j wire.DiskScanJob
	decode(e.t, rec.Body.Bytes(), &j)
	return j
}

func resultGzip(t *testing.T) []byte {
	t.Helper()
	data, err := os.ReadFile("../scan/testdata/scan-result.json")
	if err != nil {
		t.Fatal(err)
	}
	return gzipBytes(data)
}

func gzipBytes(data []byte) []byte {
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	_, _ = zw.Write(data)
	_ = zw.Close()
	return buf.Bytes()
}

func TestDiskScanRequestEndpoint(t *testing.T) {
	e := newScanEnv(t)
	j := e.request(e.on)
	if j.State != "queued" || j.NodeID != e.on || j.Root != "/" || j.MaxDepth != 6 {
		t.Fatalf("job: %+v", j)
	}

	rec := e.do(http.MethodGet, "/v1/control/next", e.samplerOn, nil)
	wantCode(t, rec, http.StatusOK)
	var msg wire.ControlNextResponse
	decode(t, rec.Body.Bytes(), &msg)
	var p wire.DiskScanPayload
	decode(t, msg.Payload, &p)
	if msg.Kind != "disk_scan" || p.JobID != j.ID.String() || p.Root != "/" || p.MaxDepth != 6 {
		t.Fatalf("control message: %+v %+v", msg, p)
	}

	rec = e.do(http.MethodPost, "/v1/nodes/"+e.on.String()+"/disk-scans", e.user, nil)
	wantCode(t, rec, http.StatusConflict)
	var env wire.APIErrorEnvelope
	decode(t, rec.Body.Bytes(), &env)
	if env.Error.Code != "conflict" || env.Job == nil || env.Job.ID != j.ID {
		t.Fatalf("409 envelope: %s", rec.Body)
	}

	rec = e.do(http.MethodPost, "/v1/nodes/"+e.off.String()+"/disk-scans", e.user, nil)
	wantCode(t, rec, http.StatusForbidden)
	decode(t, rec.Body.Bytes(), &env)
	if env.Error.Message != "disk scans are off for this node" {
		t.Fatalf("403 message: %q", env.Error.Message)
	}

	wantCode(t, e.do(http.MethodPost, "/v1/nodes/"+uuid.NewString()+"/disk-scans", e.user, nil), http.StatusNotFound)
	wantCode(t, e.do(http.MethodPost, "/v1/nodes/"+e.on.String()+"/disk-scans", e.otherUser, nil), http.StatusNotFound)
	wantCode(t, e.do(http.MethodPost, "/v1/nodes/"+e.on.String()+"/disk-scans", e.samplerOn, nil), http.StatusForbidden)

	t.Run("mode", func(t *testing.T) {
		incremental := []byte(`{"root":"/","mode":"incremental"}`)
		for _, tc := range []struct {
			name     string
			gate     scan.PlanGate
			versions scan.Versions
			status   int
			code     string
		}{
			{"free plan", planGate(false), samplerVersions(true), http.StatusPaymentRequired, "plan_limit"},
			{"old sampler", planGate(true), samplerVersions(false), http.StatusConflict, "sampler_old"},
			{"bad mode", nil, samplerVersions(true), http.StatusBadRequest, "bad_request"},
		} {
			e := newGatedScanEnv(t, tc.gate, tc.versions)
			body := incremental
			if tc.name == "bad mode" {
				body = []byte(`{"mode":"fast"}`)
			}
			rec := e.do(http.MethodPost, "/v1/nodes/"+e.on.String()+"/disk-scans", e.user, body)
			wantCode(t, rec, tc.status)
			var env wire.APIErrorEnvelope
			decode(t, rec.Body.Bytes(), &env)
			if env.Error.Code != tc.code {
				t.Errorf("%s: code %q, want %q", tc.name, env.Error.Code, tc.code)
			}
		}

		e := newGatedScanEnv(t, nil, samplerVersions(true))
		rec := e.do(http.MethodPost, "/v1/nodes/"+e.on.String()+"/disk-scans", e.user, incremental)
		wantCode(t, rec, http.StatusAccepted)
		var j wire.DiskScanJob
		decode(t, rec.Body.Bytes(), &j)
		if j.Mode != "incremental" {
			t.Fatalf("job: %+v", j)
		}
		rec = e.do(http.MethodGet, "/v1/control/next", e.samplerOn, nil)
		var msg wire.ControlNextResponse
		decode(t, rec.Body.Bytes(), &msg)
		if !strings.Contains(string(msg.Payload), `"mode":"incremental","index":true`) {
			t.Fatalf("payload %s", msg.Payload)
		}
	})
}

func TestDiskScanRefreshRequest(t *testing.T) {
	e := newScanEnv(t)
	path := "/v1/nodes/" + e.on.String() + "/disk-scans"
	for _, body := range []string{
		`{"root":"/home/dev/x","refresh_of":"relative"}`,
		`{"root":"/srv/x","refresh_of":"/home/dev"}`,
		`{"root":"/home/dev","refresh_of":"/home/dev"}`,
		`{"root":"","refresh_of":"~"}`,
		`{"root":"/home/dev/x","min_frac":1}`,
		`{"root":"/home/dev/x","min_frac":-0.1}`,
	} {
		rec := e.do(http.MethodPost, path, e.user, []byte(body))
		if rec.Code != http.StatusBadRequest {
			t.Errorf("%s: code %d, want 400", body, rec.Code)
		}
	}

	rec := e.do(http.MethodPost, path, e.user, []byte(`{"root":"/home/dev/Downloads","max_depth":5,"min_bytes":50000000,"min_frac":0,"refresh_of":"~"}`))
	wantCode(t, rec, http.StatusAccepted)
	var j wire.DiskScanJob
	decode(t, rec.Body.Bytes(), &j)
	if j.RefreshOf != "~" || j.MinFrac == nil || *j.MinFrac != 0 {
		t.Fatalf("job: %+v", j)
	}

	rec = e.do(http.MethodGet, "/v1/disk-scans/"+j.ID.String(), e.user, nil)
	wantCode(t, rec, http.StatusOK)
	var got wire.DiskScanJob
	decode(t, rec.Body.Bytes(), &got)
	if got.RefreshOf != "~" || got.MinFrac == nil || *got.MinFrac != 0 || got.Root != "/home/dev/Downloads" {
		t.Fatalf("GET job: %+v", got)
	}

	rec = e.do(http.MethodGet, "/v1/control/next", e.samplerOn, nil)
	wantCode(t, rec, http.StatusOK)
	var msg wire.ControlNextResponse
	decode(t, rec.Body.Bytes(), &msg)
	if !strings.Contains(string(msg.Payload), `"min_frac":0`) {
		t.Fatalf("payload %s has no min_frac 0", msg.Payload)
	}
}

func TestDiskScanReadEndpoints(t *testing.T) {
	e := newScanEnv(t)
	j := e.request(e.on)

	rec := e.do(http.MethodGet, "/v1/nodes/"+e.on.String()+"/disk-scans", e.user, nil)
	wantCode(t, rec, http.StatusOK)
	var list wire.DiskScanJobList
	decode(t, rec.Body.Bytes(), &list)
	if len(list.Jobs) != 1 || list.Jobs[0].ID != j.ID {
		t.Fatalf("list: %s", rec.Body)
	}
	rec = e.do(http.MethodGet, "/v1/nodes/"+e.off.String()+"/disk-scans", e.user, nil)
	wantCode(t, rec, http.StatusOK)
	if !strings.Contains(rec.Body.String(), `"jobs":[]`) {
		t.Fatalf("empty list: %s", rec.Body)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/nodes/"+uuid.NewString()+"/disk-scans", e.user, nil), http.StatusNotFound)

	rec = e.do(http.MethodGet, "/v1/disk-scans/"+j.ID.String(), e.user, nil)
	wantCode(t, rec, http.StatusOK)
	var got wire.DiskScanJob
	decode(t, rec.Body.Bytes(), &got)
	if got.ID != j.ID || got.State != "queued" {
		t.Fatalf("get: %s", rec.Body)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/disk-scans/"+uuid.NewString(), e.user, nil), http.StatusNotFound)
	wantCode(t, e.do(http.MethodGet, "/v1/disk-scans/"+j.ID.String(), e.otherUser, nil), http.StatusNotFound)
	wantCode(t, e.do(http.MethodGet, "/v1/disk-scans/"+j.ID.String()+"/result", e.user, nil), http.StatusNotFound)
}

func TestDiskScanCancelEndpoint(t *testing.T) {
	e := newScanEnv(t)
	j := e.request(e.on)
	path := "/v1/disk-scans/" + j.ID.String() + "/cancel"

	wantCode(t, e.do(http.MethodPost, path, e.otherUser, nil), http.StatusNotFound)
	wantCode(t, e.do(http.MethodPost, "/v1/disk-scans/"+uuid.NewString()+"/cancel", e.user, nil), http.StatusNotFound)

	rec := e.do(http.MethodPost, path, e.user, nil)
	wantCode(t, rec, http.StatusOK)
	var got wire.DiskScanJob
	decode(t, rec.Body.Bytes(), &got)
	if got.State != "cancelled" || got.FinishedTS == nil {
		t.Fatalf("cancel: %s", rec.Body)
	}
	// A final job does not change.
	rec = e.do(http.MethodPost, path, e.user, nil)
	wantCode(t, rec, http.StatusOK)
	decode(t, rec.Body.Bytes(), &got)
	if got.State != "cancelled" {
		t.Fatalf("second cancel: %s", rec.Body)
	}
	// The node is free again.
	e.request(e.on)
}

func TestDiskScanProgressEndpoint(t *testing.T) {
	e := newScanEnv(t)
	j := e.request(e.on)
	path := "/v1/disk-scans/" + j.ID.String() + "/progress"

	wantCode(t, e.do(http.MethodPost, path, e.samplerOff, []byte(progressLine)), http.StatusForbidden)
	wantCode(t, e.do(http.MethodPost, path, e.user, []byte(progressLine)), http.StatusForbidden)
	wantCode(t, e.do(http.MethodPost, "/v1/disk-scans/"+uuid.NewString()+"/progress", e.samplerOn, []byte(progressLine)), http.StatusNotFound)
	wantCode(t, e.do(http.MethodPost, path, e.samplerOn, []byte(`{"t":"result","v":1}`)), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodPost, path, e.samplerOn, []byte(`not json`)), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodPost, path, e.samplerOn, bytes.Repeat([]byte(" "), 2<<20)), http.StatusRequestEntityTooLarge)

	rec := e.do(http.MethodPost, path, e.samplerOn, []byte(progressLine))
	wantCode(t, rec, http.StatusOK)
	if strings.TrimSpace(rec.Body.String()) != `{"cancel":false}` {
		t.Fatalf("progress: %s", rec.Body)
	}
	rec = e.do(http.MethodGet, "/v1/disk-scans/"+j.ID.String(), e.user, nil)
	var got wire.DiskScanJob
	decode(t, rec.Body.Bytes(), &got)
	if got.State != "running" || got.StartedTS == nil || got.Progress == nil || got.Progress.Current != "/var" {
		t.Fatalf("job: %s", rec.Body)
	}
}

func TestDiskScanResultEndpoint(t *testing.T) {
	e := newScanEnv(t)
	j := e.request(e.on)
	path := "/v1/disk-scans/" + j.ID.String() + "/result"
	gz := resultGzip(t)
	ce := []string{"Content-Encoding", "gzip"}

	wantCode(t, e.do(http.MethodPut, path, e.samplerOff, gz, ce...), http.StatusForbidden)
	wantCode(t, e.do(http.MethodPut, "/v1/disk-scans/"+uuid.NewString()+"/result", e.samplerOn, gz, ce...), http.StatusNotFound)
	wantCode(t, e.do(http.MethodPut, path, e.samplerOn, make([]byte, scan.MaxResultBytes+1), ce...), http.StatusRequestEntityTooLarge)
	wantCode(t, e.do(http.MethodPut, path, e.samplerOn, []byte("plain"), ce...), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodPut, path, e.samplerOn, gzipBytes([]byte(progressLine)), ce...), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodPut, path, e.samplerOn, gzipBytes([]byte(`{"t":"result"`)), ce...), http.StatusBadRequest)

	wantCode(t, e.do(http.MethodPut, path, e.samplerOn, gz, ce...), http.StatusNoContent)
	wantCode(t, e.do(http.MethodPut, path, e.samplerOn, gz, ce...), http.StatusConflict)

	rec := e.do(http.MethodGet, path, e.user, nil, "Accept-Encoding", "gzip")
	wantCode(t, rec, http.StatusOK)
	if rec.Header().Get("Content-Encoding") != "gzip" || !strings.HasPrefix(rec.Header().Get("Content-Type"), "application/json") {
		t.Fatalf("headers: %v", rec.Header())
	}
	if !bytes.Equal(rec.Body.Bytes(), gz) {
		t.Fatalf("body is not the stored gzip (%d bytes, want %d)", rec.Body.Len(), len(gz))
	}
	wantCode(t, e.do(http.MethodGet, path, e.otherUser, nil), http.StatusNotFound)

	rec = e.do(http.MethodGet, "/v1/disk-scans/"+j.ID.String(), e.user, nil)
	var got wire.DiskScanJob
	decode(t, rec.Body.Bytes(), &got)
	if got.State != "done" || got.ResultBytes != int64(len(gz)) {
		t.Fatalf("job: %s", rec.Body)
	}
}

func TestDiskScanDiffEndpoint(t *testing.T) {
	e := newScanEnv(t)
	base := "/v1/nodes/" + e.on.String() + "/disk-scans/diff"
	wantCodeOf := func(rec *httptest.ResponseRecorder, status int, code string) {
		t.Helper()
		wantCode(t, rec, status)
		var env wire.APIErrorEnvelope
		decode(t, rec.Body.Bytes(), &env)
		if env.Error.Code != code {
			t.Fatalf("code = %q, want %q: %s", env.Error.Code, code, rec.Body)
		}
	}
	finish := func(name string) wire.DiskScanJob {
		data, err := os.ReadFile("../scan/testdata/diff/" + name)
		if err != nil {
			t.Fatal(err)
		}
		j := e.request(e.on)
		wantCode(t, e.do(http.MethodPut, "/v1/disk-scans/"+j.ID.String()+"/result", e.samplerOn, gzipBytes(data), "Content-Encoding", "gzip"), http.StatusNoContent)
		return j
	}

	wantCodeOf(e.do(http.MethodGet, base, e.user, nil), http.StatusConflict, "no_base")
	from := finish("from.json")
	wantCodeOf(e.do(http.MethodGet, base, e.user, nil), http.StatusConflict, "no_base")
	to := finish("to.json")

	rec := e.do(http.MethodGet, base+"?from=previous&depth=3", e.user, nil)
	wantCode(t, rec, http.StatusOK)
	var d wire.DiskScanDiff
	decode(t, rec.Body.Bytes(), &d)
	if d.From.ID != from.ID || d.To.ID != to.ID || d.To.State != "done" || d.Root != "/" || d.Change != 100 || len(d.Entries) != 9 {
		t.Fatalf("diff: %s", rec.Body)
	}
	if d.Unscanned == nil || d.Unscanned.Change != 500 || d.Entries[0].Path != "/home" || d.Entries[0].FromBytes == nil {
		t.Fatalf("diff: %s", rec.Body)
	}
	rec = e.do(http.MethodGet, base+"?from="+from.ID.String()+"&to="+to.ID.String()+"&path=/var", e.user, nil)
	wantCode(t, rec, http.StatusOK)
	decode(t, rec.Body.Bytes(), &d)
	if d.Path != "/var" || len(d.Entries) != 2 {
		t.Fatalf("path: %s", rec.Body)
	}

	wantCodeOf(e.do(http.MethodGet, base+"?path=/etc", e.user, nil), http.StatusUnprocessableEntity, "path_not_in_scan")
	wantCodeOf(e.do(http.MethodGet, base+"?from=soon", e.user, nil), http.StatusBadRequest, "bad_request")
	wantCodeOf(e.do(http.MethodGet, base+"?depth=9", e.user, nil), http.StatusBadRequest, "bad_request")
	wantCodeOf(e.do(http.MethodGet, base+"?from="+from.ID.String()+"&since=1h&to=x", e.user, nil), http.StatusBadRequest, "bad_request")
	wantCodeOf(e.do(http.MethodGet, base+"?from="+uuid.NewString(), e.user, nil), http.StatusNotFound, "not_found")
	wantCodeOf(e.do(http.MethodGet, base, e.otherUser, nil), http.StatusNotFound, "not_found")
	wantCodeOf(e.do(http.MethodGet, "/v1/nodes/"+e.off.String()+"/disk-scans/diff?from="+from.ID.String(), e.user, nil), http.StatusNotFound, "not_found")
}

func TestUpdateNodeKeepsAllowDiskScan(t *testing.T) {
	e := newScanEnv(t)
	path := "/v1/nodes/" + e.on.String()
	rec := e.do(http.MethodPut, path, e.user, []byte(`{"displayName":"renamed","kind":"ssh"}`))
	wantCode(t, rec, http.StatusOK)
	var n store.Node
	decode(t, e.do(http.MethodGet, path, e.user, nil).Body.Bytes(), &n)
	if !n.AllowDiskScan || n.DisplayName != "renamed" {
		t.Fatalf("node: %+v", n)
	}
	rec = e.do(http.MethodPut, path, e.user, []byte(`{"displayName":"renamed","kind":"ssh","allowDiskScan":false}`))
	wantCode(t, rec, http.StatusOK)
	decode(t, e.do(http.MethodGet, path, e.user, nil).Body.Bytes(), &n)
	if n.AllowDiskScan {
		t.Fatal("allowDiskScan is still on")
	}
}

func TestUpdateNodeKeepsDailyScan(t *testing.T) {
	e := newScanEnv(t)
	path := "/v1/nodes/" + e.on.String()
	wantCode(t, e.do(http.MethodPut, path+"/daily-scan", e.user, []byte(`{"on":true,"hour_utc":5}`)), http.StatusOK)
	check := func(step string) {
		t.Helper()
		var n store.Node
		decode(t, e.do(http.MethodGet, path, e.user, nil).Body.Bytes(), &n)
		if n.DailyScan == nil || n.DailyScan.On == nil || !*n.DailyScan.On || n.DailyScan.Hour() != 5 {
			t.Fatalf("%s: dailyScan = %+v", step, n.DailyScan)
		}
	}
	check("set")
	wantCode(t, e.do(http.MethodPut, path, e.user, []byte(`{"displayName":"on","kind":"ssh","allowDiskScan":true,"dailyScan":{"on":false,"hourUtc":7}}`)), http.StatusOK)
	check("body with dailyScan")
	wantCode(t, e.do(http.MethodPut, path, e.user, []byte(`{"displayName":"on","kind":"ssh","allowDiskScan":true}`)), http.StatusOK)
	check("body without dailyScan")
}

// fakeSampler acts as a sampler over real HTTP.
type fakeSampler struct {
	t     *testing.T
	base  string
	token string
}

func (s *fakeSampler) send(method, path string, body []byte, header ...string) *http.Response {
	s.t.Helper()
	req, err := http.NewRequest(method, s.base+path, bytes.NewReader(body))
	if err != nil {
		s.t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+s.token)
	req.Header.Set("Content-Type", "application/json")
	for i := 0; i+1 < len(header); i += 2 {
		req.Header.Set(header[i], header[i+1])
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		s.t.Fatal(err)
	}
	s.t.Cleanup(func() { _ = res.Body.Close() })
	return res
}

func (s *fakeSampler) claim() wire.DiskScanPayload {
	s.t.Helper()
	res := s.send(http.MethodGet, "/v1/control/next", nil)
	if res.StatusCode != http.StatusOK {
		s.t.Fatalf("claim: %d", res.StatusCode)
	}
	var msg wire.ControlNextResponse
	if err := json.NewDecoder(res.Body).Decode(&msg); err != nil || msg.Kind != store.ControlKindDiskScan {
		s.t.Fatalf("claim: %+v %v", msg, err)
	}
	var p wire.DiskScanPayload
	if err := json.Unmarshal(msg.Payload, &p); err != nil {
		s.t.Fatal(err)
	}
	return p
}

func (s *fakeSampler) post(job string, line string) bool {
	s.t.Helper()
	res := s.send(http.MethodPost, "/v1/disk-scans/"+job+"/progress", []byte(line))
	if res.StatusCode != http.StatusOK {
		s.t.Fatalf("progress: %d", res.StatusCode)
	}
	var r wire.DiskScanProgressResponse
	if err := json.NewDecoder(res.Body).Decode(&r); err != nil {
		s.t.Fatal(err)
	}
	return r.Cancel
}

func TestDiskScanEndToEnd(t *testing.T) {
	e := newScanEnv(t)
	ts := httptest.NewServer(e.srv.Handler())
	defer ts.Close()
	sampler := &fakeSampler{t: t, base: ts.URL, token: e.samplerOn}
	app := &fakeSampler{t: t, base: ts.URL, token: e.user}

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, strings.Replace(ts.URL, "http", "ws", 1)+"/v1/stream", &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": {"Bearer " + e.user}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer ws.CloseNow()
	// Wait until the hub has the client, then each update reaches it.
	if err := wsjson.Write(ctx, ws, wire.ClientMessage{Type: "ping"}); err != nil {
		t.Fatal(err)
	}
	var pong wire.WSMessage
	if err := wsjson.Read(ctx, ws, &pong); err != nil || pong.Type != "pong" {
		t.Fatalf("pong: %+v %v", pong, err)
	}
	nextState := func() string {
		t.Helper()
		var msg wire.WSMessage
		if err := wsjson.Read(ctx, ws, &msg); err != nil {
			t.Fatal(err)
		}
		if msg.Type != "disk_scan_updated" || msg.Job == nil || *msg.NodeID != e.on {
			t.Fatalf("frame: %+v", msg)
		}
		return msg.Job.State
	}

	t.Run("done", func(t *testing.T) {
		res := app.send(http.MethodPost, "/v1/nodes/"+e.on.String()+"/disk-scans", []byte(`{"root":"/"}`))
		if res.StatusCode != http.StatusAccepted {
			t.Fatalf("request: %d", res.StatusCode)
		}
		if s := nextState(); s != "queued" {
			t.Fatalf("state %s", s)
		}
		p := sampler.claim()
		if sampler.post(p.JobID, progressLine) {
			t.Fatal("cancel on first progress")
		}
		if s := nextState(); s != "running" {
			t.Fatalf("state %s", s)
		}
		res = sampler.send(http.MethodPut, "/v1/disk-scans/"+p.JobID+"/result", resultGzip(t), "Content-Encoding", "gzip")
		if res.StatusCode != http.StatusNoContent {
			t.Fatalf("result: %d", res.StatusCode)
		}
		if s := nextState(); s != "done" {
			t.Fatalf("state %s", s)
		}
		// The Go client asks for gzip and gunzips the body.
		res = app.send(http.MethodGet, "/v1/disk-scans/"+p.JobID+"/result", nil)
		if res.StatusCode != http.StatusOK || !res.Uncompressed {
			t.Fatalf("result get: %d, uncompressed=%v", res.StatusCode, res.Uncompressed)
		}
		var r schema.ScanResult
		if err := json.NewDecoder(res.Body).Decode(&r); err != nil {
			t.Fatal(err)
		}
		if r.T != "result" || r.Tree.B == 0 || len(r.Recs) == 0 {
			t.Fatalf("result: %+v", r)
		}
	})

	t.Run("cancel", func(t *testing.T) {
		res := app.send(http.MethodPost, "/v1/nodes/"+e.on.String()+"/disk-scans", nil)
		if res.StatusCode != http.StatusAccepted {
			t.Fatalf("request: %d", res.StatusCode)
		}
		nextState()
		p := sampler.claim()
		sampler.post(p.JobID, progressLine)
		nextState()
		res = app.send(http.MethodPost, "/v1/disk-scans/"+p.JobID+"/cancel", nil)
		var j wire.DiskScanJob
		if err := json.NewDecoder(res.Body).Decode(&j); err != nil || j.State != "running" || !j.CancelRequested {
			t.Fatalf("cancel: %+v %v", j, err)
		}
		if s := nextState(); s != "running" {
			t.Fatalf("state %s", s)
		}
		if !sampler.post(p.JobID, progressLine) {
			t.Fatal("no cancel for the sampler")
		}
		sampler.post(p.JobID, `{"t":"cancelled","v":1}`)
		if s := nextState(); s != "cancelled" {
			t.Fatalf("state %s", s)
		}
		// The sampler stops when it posts to a final job.
		if !sampler.post(p.JobID, progressLine) {
			t.Fatal("no cancel on a final job")
		}
	})
}

func TestUpdateNodeKeepsLongProcForOldClients(t *testing.T) {
	e := newScanEnv(t)
	path := "/v1/nodes/" + e.on.String()
	rec := e.do(http.MethodPut, path, e.user, []byte(`{"displayName":"on","kind":"ssh","customLongProc":{"cpuPct":90},"ignoredProcs":["node"]}`))
	wantCode(t, rec, http.StatusOK)
	wantCode(t, e.do(http.MethodPut, path, e.user, []byte(`{"displayName":"renamed","kind":"ssh"}`)), http.StatusOK)
	var n store.Node
	decode(t, e.do(http.MethodGet, path, e.user, nil).Body.Bytes(), &n)
	if n.CustomLongProc == nil || n.CustomLongProc.CPUPct != 90 || len(n.IgnoredProcs) != 1 {
		t.Fatalf("an old client cleared the long-process fields: %+v", n)
	}
	wantCode(t, e.do(http.MethodPut, path, e.user, []byte(`{"displayName":"renamed","kind":"ssh","ignoredProcs":[]}`)), http.StatusOK)
	n = store.Node{}
	decode(t, e.do(http.MethodGet, path, e.user, nil).Body.Bytes(), &n)
	if n.CustomLongProc != nil || len(n.IgnoredProcs) != 0 {
		t.Fatalf("a new client cannot clear the fields: %+v", n)
	}
}

func TestPutSettingsKeepsLongProcForOldClients(t *testing.T) {
	e := newScanEnv(t)
	cfg := store.DefaultServerSettings()
	cfg.LongProc.Ignore = []string{"postgres"}
	body, _ := json.Marshal(cfg)
	wantCode(t, e.do(http.MethodPut, "/v1/settings", e.user, body), http.StatusOK)
	wantCode(t, e.do(http.MethodPut, "/v1/settings", e.user, []byte(`{"notifyWarn":false}`)), http.StatusOK)
	var got store.ServerSettings
	decode(t, e.do(http.MethodGet, "/v1/settings", e.user, nil).Body.Bytes(), &got)
	if got.NotifyWarn || len(got.LongProc.Ignore) != 1 {
		t.Fatalf("settings: %+v", got)
	}
}
