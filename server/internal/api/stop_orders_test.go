package api

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/cleanup/cleanuptest"
	"github.com/towertail/sampler/pkg/schema"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

const stopBody = `{"pid":42,"start_ts":"2026-05-01T09:00:00Z","tree":true}`

// stopHost registers the passkey of the admin and reports a host that
// pins it and accepts stops.
func (e *cleanupEnv) stopHost(t *testing.T) *cleanuptest.Authenticator {
	t.Helper()
	a := cleanuptest.New("towertail.com", testOrigin)
	key := e.registerApprover(t, a)
	r := schema.CleanupPolicyReport{V: 1, StopEnabled: true, OS: "linux", Approvers: []schema.CleanupApproverInfo{{Name: "laptop", Fingerprint: key.Fingerprint}}}
	wantCode(t, e.do(http.MethodPut, "/v1/sampler/cleanup-policy", e.sampler, jsonBody(t, r)), http.StatusNoContent)
	return a
}

func (e *cleanupEnv) createStop(t *testing.T) wire.StopOrderReply {
	t.Helper()
	rec := e.do(http.MethodPost, "/v1/nodes/"+e.node.String()+"/stop-orders", e.admin, []byte(stopBody))
	wantCode(t, rec, http.StatusCreated)
	var reply wire.StopOrderReply
	decode(t, rec.Body.Bytes(), &reply)
	return reply
}

func signStop(t *testing.T, a *cleanuptest.Authenticator, o schema.StopOrder) []byte {
	t.Helper()
	h := digest.StopHash(o)
	return jsonBody(t, a.Sign(h[:]))
}

