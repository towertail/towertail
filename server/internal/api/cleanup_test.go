package api

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/config"
	"github.com/towertail/towertail/server/internal/cleanup"
	"github.com/towertail/towertail/server/internal/hub"
	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

type cleanupEnv struct {
	*testEnv
	node                   uuid.UUID
	job                    uuid.UUID
	viewer, member, apiKey string
	admin, sampler         string
	adminID                uuid.UUID
	orders                 *cleanup.Orders
}

func newCleanupEnv(t *testing.T, gate scan.PlanGate) *cleanupEnv {
	t.Helper()
	e := &cleanupEnv{testEnv: newTestEnv(t), node: uuid.New()}
	scanStore, err := scan.NewStore(e.st.DB())
	if err != nil {
		t.Fatal(err)
	}
	planStore, err := cleanup.NewStore(e.st.DB())
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.DiscardHandler)
	h := hub.New(log, hub.Options{})
	scans := scan.NewManager(scanStore, e.st, h, gate, nil, log, nil)
	viewer, member := uuid.New(), uuid.New()
	e.adminID = uuid.New()
	plans := cleanup.NewManager(planStore, scans, scans, h, log, nil)
	plans.UsePolicies(planStore)
	e.orders = cleanup.NewOrders(planStore, plans, e.st, e.st, scans, h, config.CleanupConfig{RPID: "towertail.com", Origins: []string{"https://app.towertail.com"}}, log, nil)
	e.serve(Deps{
		Log: log, Hub: h, Scans: scans, Cleanup: plans, CleanupOrders: e.orders,
		Roles: mapRoles{viewer: store.RoleViewer, member: store.RoleMember, e.adminID: store.RoleAdmin},
	})
	ctx := context.Background()
	if err := e.st.PutNode(ctx, store.ZeroOrg, store.Node{ID: e.node, DisplayName: "web", Kind: "ssh", MachineID: "m-1", AllowCleanup: true}); err != nil {
		t.Fatal(err)
	}
	res := schema.ScanResult{T: schema.ScanLineResult, V: 1, Root: "/", Recs: []schema.ScanRec{
		{ID: "xcode", Group: "safe", Label: "Xcode", Bytes: 100, Items: []schema.CleanupItem{
			{ID: "xcode/1", Action: schema.ActionDeleteTree, Path: "/Users/dev/x", Bytes: 100, FP: schema.Fingerprint{Dev: 1, Ino: 2, Kind: "dir", Mtime: 3}},
		}},
		{ID: "dl", Group: "review", Label: "Downloads", Bytes: 50, Items: []schema.CleanupItem{
			{ID: "dl/1", Action: schema.ActionDeleteGlob, Path: "/Users/dev/Downloads", Glob: "*.dmg", Bytes: 50},
		}},
	}}
	data, _ := json.Marshal(res)
	fin := time.Now().UTC()
	j, err := scanStore.Create(ctx, scan.Job{ID: uuid.New(), OrgID: store.ZeroOrg, NodeID: e.node, State: scan.StateDone, Root: "/", CreatedTS: fin, FinishedTS: &fin})
	if err != nil {
		t.Fatal(err)
	}
	gz := gzipBytes(data)
	if _, err := scanStore.SaveResult(ctx, j.ID, gz, func(j *scan.Job) error { j.ResultBytes = int64(len(gz)); return nil }); err != nil {
		t.Fatal(err)
	}
	e.job = j.ID
	user := func(u uuid.UUID) string {
		raw, _, err := e.issuer.Issue(ctx, store.ZeroOrg, store.TokenKindUser, "test", nil, &u)
		if err != nil {
			t.Fatal(err)
		}
		return raw
	}
	e.viewer, e.member, e.admin = user(viewer), user(member), user(e.adminID)
	e.sampler = e.issue(store.ZeroOrg, store.TokenKindSampler, &e.node)
	e.apiKey = e.issue(store.ZeroOrg, store.TokenKindAPI, nil)
	return e
}

func (e *cleanupEnv) path(p string) string {
	return "/v1/nodes/" + e.node.String() + "/cleanup-plans" + p
}

