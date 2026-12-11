package api

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"testing"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/cleanup/cleanuptest"
	"github.com/towertail/sampler/pkg/schema"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/config"
	"github.com/towertail/towertail/server/internal/cleanup"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

const testOrigin = "https://app.towertail.com"

var b64 = base64.RawURLEncoding.EncodeToString

func jsonBody(t *testing.T, v any) []byte {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// registerApprover registers the key of a through the routes.
func (e *cleanupEnv) registerApprover(t *testing.T, a *cleanuptest.Authenticator) wire.ApproverOut {
	t.Helper()
	rec := e.do(http.MethodPost, "/v1/cleanup/approvers/options", e.admin, nil)
	wantCode(t, rec, http.StatusOK)
	var opts wire.PasskeyCreationOptions
	decode(t, rec.Body.Bytes(), &opts)
	cd := jsonBody(t, map[string]any{"type": "webauthn.create", "challenge": opts.Challenge, "origin": testOrigin})
	rec = e.do(http.MethodPost, "/v1/cleanup/approvers", e.admin, jsonBody(t, wire.ApproverRegistration{
		Name: "laptop", CredentialID: a.CredentialID(), PublicKey: b64(a.SPKI()), ClientDataJSON: b64(cd),
	}))
	wantCode(t, rec, http.StatusCreated)
	var out wire.ApproverOut
	decode(t, rec.Body.Bytes(), &out)
	return out
}

func (e *cleanupEnv) putPolicy(t *testing.T, fingerprints ...string) {
	t.Helper()
	r := schema.CleanupPolicyReport{V: 1, Enabled: true, OS: "darwin", Allow: []string{"/Users/dev"}, Actions: []string{schema.ActionDeleteTree}, MaxBytesPerOrder: 1 << 30, MinApprovers: 1}
	for _, f := range fingerprints {
		r.Approvers = append(r.Approvers, schema.CleanupApproverInfo{Name: "laptop", Fingerprint: f})
	}
	wantCode(t, e.do(http.MethodPut, "/v1/sampler/cleanup-policy", e.sampler, gzipBytes(jsonBody(t, r)), "Content-Encoding", "gzip"), http.StatusNoContent)
}

func (e *cleanupEnv) pendingPlan(t *testing.T) wire.CleanupPlan {
	t.Helper()
	rec := e.do(http.MethodPost, e.path(""), e.member, []byte(`{"item_ids":["xcode/1"]}`))
	wantCode(t, rec, http.StatusCreated)
	var reply wire.CleanupPlanReply
	decode(t, rec.Body.Bytes(), &reply)
	return reply.Plan
}

func TestCleanupOrderFlow(t *testing.T) {
	e := newCleanupEnv(t, nil)
	a := cleanuptest.New("towertail.com", testOrigin)
	key := e.registerApprover(t, a)
	if key.Fingerprint != digest.Fingerprint(a.SPKI()) {
		t.Fatalf("approver = %+v", key)
	}
	rec := e.do(http.MethodGet, "/v1/cleanup/approvers", e.admin, nil)
	wantCode(t, rec, http.StatusOK)
	var list wire.ApproverList
	decode(t, rec.Body.Bytes(), &list)
	if len(list.Approvers) != 1 || list.Approvers[0].ID != key.ID {
		t.Fatalf("list = %+v", list)
	}

	// Pairing: the sampler opens it, the admin completes it, the sampler gets the key.
	rec = e.do(http.MethodPost, "/v1/sampler/cleanup-trust", e.sampler, []byte(`{"name":"web","machine_id":"m-1"}`))
	wantCode(t, rec, http.StatusCreated)
	var start schema.CleanupTrustStartResponse
	decode(t, rec.Body.Bytes(), &start)
	rec = e.do(http.MethodGet, "/v1/cleanup/pairings/"+start.Code, e.admin, nil)
	wantCode(t, rec, http.StatusOK)
	var pairing wire.CleanupPairing
	decode(t, rec.Body.Bytes(), &pairing)
	if pairing.ID.String() != start.PairingID || pairing.NodeID != e.node || pairing.HostName != "web" || pairing.State != "waiting" {
		t.Fatalf("pairing = %+v", pairing)
	}
	rec = e.do(http.MethodPost, "/v1/cleanup/pairings/"+start.Code+"/options", e.admin, nil)
	wantCode(t, rec, http.StatusOK)
	var popts wire.PasskeyRequestOptions
	decode(t, rec.Body.Bytes(), &popts)
	// The client computes the challenge itself.
	ch := cleanup.TrustChallenge(pairing.ID, pairing.NodeID)
	if popts.Challenge != b64(ch[:]) || len(popts.AllowCredentials) != 1 || popts.AllowCredentials[0] != a.CredentialID() {
		t.Fatalf("options = %+v", popts)
	}
	rec = e.do(http.MethodPost, "/v1/cleanup/pairings/"+start.Code, e.admin, jsonBody(t, a.Sign(ch[:])))
	wantCode(t, rec, http.StatusOK)
	rec = e.do(http.MethodGet, "/v1/sampler/cleanup-trust/"+start.PairingID, e.sampler, nil)
	wantCode(t, rec, http.StatusOK)
	var poll schema.CleanupTrustPoll
	decode(t, rec.Body.Bytes(), &poll)
	if poll.State != "ready" || poll.Key == nil || poll.Key.NodeID != e.node.String() {
		t.Fatalf("poll = %+v", poll)
	}
	spki, _ := base64.StdEncoding.DecodeString(poll.Key.PublicKey)
	credID, _ := base64.RawURLEncoding.DecodeString(poll.Key.CredentialID)
	hostKey, err := digest.ParseKey(poll.Key.Name, credID, spki, poll.Key.RPID, poll.Key.Origins)
	if err != nil {
		t.Fatal(err)
	}

	// The host pins the key and reports its policy.
	e.putPolicy(t, hostKey.Fingerprint)
	rec = e.do(http.MethodGet, "/v1/nodes/"+e.node.String()+"/cleanup-policy", e.viewer, nil)
	wantCode(t, rec, http.StatusOK)
	var pol wire.CleanupPolicy
	decode(t, rec.Body.Bytes(), &pol)
	if !pol.Reported || !pol.AllowCleanup || pol.Policy == nil || !pol.Policy.Enabled {
		t.Fatalf("policy = %+v", pol)
	}

	plan := e.pendingPlan(t)
	rec = e.do(http.MethodPost, "/v1/cleanup-plans/"+plan.ID.String()+"/orders", e.admin, []byte(`{"item_ids":["xcode/1"]}`))
	wantCode(t, rec, http.StatusCreated)
	var reply wire.CleanupOrderReply
	decode(t, rec.Body.Bytes(), &reply)
	h := digest.OrderHash(reply.Order.Order)
	if reply.Options.Challenge != b64(h[:]) || reply.Order.State != "awaiting_signature" || len(reply.Order.Order.Items) != 1 {
		t.Fatalf("reply = %+v", reply)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/control/next", e.sampler, nil), http.StatusNoContent)
	rec = e.do(http.MethodPost, "/v1/cleanup-orders/"+reply.Order.ID.String()+"/approve", e.admin, jsonBody(t, a.Sign(h[:])))
	wantCode(t, rec, http.StatusOK)
	var ord wire.CleanupOrder
	decode(t, rec.Body.Bytes(), &ord)
	if ord.State != "approved" || len(ord.Approvals) != 1 {
		t.Fatalf("order = %+v", ord)
	}

	rec = e.do(http.MethodGet, "/v1/control/next", e.sampler, nil)
	wantCode(t, rec, http.StatusOK)
	var msg wire.ControlNextResponse
	decode(t, rec.Body.Bytes(), &msg)
	var payload schema.DiskCleanupPayload
	if err := json.Unmarshal(msg.Payload, &payload); err != nil || msg.Kind != schema.ControlKindDiskCleanup {
		t.Fatalf("message = %+v, %v", msg, err)
	}
	if _, err := digest.VerifyOrder(payload.Order, payload.Approvals, []digest.Key{hostKey}, 1); err != nil {
		t.Fatalf("the host refuses the order: %v", err)
	}

	report := schema.CleanupReport{V: 1, OrderID: ord.ID.String(), State: "done", Approvers: []string{hostKey.Fingerprint},
		Items: []schema.CleanupItemResult{{ID: "xcode/1", State: "deleted", FreedBytes: 100}}, FreedBytes: 100}
	path := "/v1/cleanup-orders/" + ord.ID.String() + "/report"
	other := uuid.New()
	wantCode(t, e.do(http.MethodPut, path, e.issue(store.ZeroOrg, store.TokenKindSampler, &other), gzipBytes(jsonBody(t, report)), "Content-Encoding", "gzip"), http.StatusNotFound)
	wantCode(t, e.do(http.MethodPut, path, e.sampler, gzipBytes(jsonBody(t, report)), "Content-Encoding", "gzip"), http.StatusNoContent)
	rec = e.do(http.MethodGet, "/v1/cleanup-orders/"+ord.ID.String(), e.viewer, nil)
	wantCode(t, rec, http.StatusOK)
	decode(t, rec.Body.Bytes(), &ord)
	if ord.State != "done" || ord.Report == nil || ord.Report.FreedBytes != 100 {
		t.Fatalf("order = %+v", ord)
	}
	rec = e.do(http.MethodGet, "/v1/cleanup-plans/"+plan.ID.String(), e.viewer, nil)
	var done wire.CleanupPlan
	decode(t, rec.Body.Bytes(), &done)
	if done.State != "done" || done.OrderID == nil || *done.OrderID != ord.ID {
		t.Fatalf("plan = %+v", done)
	}
}

func TestCleanupOrderRoutesRoles(t *testing.T) {
	e := newCleanupEnv(t, nil)
	a := cleanuptest.New("towertail.com", testOrigin)
	key := e.registerApprover(t, a)
	e.putPolicy(t, key.Fingerprint)
	plan := e.pendingPlan(t)
	create := "/v1/cleanup-plans/" + plan.ID.String() + "/orders"
	body := []byte(`{"item_ids":["xcode/1"]}`)
	wantCode(t, e.do(http.MethodPost, create, e.member, body), http.StatusForbidden)
	wantCode(t, e.do(http.MethodPost, create, e.viewer, body), http.StatusForbidden)
	rec := e.do(http.MethodPost, create, e.admin, body)
	wantCode(t, rec, http.StatusCreated)
	var reply wire.CleanupOrderReply
	decode(t, rec.Body.Bytes(), &reply)
	approve := "/v1/cleanup-orders/" + reply.Order.ID.String() + "/approve"
	sig := jsonBody(t, a.Sign(digestOf(reply.Order.Order)))

	oauth := e.issue(store.ZeroOrg, store.TokenKindOAuth, nil)
	bootstrap := e.issue(store.ZeroOrg, store.TokenKindAdmin, nil)
	for name, tok := range map[string]string{"member": e.member, "viewer": e.viewer, "api key": e.apiKey, "oauth": oauth, "sampler": e.sampler, "bootstrap": bootstrap} {
		for _, r := range []struct{ method, path string }{
			{http.MethodPost, approve}, {http.MethodPost, create},
			{http.MethodPost, "/v1/cleanup/approvers/options"}, {http.MethodPost, "/v1/cleanup/approvers"},
			{http.MethodGet, "/v1/cleanup/pairings/ABCDEF"}, {http.MethodPost, "/v1/cleanup/pairings/ABCDEF"},
		} {
			rec := e.do(r.method, r.path, tok, sig)
			if rec.Code != http.StatusUnauthorized && rec.Code != http.StatusForbidden {
				t.Errorf("%s %s %s: %d", name, r.method, r.path, rec.Code)
			}
		}
	}
	// A viewer reads the order and the policy.
	wantCode(t, e.do(http.MethodGet, "/v1/cleanup-orders/"+reply.Order.ID.String(), e.viewer, nil), http.StatusOK)
	wantCode(t, e.do(http.MethodGet, "/v1/nodes/"+e.node.String()+"/cleanup-policy", e.viewer, nil), http.StatusOK)
	// A server value as the challenge is refused.
	wantCode(t, e.do(http.MethodPost, approve, e.admin, jsonBody(t, a.Sign([]byte("server value")))), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodPost, approve, e.admin, sig), http.StatusOK)
	wantCode(t, e.do(http.MethodPost, approve, e.admin, sig), http.StatusConflict)
}

func digestOf(o schema.CleanupOrder) []byte {
	h := digest.OrderHash(o)
	return h[:]
}

func TestSamplerCleanupRoutes(t *testing.T) {
	e := newCleanupEnv(t, nil)
	r := []byte(`{"v":1,"enabled":true,"os":"linux","allow":[],"actions":[],"approvers":[]}`)
	if rec := e.do(http.MethodPut, "/v1/sampler/cleanup-policy", e.member, r); rec.Code != http.StatusUnauthorized && rec.Code != http.StatusForbidden {
		t.Fatalf("user token: %d", rec.Code)
	}
	wantCode(t, e.do(http.MethodPut, "/v1/sampler/cleanup-policy", e.sampler, r), http.StatusNoContent)
	wantCode(t, e.do(http.MethodPut, "/v1/sampler/cleanup-policy", e.sampler, []byte(`{"v":2}`)), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodPost, "/v1/sampler/cleanup-trust", e.sampler, []byte(`{"name":"web","machine_id":"other"}`)), http.StatusConflict)
	wantCode(t, e.do(http.MethodPost, "/v1/sampler/cleanup-trust", e.sampler, []byte("{\"name\":\"w\\u001b[2J\",\"machine_id\":\"m-1\"}")), http.StatusBadRequest)
	wantCode(t, e.do(http.MethodPut, "/v1/cleanup-orders/"+uuid.NewString()+"/report", e.sampler, []byte(`{}`)), http.StatusNotFound)
	wantCode(t, e.do(http.MethodGet, "/v1/sampler/cleanup-trust/"+uuid.NewString(), e.sampler, nil), http.StatusNotFound)
}