func TestStopOrderFlow(t *testing.T) {
	e := newCleanupEnv(t, nil)
	a := e.stopHost(t)
	reply := e.createStop(t)
	o := reply.Order.Order
	h := digest.StopHash(o)
	if reply.Order.State != "awaiting_signature" || reply.Options.Challenge != b64(h[:]) ||
		o.ID != reply.Order.ID.String() || o.NodeID != e.node.String() || o.MachineID != "m-1" || o.PID != 42 ||
		o.StartTS != "2026-05-01T09:00:00.000Z" || !o.Tree || o.ExpiresTS-o.IssuedTS != 120 {
		t.Fatalf("reply = %+v", reply)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/control/next", e.sampler, nil), http.StatusNoContent)
	rec := e.do(http.MethodPost, "/v1/stop-orders/"+o.ID+"/approve", e.admin, signStop(t, a, o))
	wantCode(t, rec, http.StatusOK)
	var stop wire.StopOrder
	decode(t, rec.Body.Bytes(), &stop)
	if stop.State != "approved" || stop.ApprovedBy == nil || *stop.ApprovedBy != e.adminID {
		t.Fatalf("stop = %+v", stop)
	}

	rec = e.do(http.MethodGet, "/v1/control/next", e.sampler, nil)
	wantCode(t, rec, http.StatusOK)
	var msg wire.ControlNextResponse
	decode(t, rec.Body.Bytes(), &msg)
	var payload schema.SignedStopPayload
	if err := json.Unmarshal(msg.Payload, &payload); err != nil || msg.Kind != schema.ControlKindSignedStop || payload.Order != o {
		t.Fatalf("message = %+v, %v", msg, err)
	}
	credID, _ := base64.RawURLEncoding.DecodeString(a.CredentialID())
	hostKey, err := digest.ParseKey("laptop", credID, a.SPKI(), "towertail.com", []string{testOrigin})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := digest.VerifyStop(payload.Order, payload.Approval, []digest.Key{hostKey}); err != nil {
		t.Fatalf("the host refuses the stop: %v", err)
	}
	wantCode(t, e.do(http.MethodGet, "/v1/control/next", e.sampler, nil), http.StatusNoContent)

	report := gzipBytes(jsonBody(t, schema.StopReport{V: 1, OrderID: o.ID, State: schema.StopDone, Termed: []int32{42}}))
	path := "/v1/stop-orders/" + o.ID + "/report"
	other := uuid.New()
	wantCode(t, e.do(http.MethodPut, path, e.issue(store.ZeroOrg, store.TokenKindSampler, &other), report, "Content-Encoding", "gzip"), http.StatusNotFound)
	wantCode(t, e.do(http.MethodPut, path, e.sampler, report, "Content-Encoding", "gzip"), http.StatusNoContent)
	wantCode(t, e.do(http.MethodPut, path, e.sampler, report, "Content-Encoding", "gzip"), http.StatusConflict)
	rec = e.do(http.MethodGet, "/v1/stop-orders/"+o.ID, e.viewer, nil)
	wantCode(t, rec, http.StatusOK)
	decode(t, rec.Body.Bytes(), &stop)
	if stop.State != "done" || stop.Report == nil || len(stop.Report.Termed) != 1 {
		t.Fatalf("stop = %+v", stop)
	}
}

// Only a session of an admin makes or signs a stop.
func TestStopOrderRoles(t *testing.T) {
	e := newCleanupEnv(t, nil)
	a := e.stopHost(t)
	o := e.createStop(t).Order.Order
	sig := signStop(t, a, o)
	oauth := e.issue(store.ZeroOrg, store.TokenKindOAuth, nil)
	bootstrap := e.issue(store.ZeroOrg, store.TokenKindAdmin, nil)
	for name, tok := range map[string]string{"member": e.member, "viewer": e.viewer, "api key": e.apiKey, "oauth": oauth, "sampler": e.sampler, "bootstrap": bootstrap} {
		for path, body := range map[string][]byte{
			"/v1/nodes/" + e.node.String() + "/stop-orders": []byte(stopBody),
			"/v1/stop-orders/" + o.ID + "/approve":          sig,
		} {
			rec := e.do(http.MethodPost, path, tok, body)
			if rec.Code != http.StatusUnauthorized && rec.Code != http.StatusForbidden {
				t.Errorf("%s %s: %d", name, path, rec.Code)
			}
		}
	}
	wantCode(t, e.do(http.MethodGet, "/v1/control/next", e.sampler, nil), http.StatusNoContent)
}

type switchGate struct{ paid bool }

func (g *switchGate) DiskCareAllowed(context.Context, uuid.UUID) bool { return g.paid }

var _ scan.PlanGate = (*switchGate)(nil)

func TestStopOrderFreePlan(t *testing.T) {
	gate := &switchGate{paid: true}
	e := newCleanupEnv(t, gate)
	a := e.stopHost(t)
	o := e.createStop(t).Order.Order
	gate.paid = false
	create := e.do(http.MethodPost, "/v1/nodes/"+e.node.String()+"/stop-orders", e.admin, []byte(stopBody))
	wantErrorCode(t, create, http.StatusPaymentRequired, "plan_limit")
	approve := e.do(http.MethodPost, "/v1/stop-orders/"+o.ID+"/approve", e.admin, signStop(t, a, o))
	wantErrorCode(t, approve, http.StatusPaymentRequired, "plan_limit")
	wantCode(t, e.do(http.MethodGet, "/v1/control/next", e.sampler, nil), http.StatusNoContent)
}

// The apps run the host commands, so no text asks a person to run one.
func TestTextsHaveNoCommand(t *testing.T) {
	e := newCleanupEnv(t, nil)
	plan := e.pendingPlan(t)
	noPolicy := e.do(http.MethodPost, "/v1/cleanup-plans/"+plan.ID.String()+"/orders", e.admin, []byte(`{"item_ids":["xcode/1"]}`))
	for name, text := range map[string]string{
		"no cleanup policy": wantErrorCode(t, noPolicy, http.StatusConflict, "cleanup_off").Message,
		"scans off":         errSamplerScanOff("web").(*codedError).Message,
		"old sampler":       errSamplerTooOld.Message,
		"old for increment": scanError(scan.ErrSamplerOld).(*codedError).Message,
	} {
		if strings.Contains(text, "towertail-sampler") || !strings.Contains(text, "Towertail app") {
			t.Errorf("%s: %q", name, text)
		}
	}
}
