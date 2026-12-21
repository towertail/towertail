package api

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/config"
	"github.com/towertail/towertail/server/internal/hub"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

func TestReadAllows(t *testing.T) {
	for _, tc := range []struct {
		values []string
		want   []string
	}{
		{nil, nil},
		{[]string{""}, []string{}},
		{[]string{"control"}, []string{"control"}},
		{[]string{" control , disk_scan,,control"}, []string{"control", "disk_scan"}},
		{[]string{"control", "cleanup"}, []string{"control", "cleanup"}},
	} {
		h := http.Header{}
		for _, v := range tc.values {
			h.Add(schema.AllowHeader, v)
		}
		got := readAllows(h)
		if (got == nil) != (tc.want == nil) || !slices.Equal(got, tc.want) {
			t.Errorf("%q: got %#v, want %#v", tc.values, got, tc.want)
		}
	}
}

// nodeAllows gives the samplerAllows of the node JSON. ok is false when
// the key is absent.
func nodeAllows(t *testing.T, body []byte) (allows []string, ok bool) {
	t.Helper()
	var m map[string]json.RawMessage
	decode(t, body, &m)
	raw, ok := m["samplerAllows"]
	if !ok {
		return nil, false
	}
	decode(t, raw, &allows)
	return allows, true
}

func (e *testEnv) wantNodeAllows(token string, node uuid.UUID, want []string) {
	e.t.Helper()
	rec := e.do(http.MethodGet, "/v1/nodes/"+node.String(), token, nil)
	wantCode(e.t, rec, http.StatusOK)
	got, ok := nodeAllows(e.t, rec.Body.Bytes())
	if ok != (want != nil) || !slices.Equal(got, want) {
		e.t.Fatalf("get: samplerAllows = %#v (present %v), want %#v", got, ok, want)
	}
	rec = e.do(http.MethodGet, "/v1/nodes", token, nil)
	wantCode(e.t, rec, http.StatusOK)
	var list []json.RawMessage
	decode(e.t, rec.Body.Bytes(), &list)
	for _, raw := range list {
		var n struct{ ID uuid.UUID }
		decode(e.t, raw, &n)
		if n.ID != node {
			continue
		}
		got, ok := nodeAllows(e.t, raw)
		if ok != (want != nil) || !slices.Equal(got, want) {
			e.t.Fatalf("list: samplerAllows = %#v (present %v), want %#v", got, ok, want)
		}
		return
	}
	e.t.Fatalf("node %s not in the list", node)
}

func TestIngestKeepsSamplerAllows(t *testing.T) {
	e := &ingestEnv{newTestEnv(t)}
	e.serve(Deps{
		Config: &config.Config{Ingest: config.IngestConfig{MaxBodyBytes: 1 << 20}},
		Hub:    hub.New(slog.New(slog.DiscardHandler), hub.Options{}),
	})
	n, tok := e.node(nil)
	user := e.issue(store.ZeroOrg, store.TokenKindUser, nil)
	body := []byte(sampleLine + "\n")

	wantCode(t, e.post(tok, body), http.StatusAccepted)
	e.wantNodeAllows(user, n.ID, nil)

	wantCode(t, e.post(tok, body, schema.AllowHeader, "control,disk_scan"), http.StatusAccepted)
	e.wantNodeAllows(user, n.ID, []string{"control", "disk_scan"})

	wantCode(t, e.post(tok, body, schema.AllowHeader, ""), http.StatusAccepted)
	e.wantNodeAllows(user, n.ID, []string{})

	// An old sampler sends no header: unknown again.
	wantCode(t, e.post(tok, body), http.StatusAccepted)
	e.wantNodeAllows(user, n.ID, nil)
}

// next polls control/next for the node with the allow header. A nil
// allows sends no header.
func (e *scanEnv) next(token string, allows *string) *httptest.ResponseRecorder {
	e.t.Helper()
	if allows == nil {
		return e.do(http.MethodGet, "/v1/control/next", token, nil)
	}
	return e.do(http.MethodGet, "/v1/control/next", token, nil, schema.AllowHeader, *allows)
}

func wantErrorCode(t *testing.T, rec *httptest.ResponseRecorder, status int, code string) wire.APIError {
	t.Helper()
	wantCode(t, rec, status)
	var env wire.APIErrorEnvelope
	decode(t, rec.Body.Bytes(), &env)
	if env.Error.Code != code {
		t.Fatalf("code = %q, body %s", env.Error.Code, rec.Body)
	}
	return env.Error
}