func TestCleanupOrderRoutesPlanLimit(t *testing.T) {
	e := newCleanupEnv(t, planGate(false))
	wantCode(t, e.do(http.MethodPost, "/v1/cleanup/approvers/options", e.admin, nil), http.StatusPaymentRequired)
	wantCode(t, e.do(http.MethodPost, "/v1/sampler/cleanup-trust", e.sampler, []byte(`{"name":"web","machine_id":"m-1"}`)), http.StatusPaymentRequired)
}

func TestCleanupOrderRoutesNoRP(t *testing.T) {
	e := newTestEnv(t)
	admin := uuid.New()
	e.serve(Deps{Roles: mapRoles{admin: store.RoleAdmin}, CleanupOrders: cleanup.NewOrders(nil, nil, e.st, e.st, nil, nil, config.CleanupConfig{}, nil, nil)})
	raw, _, err := e.issuer.Issue(context.Background(), store.ZeroOrg, store.TokenKindUser, "test", nil, &admin)
	if err != nil {
		t.Fatal(err)
	}
	rec := e.do(http.MethodPost, "/v1/cleanup/approvers/options", raw, nil)
	wantCode(t, rec, http.StatusServiceUnavailable)
	var env wire.APIErrorEnvelope
	decode(t, rec.Body.Bytes(), &env)
	if env.Error.Code != "unavailable" {
		t.Fatalf("error = %+v", env.Error)
	}
}