func TestCleanupRoutes(t *testing.T) {
	e := newCleanupEnv(t, nil)

	rec := e.do(http.MethodPost, e.path("/draft"), e.viewer, []byte(`{"review":true}`))
	wantCode(t, rec, http.StatusOK)
	var draft wire.CleanupPlan
	decode(t, rec.Body.Bytes(), &draft)
	if draft.State != "draft" || draft.ID != uuid.Nil || draft.JobID != e.job || len(draft.Items) != 2 || draft.TotalBytes != 150 || len(draft.Digest) != 64 {
		t.Fatalf("draft = %+v", draft)
	}
	rec = e.do(http.MethodPost, e.path("/draft"), e.apiKey, nil)
	wantCode(t, rec, http.StatusOK)

	body := []byte(`{"item_ids":["xcode/1"],"digest":"` + draft.Digest + `"}`)
	wantCode(t, e.do(http.MethodPost, e.path(""), e.viewer, body), http.StatusForbidden)
	rec = e.do(http.MethodPost, e.path(""), e.member, body)
	wantCode(t, rec, http.StatusConflict)

	rec = e.do(http.MethodPost, e.path("/draft"), e.viewer, []byte(`{"item_ids":["xcode/1"]}`))
	decode(t, rec.Body.Bytes(), &draft)
	body = []byte(`{"item_ids":["xcode/1"],"digest":"` + draft.Digest + `","note":"full","client":"web"}`)
	rec = e.do(http.MethodPost, e.path(""), e.member, body)
	wantCode(t, rec, http.StatusCreated)
	var reply wire.CleanupPlanReply
	decode(t, rec.Body.Bytes(), &reply)
	p := reply.Plan
	if reply.Same || p.State != "pending" || p.Source != "user" || p.Client != "web" || p.Note != "full" || len(p.Items) != 1 || p.ExpiresTS.Sub(p.CreatedTS) != cleanup.PlanTTL {
		t.Fatalf("reply = %+v", reply)
	}
	rec = e.do(http.MethodPost, e.path(""), e.member, body)
	wantCode(t, rec, http.StatusOK)
	decode(t, rec.Body.Bytes(), &reply)
	if !reply.Same || reply.Plan.ID != p.ID {
		t.Fatalf("same = %+v", reply)
	}

	rec = e.do(http.MethodGet, e.path(""), e.viewer, nil)
	wantCode(t, rec, http.StatusOK)
	var list wire.CleanupPlanList
	decode(t, rec.Body.Bytes(), &list)
	if len(list.Plans) != 1 || list.Plans[0].ID != p.ID {
		t.Fatalf("list = %+v", list)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/cleanup-plans/"+p.ID.String(), e.viewer, nil), http.StatusOK)
	wantCode(t, e.do(http.MethodGet, "/v1/cleanup-plans/"+uuid.NewString(), e.viewer, nil), http.StatusNotFound)

	wantCode(t, e.do(http.MethodPost, "/v1/cleanup-plans/"+p.ID.String()+"/dismiss", e.viewer, nil), http.StatusForbidden)
	rec = e.do(http.MethodPost, "/v1/cleanup-plans/"+p.ID.String()+"/dismiss", e.member, nil)
	wantCode(t, rec, http.StatusOK)
	var d wire.CleanupPlan
	decode(t, rec.Body.Bytes(), &d)
	if d.State != "dismissed" || d.DismissedBy == nil {
		t.Fatalf("dismissed = %+v", d)
	}
	wantCode(t, e.do(http.MethodPost, "/v1/cleanup-plans/"+p.ID.String()+"/dismiss", e.member, nil), http.StatusConflict)
	wantCode(t, e.do(http.MethodPost, e.path("/draft"), e.viewer, []byte(`{"rec_ids":["nope"]}`)), http.StatusBadRequest)
}

func TestCleanupRoutesPlanLimit(t *testing.T) {
	e := newCleanupEnv(t, planGate(false))
	rec := e.do(http.MethodGet, e.path(""), e.viewer, nil)
	wantCode(t, rec, http.StatusPaymentRequired)
	var env wire.APIErrorEnvelope
	decode(t, rec.Body.Bytes(), &env)
	if env.Error.Code != "plan_limit" {
		t.Fatalf("error = %+v", env.Error)
	}
	wantCode(t, e.do(http.MethodPost, e.path(""), e.member, nil), http.StatusPaymentRequired)
}

func TestCleanupRoutesOff(t *testing.T) {
	e := newScanEnv(t)
	wantCode(t, e.do(http.MethodGet, "/v1/nodes/"+e.on.String()+"/cleanup-plans", e.user, nil), http.StatusServiceUnavailable)
}