func TestSamplerAllowsGateOrders(t *testing.T) {
	e := newScanEnv(t)
	kill := "/v1/nodes/" + e.on.String() + "/kill-process?pid=42"
	scanPath := "/v1/nodes/" + e.on.String() + "/disk-scans"
	daily := "/v1/nodes/" + e.on.String() + "/daily-scan"
	none, all := "", "control,disk_scan"

	// Unknown keeps the old behavior.
	wantCode(t, e.next(e.samplerOn, nil), http.StatusNoContent)
	e.wantNodeAllows(e.user, e.on, nil)
	wantCode(t, e.do(http.MethodPost, kill, e.user, nil), http.StatusAccepted)
	wantCode(t, e.next(e.samplerOn, nil), http.StatusOK)

	// The sampler accepts no orders.
	wantCode(t, e.next(e.samplerOn, &none), http.StatusNoContent)
	e.wantNodeAllows(e.user, e.on, []string{})
	apiErr := wantErrorCode(t, e.do(http.MethodPost, kill, e.user, nil), http.StatusConflict, "sampler_control_off")
	if apiErr.Message != "The sampler of on does not accept stop orders. Run towertail-sampler start --allow-control on the host." {
		t.Fatalf("message = %q", apiErr.Message)
	}
	wantCode(t, e.next(e.samplerOn, &none), http.StatusNoContent) // not queued
	apiErr = wantErrorCode(t, e.do(http.MethodPost, scanPath, e.user, []byte(`{"root":"/"}`)), http.StatusConflict, "sampler_scan_off")
	if apiErr.Message != "The sampler of on does not accept disk scans. Run towertail-sampler start --allow-disk-scan on the host." {
		t.Fatalf("message = %q", apiErr.Message)
	}
	wantErrorCode(t, e.do(http.MethodPut, daily, e.user, []byte(`{"on":true}`)), http.StatusConflict, "sampler_scan_off")
	wantCode(t, e.do(http.MethodPut, daily, e.user, []byte(`{"on":false}`)), http.StatusOK)

	// The sampler accepts both.
	wantCode(t, e.next(e.samplerOn, &all), http.StatusNoContent)
	e.wantNodeAllows(e.user, e.on, []string{"control", "disk_scan"})
	wantCode(t, e.do(http.MethodPost, kill, e.user, nil), http.StatusAccepted)
	wantCode(t, e.next(e.samplerOn, &all), http.StatusOK)
	wantCode(t, e.do(http.MethodPut, daily, e.user, []byte(`{"on":true}`)), http.StatusOK)
	e.request(e.on)
}

func TestStreamNodeUpdatedOnAllowsChange(t *testing.T) {
	e := newStreamEnv(t)
	ws, ctx := e.dial("?lease=1")
	if m := readFrame(t, ctx, ws); m.Type != "hello" {
		t.Fatalf("frame: %+v", m)
	}
	req, err := http.NewRequest(http.MethodGet, e.ts.URL+"/v1/control/next", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+e.sampler)
	req.Header.Set(schema.AllowHeader, "disk_scan")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_ = res.Body.Close()
	m := readFrame(t, ctx, ws)
	if m.Type != "node_updated" {
		t.Fatalf("frame: %+v", m)
	}
	if got, ok := nodeAllows(t, m.Node); !ok || !slices.Equal(got, []string{"disk_scan"}) {
		t.Fatalf("node = %s", m.Node)
	}
}

func TestWriterStartDiskScanSamplerOff(t *testing.T) {
	fs := &fakeWriterScans{}
	w, n := newScanWriter(true, fs)
	in := json.RawMessage(`{"host":"web-1"}`)
	ctx := context.Background()

	w.allows = func(_, id uuid.UUID) []string {
		if id != n.ID {
			t.Fatalf("node = %s", id)
		}
		return []string{schema.AllowControl}
	}
	_, err := w.Plan(ctx, testActor, "start_disk_scan", in)
	var ce *codedError
	if !errors.As(err, &ce) || ce.Status != http.StatusConflict || ce.Code != "sampler_scan_off" {
		t.Fatalf("plan: %v", err)
	}

	// Unknown passes.
	w.allows = func(uuid.UUID, uuid.UUID) []string { return nil }
	if _, err := w.Plan(ctx, testActor, "start_disk_scan", in); err != nil {
		t.Fatalf("plan with unknown: %v", err)
	}
}
