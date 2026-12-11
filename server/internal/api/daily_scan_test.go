package api

import (
	"context"
	"net/http"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// diskReader gives the same disk points for each node. The other methods
// of query.Reader panic.
type diskReader struct {
	query.Reader
	points []clickhouse.DiskPoint
}

func (r *diskReader) DiskHistory(context.Context, clickhouse.RangeQuery) ([]clickhouse.DiskPoint, time.Duration, error) {
	return r.points, time.Minute, nil
}

// fullDisk makes the disks of all nodes 90 % used.
func (e *scanEnv) fullDisk() {
	now := time.Now().UTC()
	e.srv.query = query.NewService(&diskReader{points: []clickhouse.DiskPoint{
		{Mount: "/", TS: now.Add(-time.Hour), Used: 90e9, Total: 100e9},
		{Mount: "/", TS: now, Used: 90e9, Total: 100e9},
	}}, e.st, nil, nil)
}

func (e *scanEnv) dailyState(node uuid.UUID) wire.DailyScan {
	e.t.Helper()
	rec := e.do(http.MethodGet, "/v1/nodes/"+node.String()+"/daily-scan", e.user, nil)
	wantCode(e.t, rec, http.StatusOK)
	var st wire.DailyScan
	decode(e.t, rec.Body.Bytes(), &st)
	return st
}

func TestDailyScanEndpoints(t *testing.T) {
	e := newScanEnv(t)
	e.fullDisk()
	base := "/v1/nodes/" + e.on.String() + "/daily-scan"

	st := e.dailyState(e.on)
	if st.On || st.Effective || !st.PlanOK || !st.ScansAllowed || st.Incremental || st.HourUTC != 3 || st.Setting != nil || st.Next != nil {
		t.Fatalf("state = %+v", st)
	}
	if st.Hint == nil || st.Hint.Mount != "/" || st.Hint.Reasons[0] != "disk_full" {
		t.Fatalf("hint = %+v", st.Hint)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/nodes/x/daily-scan", e.user, nil), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodGet, "/v1/nodes/"+uuid.NewString()+"/daily-scan", e.user, nil), http.StatusNotFound)

	wantCode(t, e.do(http.MethodPut, base, e.user, []byte(`{"hour_utc":24}`)), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodPut, "/v1/nodes/"+e.off.String()+"/daily-scan", e.user, []byte(`{"on":true}`)), http.StatusConflict)

	rec := e.do(http.MethodPut, base, e.user, []byte(`{"on":true,"hour_utc":1}`))
	wantCode(t, rec, http.StatusOK)
	st = wire.DailyScan{}
	decode(t, rec.Body.Bytes(), &st)
	if !st.Effective || st.Setting == nil || !*st.Setting || st.HourUTC != 1 || st.Next == nil || st.Hint != nil {
		t.Fatalf("on: %+v", st)
	}
	// Null follows the org again. The hour stays.
	rec = e.do(http.MethodPut, base, e.user, []byte(`{"on":null}`))
	wantCode(t, rec, http.StatusOK)
	st = wire.DailyScan{}
	decode(t, rec.Body.Bytes(), &st)
	if st.On || st.Setting != nil || st.HourUTC != 1 {
		t.Fatalf("null: %+v", st)
	}

	wantCode(t, e.do(http.MethodPost, base+"/hint", e.user, []byte(`{"action":"soon"}`)), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodPost, base+"/hint", e.user, []byte(`{"action":"later"}`)), http.StatusNoContent)
	if st := e.dailyState(e.on); st.Hint != nil {
		t.Fatalf("hint after later: %+v", st.Hint)
	}
	n, err := e.st.GetNode(context.Background(), store.ZeroOrg, e.on)
	if err != nil || n.DailyScan.HintUntil == nil || time.Until(*n.DailyScan.HintUntil) < 29*24*time.Hour {
		t.Fatalf("hintUntil = %+v, %v", n.DailyScan, err)
	}

	off := "/v1/nodes/" + e.off.String() + "/daily-scan"
	if st := e.dailyState(e.off); st.Hint == nil || st.ScansAllowed {
		t.Fatalf("off node: %+v", st)
	}
	wantCode(t, e.do(http.MethodPost, off+"/hint", e.user, []byte(`{"action":"never"}`)), http.StatusNoContent)
	if st := e.dailyState(e.off); st.Hint != nil {
		t.Fatalf("hint after never: %+v", st.Hint)
	}
	if n, _ := e.st.GetNode(context.Background(), store.ZeroOrg, e.off); !n.DailyScan.HintNever {
		t.Fatalf("hintNever = %+v", n.DailyScan)
	}
}

func TestDailyScanFreePlan(t *testing.T) {
	e := newGatedScanEnv(t, planGate(false), samplerVersions(true))
	e.fullDisk()
	rec := e.do(http.MethodPut, "/v1/nodes/"+e.on.String()+"/daily-scan", e.user, []byte(`{"on":true}`))
	wantCode(t, rec, http.StatusPaymentRequired)
	var env wire.APIErrorEnvelope
	decode(t, rec.Body.Bytes(), &env)
	if env.Error.Code != "plan_limit" || env.Error.Message != "daily scans need a paid plan" {
		t.Fatalf("error = %s", rec.Body)
	}
	// The rule is on with a new sampler, but the plan stops it. The card shows.
	st := e.dailyState(e.on)
	if !st.On || st.Effective || st.PlanOK || !st.Incremental || st.Hint == nil {
		t.Fatalf("state = %+v", st)
	}
	// Off needs no plan.
	wantCode(t, e.do(http.MethodPut, "/v1/nodes/"+e.on.String()+"/daily-scan", e.user, []byte(`{"on":false}`)), http.StatusOK)
}

func TestDailyScanOffServer(t *testing.T) {
	e := &scanEnv{testEnv: newTestEnv(t)}
	e.serve(Deps{})
	tok := e.issue(store.ZeroOrg, store.TokenKindUser, nil)
	wantCode(t, e.do(http.MethodGet, "/v1/nodes/"+uuid.NewString()+"/daily-scan", tok, nil), http.StatusServiceUnavailable)
}
