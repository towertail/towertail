package cleanup

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/cleanup/cleanuptest"
	"github.com/towertail/sampler/pkg/schema"
	bolt "go.etcd.io/bbolt"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/config"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

const (
	testRP     = "towertail.com"
	testOrigin = "https://app.towertail.com"
	testMID    = "machine-1"
)

type fakeNodes map[uuid.UUID]store.Node

func (f fakeNodes) GetNode(_ context.Context, _, id uuid.UUID) (store.Node, error) {
	if n, ok := f[id]; ok {
		return n, nil
	}
	return store.Node{}, store.ErrNotFound
}

type fakeQueue struct{ got []store.ControlMessage }

func (q *fakeQueue) EnqueueControl(_ context.Context, m store.ControlMessage) error {
	q.got = append(q.got, m)
	return nil
}

type orderFrames struct {
	got   []wire.CleanupOrder
	stops []wire.StopOrder
}

func (f *orderFrames) PublishCleanupOrder(_ uuid.UUID, o wire.CleanupOrder) { f.got = append(f.got, o) }

func (f *orderFrames) PublishStopOrder(_ uuid.UUID, o wire.StopOrder) { f.stops = append(f.stops, o) }

type orderEnv struct {
	*env
	o     *Orders
	nodes fakeNodes
	queue *fakeQueue
	sentO *orderFrames
	user  uuid.UUID
	auth  *cleanuptest.Authenticator
	key   Approver
}

// newOrderEnv has testNode with cleanup on, a policy that pins the key of
// user, and a pending plan.
func newOrderEnv(t *testing.T, g Gate) *orderEnv {
	t.Helper()
	e := &orderEnv{env: newEnv(t, g), nodes: fakeNodes{testNode: {ID: testNode, AllowCleanup: true, MachineID: testMID}},
		queue: &fakeQueue{}, sentO: &orderFrames{}, user: uuid.New()}
	e.m.UsePolicies(e.st)
	e.o = NewOrders(e.st, e.m, e.nodes, e.queue, g, e.sentO, config.CleanupConfig{RPID: testRP, Origins: []string{testOrigin}}, nil, func() time.Time { return e.now })
	e.auth = cleanuptest.New(testRP, testOrigin)
	e.key = e.register(t, e.user, e.auth)
	e.putPolicy(t, true, e.key)
	return e
}

func (e *orderEnv) putPolicy(t *testing.T, enabled bool, keys ...Approver) {
	t.Helper()
	r := schema.CleanupPolicyReport{V: 1, Enabled: enabled, OS: "linux", Allow: []string{"/home/dev"},
		Actions: []string{schema.ActionDeleteTree}, MaxBytesPerOrder: 1000, MinApprovers: 1}
	for _, k := range keys {
		r.Approvers = append(r.Approvers, schema.CleanupApproverInfo{Name: k.Name, Fingerprint: k.Fingerprint})
	}
	if err := e.o.PutPolicy(t.Context(), testOrg, testNode, r); err != nil {
		t.Fatal(err)
	}
}

func regData(typ string, ch []byte, origin string) string {
	b, _ := json.Marshal(map[string]any{"type": typ, "challenge": b64url(ch), "origin": origin})
	return b64url(b)
}

func (e *orderEnv) register(t *testing.T, user uuid.UUID, a *cleanuptest.Authenticator) Approver {
	t.Helper()
	opts, err := e.o.RegistrationOptions(t.Context(), testOrg, user, "dev@example.com")
	if err != nil {
		t.Fatal(err)
	}
	ch, _ := unb64url(opts.Challenge)
	ap, err := e.o.Register(t.Context(), testOrg, user, "dev@example.com", wire.ApproverRegistration{
		Name: "laptop", CredentialID: a.CredentialID(), PublicKey: b64url(a.SPKI()), ClientDataJSON: regData("webauthn.create", ch, testOrigin),
	})
	if err != nil {
		t.Fatal(err)
	}
	return ap
}

func (e *orderEnv) plan(t *testing.T) Plan {
	t.Helper()
	e.addJob(t)
	p, _, err := e.m.Request(t.Context(), testOrg, testNode, Request{Selection: Selection{ItemIDs: []string{"xcode/1", "xcode/2"}}, Source: SourceUser})
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestRegisterApprover(t *testing.T) {
	e := newOrderEnv(t, nil)
	if e.key.Fingerprint != digest.Fingerprint(e.auth.SPKI()) || e.key.RPID != testRP || e.key.UserEmail != "dev@example.com" {
		t.Fatalf("approver = %+v", e.key)
	}
	opts, err := e.o.RegistrationOptions(t.Context(), testOrg, e.user, "dev@example.com")
	if err != nil {
		t.Fatal(err)
	}
	if len(opts.ExcludeCredentials) != 1 || opts.ExcludeCredentials[0] != e.auth.CredentialID() || opts.PubKeyAlg != -7 || opts.UserVerification != "required" {
		t.Fatalf("options = %+v", opts)
	}
	ch, _ := unb64url(opts.Challenge)
	a := cleanuptest.New(testRP, testOrigin)
	good := wire.ApproverRegistration{Name: "phone", CredentialID: a.CredentialID(), PublicKey: b64url(a.SPKI()), ClientDataJSON: regData("webauthn.create", ch, testOrigin)}
	p384, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	spki384, _ := x509.MarshalPKIXPublicKey(&p384.PublicKey)
	for name, c := range map[string]struct {
		mod  func(r *wire.ApproverRegistration)
		want error
	}{
		"wrong challenge": {func(r *wire.ApproverRegistration) {
			r.ClientDataJSON = regData("webauthn.create", []byte("nope"), testOrigin)
		}, ErrChallenge},
		"wrong origin": {func(r *wire.ApproverRegistration) {
			r.ClientDataJSON = regData("webauthn.create", ch, "https://evil.example")
		}, ErrOrigin},
		"get type":     {func(r *wire.ApproverRegistration) { r.ClientDataJSON = regData("webauthn.get", ch, testOrigin) }, digest.ErrClientData},
		"p384":         {func(r *wire.ApproverRegistration) { r.PublicKey = b64url(spki384) }, digest.ErrKeyType},
		"control name": {func(r *wire.ApproverRegistration) { r.Name = "a\x1b[2Jb" }, ErrBadInput},
		"bidi name":    {func(r *wire.ApproverRegistration) { r.Name = "a‮b" }, ErrBadInput},
	} {
		// Each case gets a new challenge.
		opts, err := e.o.RegistrationOptions(t.Context(), testOrg, e.user, "")
		if err != nil {
			t.Fatal(err)
		}
		ch, _ = unb64url(opts.Challenge)
		r := good
		r.ClientDataJSON = regData("webauthn.create", ch, testOrigin)
		c.mod(&r)
		if _, err := e.o.Register(t.Context(), testOrg, e.user, "", r); !errors.Is(err, c.want) {
			t.Errorf("%s: err = %v, want %v", name, err, c.want)
		}
	}
	// A challenge works once.
	opts, _ = e.o.RegistrationOptions(t.Context(), testOrg, e.user, "")
	ch, _ = unb64url(opts.Challenge)
	good.ClientDataJSON = regData("webauthn.create", ch, testOrigin)
	if _, err := e.o.Register(t.Context(), testOrg, e.user, "", good); err != nil {
		t.Fatal(err)
	}
	b := cleanuptest.New(testRP, testOrigin)
	again := wire.ApproverRegistration{Name: "b", CredentialID: b.CredentialID(), PublicKey: b64url(b.SPKI()), ClientDataJSON: good.ClientDataJSON}
	if _, err := e.o.Register(t.Context(), testOrg, e.user, "", again); !errors.Is(err, ErrChallenge) {
		t.Fatalf("reused challenge: %v", err)
	}
}

func TestApproverHandleIsNotTheUserID(t *testing.T) {
	u := uuid.New()
	if h := approverHandle(u); string(h) == string(u[:]) || len(h) != 16 {
		t.Fatalf("handle = %x", h)
	}
}

func TestTrustChallengeForm(t *testing.T) {
	p := uuid.MustParse("11111111-2222-3333-4444-555555555555")
	n := uuid.MustParse("66666666-7777-8888-9999-aaaaaaaaaaaa")
	form := "26:towertail-cleanup-trust-v1,36:" + p.String() + ",36:" + n.String() + ","
	if got, want := TrustChallenge(p, n), sha256.Sum256([]byte(form)); got != want {
		t.Fatalf("challenge = %x, want %x", got, want)
	}
}

func TestPairingFlow(t *testing.T) {
	e := newOrderEnv(t, nil)
	ctx := t.Context()
	p, err := e.o.StartPairing(ctx, testOrg, testNode, schema.CleanupTrustStart{Name: "web-1", MachineID: testMID})
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Code) != 6 || p.ExpiresTS.Sub(p.CreatedTS) != PairingTTL {
		t.Fatalf("pairing = %+v", p)
	}
	if poll, _ := e.o.PollPairing(ctx, testOrg, testNode, p.ID); poll.State != schema.TrustWaiting || poll.Key != nil {
		t.Fatalf("poll = %+v", poll)
	}
	got, err := e.o.PairingByCode(ctx, testOrg, " "+strings.ToLower(p.Code)+" ")
	if err != nil || got.ID != p.ID {
		t.Fatalf("by code: %v", err)
	}
	opts, err := e.o.PairingOptions(ctx, testOrg, e.user, p.Code)
	if err != nil {
		t.Fatal(err)
	}
	ch := TrustChallenge(p.ID, testNode)
	if opts.Challenge != b64url(ch[:]) || len(opts.AllowCredentials) != 1 || opts.AllowCredentials[0] != e.auth.CredentialID() || opts.RPID != testRP {
		t.Fatalf("options = %+v", opts)
	}
	// A signature over another challenge fails.
	if _, _, err := e.o.CompletePairing(ctx, testOrg, e.user, p.Code, e.auth.Sign([]byte("other"))); !errors.Is(err, digest.ErrChallenge) {
		t.Fatalf("other challenge: %v", err)
	}
	// The key of another user fails.
	other := uuid.New()
	ob := cleanuptest.New(testRP, testOrigin)
	e.register(t, other, ob)
	if _, _, err := e.o.CompletePairing(ctx, testOrg, e.user, p.Code, ob.Sign(ch[:])); !errors.Is(err, digest.ErrUnknownKey) {
		t.Fatalf("other user: %v", err)
	}
	done, ap, err := e.o.CompletePairing(ctx, testOrg, e.user, p.Code, e.auth.Sign(ch[:]))
	if err != nil || done.State != PairingReady || ap.ID != e.key.ID {
		t.Fatalf("complete: %+v %v", done, err)
	}
	if _, err := e.o.PollPairing(ctx, testOrg, uuid.New(), p.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("other node: %v", err)
	}
	poll, err := e.o.PollPairing(ctx, testOrg, testNode, p.ID)
	if err != nil || poll.State != schema.TrustReady || poll.Key == nil {
		t.Fatalf("poll = %+v, %v", poll, err)
	}
	k := poll.Key
	spki, _ := base64.StdEncoding.DecodeString(k.PublicKey)
	if digest.Fingerprint(spki) != e.key.Fingerprint || k.CredentialID != e.auth.CredentialID() || k.RPID != testRP ||
		k.NodeID != testNode.String() || k.User != "dev@example.com" || k.Name != "laptop" || len(k.Origins) != 1 {
		t.Fatalf("key = %+v", k)
	}
	if poll, _ := e.o.PollPairing(ctx, testOrg, testNode, p.ID); poll.State != schema.TrustExpired || poll.Key != nil {
		t.Fatalf("second poll = %+v", poll)
	}
}

func TestPairingTries(t *testing.T) {
	e := newOrderEnv(t, nil)
	ctx := t.Context()
	p, err := e.o.StartPairing(ctx, testOrg, testNode, schema.CleanupTrustStart{Name: "web-1", MachineID: testMID})
	if err != nil {
		t.Fatal(err)
	}
	for i := 1; i < MaxCodeTries; i++ {
		if _, err := e.o.PairingByCode(ctx, testOrg, "ZZZZZZ"); !errors.Is(err, store.ErrNotFound) {
			t.Fatalf("try %d: %v", i, err)
		}
	}
	if _, err := e.o.PairingByCode(ctx, testOrg, "ZZZZZZ"); !errors.Is(err, ErrTries) {
		t.Fatalf("last try: %v", err)
	}
	if _, err := e.o.PairingByCode(ctx, testOrg, p.Code); !errors.Is(err, ErrTries) {
		t.Fatalf("locked: %v", err)
	}
	if poll, _ := e.o.PollPairing(ctx, testOrg, testNode, p.ID); poll.State != schema.TrustExpired {
		t.Fatalf("the open pairing is %s", poll.State)
	}
	e.now = e.now.Add(CodeLock + time.Second)
	if _, err := e.o.PairingByCode(ctx, testOrg, p.Code); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("after the lock: %v", err)
	}
}

func TestPairingMachineMismatch(t *testing.T) {
	e := newOrderEnv(t, nil)
	if _, err := e.o.StartPairing(t.Context(), testOrg, testNode, schema.CleanupTrustStart{Name: "x", MachineID: "other"}); !errors.Is(err, ErrMachine) {
		t.Fatalf("err = %v", err)
	}
	if _, err := e.o.StartPairing(t.Context(), testOrg, testNode, schema.CleanupTrustStart{Name: "x\x07", MachineID: testMID}); !errors.Is(err, ErrBadInput) {
		t.Fatalf("control name: %v", err)
	}
}

func TestDraftBlockedByPolicy(t *testing.T) {
	e := newOrderEnv(t, nil)
	e.addJob(t)
	p, err := e.m.Draft(t.Context(), testOrg, testNode, nil, Selection{Review: true})
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"xcode/1": "", "xcode/2": "", "downloads/1": BlockedAction}
	for _, it := range p.Items {
		if it.Blocked != want[it.ID] {
			t.Errorf("%s: blocked = %q", it.ID, it.Blocked)
		}
	}
	r := schema.CleanupPolicyReport{V: 1, Enabled: true, OS: "linux", Allow: []string{"/home/dev/x"}, Actions: []string{schema.ActionDeleteTree, schema.ActionDeleteGlob}}
	_ = e.o.PutPolicy(t.Context(), testOrg, testNode, r)
	p, _ = e.m.Draft(t.Context(), testOrg, testNode, nil, Selection{Review: true})
	want = map[string]string{"xcode/1": "", "xcode/2": BlockedFolder, "downloads/1": BlockedFolder}
	for _, it := range p.Items {
		if it.Blocked != want[it.ID] {
			t.Errorf("%s: blocked = %q", it.ID, it.Blocked)
		}
	}
	e.putPolicy(t, false)
	p, _ = e.m.Draft(t.Context(), testOrg, testNode, nil, Selection{})
	for _, it := range p.Items {
		if it.Blocked != BlockedOff {
			t.Errorf("%s: blocked = %q", it.ID, it.Blocked)
		}
	}
}

func TestCreateOrder(t *testing.T) {
	e := newOrderEnv(t, nil)
	p := e.plan(t)
	ord, opts, err := e.o.Create(t.Context(), testOrg, e.user, p.ID, []string{"xcode/2", "xcode/1"})
	if err != nil {
		t.Fatal(err)
	}
	w := ord.Wire
	nonce, err := unb64url(w.Nonce)
	if err != nil || len(nonce) != 16 {
		t.Fatalf("nonce %q", w.Nonce)
	}
	if w.V != 1 || w.ID != ord.ID.String() || w.PlanID != p.ID.String() || w.NodeID != testNode.String() || w.MachineID != testMID ||
		w.IssuedTS != e.now.Unix() || w.ExpiresTS-w.IssuedTS != 900 || w.PlanDigest != p.Digest || len(w.Items) != 2 {
		t.Fatalf("order = %+v", w)
	}
	h := digest.OrderHash(w)
	if ord.Hash != h || opts.Challenge != b64url(h[:]) || opts.UserVerification != "required" || len(opts.AllowCredentials) != 1 ||
		opts.AllowCredentials[0] != e.auth.CredentialID() || ord.State != OrderAwaiting || ord.Required != 1 || ord.TotalBytes != 300 {
		t.Fatalf("order %+v, options %+v", ord, opts)
	}
	out := ord.Out()
	if out.Hash != hex.EncodeToString(h[:]) || out.Order.Nonce != w.Nonce || len(e.sentO.got) != 1 {
		t.Fatalf("out = %+v", out)
	}
}

func TestCreateOrderRefusals(t *testing.T) {
	for name, c := range map[string]struct {
		setup func(t *testing.T, e *orderEnv)
		items []string
		gate  Gate
		want  error
	}{
		"not in plan":   {items: []string{"downloads/1"}, want: ErrBadInput},
		"twice":         {items: []string{"xcode/1", "xcode/1"}, want: ErrBadInput},
		"none":          {items: []string{}, want: ErrBadInput},
		"switch off":    {setup: func(_ *testing.T, e *orderEnv) { n := e.nodes[testNode]; n.AllowCleanup = false; e.nodes[testNode] = n }, want: ErrCleanupOff},
		"no machine id": {setup: func(_ *testing.T, e *orderEnv) { n := e.nodes[testNode]; n.MachineID = ""; e.nodes[testNode] = n }, want: ErrCleanupOff},
		"no policy": {setup: func(t *testing.T, e *orderEnv) {
			_ = e.st.db.Update(func(tx *bolt.Tx) error { return tx.Bucket(bucketPolicies).Delete(testNode[:]) })
		}, want: ErrCleanupOff},
		"enabled false": {setup: func(t *testing.T, e *orderEnv) { e.putPolicy(t, false, e.key) }, want: ErrCleanupOff},
		"blocked item": {setup: func(t *testing.T, e *orderEnv) {
			r, _, _ := e.st.Policy(t.Context(), testNode)
			r.Report.Allow = []string{"/home/dev/x"}
			_ = e.o.PutPolicy(t.Context(), testOrg, testNode, r.Report)
		}, want: ErrBadInput},
		"too large": {setup: func(t *testing.T, e *orderEnv) {
			r, _, _ := e.st.Policy(t.Context(), testNode)
			r.Report.MaxBytesPerOrder = 250
			_ = e.o.PutPolicy(t.Context(), testOrg, testNode, r.Report)
		}, want: ErrTooLarge},
		"not pinned": {setup: func(t *testing.T, e *orderEnv) { e.putPolicy(t, true) }, want: ErrNoKeys},
		"free org":   {gate: gate(false), want: ErrPlan},
	} {
		t.Run(name, func(t *testing.T) {
			e := newOrderEnv(t, nil)
			p := e.plan(t)
			if c.setup != nil {
				c.setup(t, e)
			}
			if c.gate != nil {
				e.o.gate = c.gate
			}
			items := c.items
			if items == nil {
				items = []string{"xcode/1", "xcode/2"}
			}
			if _, _, err := e.o.Create(t.Context(), testOrg, e.user, p.ID, items); !errors.Is(err, c.want) {
				t.Fatalf("err = %v, want %v", err, c.want)
			}
		})
	}
}

func TestApproveEnqueues(t *testing.T) {
	e := newOrderEnv(t, nil)
	p := e.plan(t)
	ord, _, err := e.o.Create(t.Context(), testOrg, e.user, p.ID, []string{"xcode/1"})
	if err != nil {
		t.Fatal(err)
	}
	a := e.auth.Sign(ord.Hash[:])
	got, err := e.o.Approve(t.Context(), testOrg, e.user, ord.ID, a)
	if err != nil {
		t.Fatal(err)
	}
	if got.State != OrderApproved || len(got.Approvals) != 1 || got.Approvals[0].Fingerprint != e.key.Fingerprint {
		t.Fatalf("order = %+v", got)
	}
	if len(e.queue.got) != 1 || e.queue.got[0].Kind != schema.ControlKindDiskCleanup || e.queue.got[0].NodeID != testNode {
		t.Fatalf("queue = %+v", e.queue.got)
	}
	var payload schema.DiskCleanupPayload
	if err := json.Unmarshal(e.queue.got[0].Payload, &payload); err != nil {
		t.Fatal(err)
	}
	keys := []digest.Key{mustKey(t, e.key)}
	if _, err := digest.VerifyOrder(payload.Order, payload.Approvals, keys, 1); err != nil {
		t.Fatalf("the host would refuse the payload: %v", err)
	}
	plan, _ := e.st.Get(t.Context(), testOrg, p.ID)
	if plan.State != StateOrdered || plan.OrderID == nil || *plan.OrderID != ord.ID {
		t.Fatalf("plan = %+v", plan)
	}
	if _, err := e.o.Approve(t.Context(), testOrg, e.user, ord.ID, a); !errors.Is(err, ErrOrderFinal) || len(e.queue.got) != 1 {
		t.Fatalf("second approve: %v", err)
	}
}

func mustKey(t *testing.T, a Approver) digest.Key {
	t.Helper()
	k, err := a.Key([]string{testOrigin})
	if err != nil {
		t.Fatal(err)
	}
	return k
}

func TestApproveRefusals(t *testing.T) {
	e := newOrderEnv(t, nil)
	p := e.plan(t)
	ord, _, err := e.o.Create(t.Context(), testOrg, e.user, p.ID, []string{"xcode/1"})
	if err != nil {
		t.Fatal(err)
	}
	forged := e.auth.Sign(ord.Hash[:])
	forged.Signature = e.auth.Sign([]byte("other")).Signature
	other := uuid.New()
	ob := cleanuptest.New(testRP, testOrigin)
	e.register(t, other, ob)
	unpinned := cleanuptest.New(testRP, testOrigin)
	e.register(t, e.user, unpinned)
	for name, c := range map[string]struct {
		user uuid.UUID
		a    schema.CleanupApproval
		want error
	}{
		"forged":         {e.user, forged, digest.ErrBadSignature},
		"server value":   {e.user, e.auth.Sign([]byte("a challenge of the server")), digest.ErrChallenge},
		"other user":     {e.user, ob.Sign(ord.Hash[:]), digest.ErrUnknownKey},
		"not pinned":     {e.user, unpinned.Sign(ord.Hash[:]), digest.ErrUnknownKey},
		"key of other":   {other, e.auth.Sign(ord.Hash[:]), digest.ErrUnknownKey},
		"other approver": {other, ob.Sign(ord.Hash[:]), digest.ErrUnknownKey},
		"bad credential": {e.user, schema.CleanupApproval{CredentialID: "!!"}, digest.ErrClientData},
		"no user verify": {e.user, noUV(e.auth, ord.Hash[:]), digest.ErrNoUserVerify},
	} {
		if _, err := e.o.Approve(t.Context(), testOrg, c.user, ord.ID, c.a); !errors.Is(err, c.want) {
			t.Errorf("%s: err = %v, want %v", name, err, c.want)
		}
	}
	e.now = e.now.Add(OrderTTL)
	if _, err := e.o.Approve(t.Context(), testOrg, e.user, ord.ID, e.auth.Sign(ord.Hash[:])); !errors.Is(err, ErrExpired) {
		t.Errorf("expired: %v", err)
	}
	if len(e.queue.got) != 0 {
		t.Fatalf("queue = %+v", e.queue.got)
	}
}

func noUV(a *cleanuptest.Authenticator, ch []byte) schema.CleanupApproval {
	b := *a
	b.Flags = 0x01
	return b.Sign(ch)
}

func approved(t *testing.T, e *orderEnv) (Plan, Order) {
	t.Helper()
	p := e.plan(t)
	ord, _, err := e.o.Create(t.Context(), testOrg, e.user, p.ID, []string{"xcode/1"})
	if err != nil {
		t.Fatal(err)
	}
	if ord, err = e.o.Approve(t.Context(), testOrg, e.user, ord.ID, e.auth.Sign(ord.Hash[:])); err != nil {
		t.Fatal(err)
	}
	return p, ord
}

func TestReportStates(t *testing.T) {
	for name, c := range map[string]struct {
		r         schema.CleanupReport
		wantOrder OrderState
		wantPlan  State
	}{
		"done":            {schema.CleanupReport{State: schema.CleanupDone, FreedBytes: 100}, OrderDone, StateDone},
		"refused expired": {schema.CleanupReport{State: schema.CleanupRefused, Code: schema.Expired}, OrderRefused, StatePending},
		"refused busy":    {schema.CleanupReport{State: schema.CleanupRefused, Code: schema.Busy}, OrderRefused, StatePending},
		"refused key":     {schema.CleanupReport{State: schema.CleanupRefused, Code: schema.UnknownKey}, OrderRefused, StateDone},
	} {
		t.Run(name, func(t *testing.T) {
			e := newOrderEnv(t, nil)
			p, ord := approved(t, e)
			r := c.r
			r.V, r.OrderID = 1, ord.ID.String()
			if _, err := e.o.Report(t.Context(), testOrg, uuid.New(), ord.ID, r); !errors.Is(err, store.ErrNotFound) {
				t.Fatalf("other node: %v", err)
			}
			got, err := e.o.Report(t.Context(), testOrg, testNode, ord.ID, r)
			if err != nil || got.State != c.wantOrder || got.Report == nil {
				t.Fatalf("order = %+v, %v", got, err)
			}
			plan, _ := e.st.Get(t.Context(), testOrg, p.ID)
			if plan.State != c.wantPlan {
				t.Fatalf("plan state = %s", plan.State)
			}
			if _, err := e.o.Report(t.Context(), testOrg, testNode, ord.ID, r); !errors.Is(err, ErrOrderFinal) {
				t.Fatalf("second report: %v", err)
			}
		})
	}
}

func TestOrderSweep(t *testing.T) {
	e := newOrderEnv(t, nil)
	p := e.plan(t)
	waiting, _, err := e.o.Create(t.Context(), testOrg, e.user, p.ID, []string{"xcode/2"})
	if err != nil {
		t.Fatal(err)
	}
	_, ord := approved(t, e)
	e.now = e.now.Add(OrderTTL)
	if err := e.o.Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	if w, _ := e.o.Get(t.Context(), testOrg, waiting.ID); w.State != OrderExpired {
		t.Fatalf("waiting = %s", w.State)
	}
	if a, _ := e.o.Get(t.Context(), testOrg, ord.ID); a.State != OrderApproved {
		t.Fatalf("approved = %s", a.State)
	}
	e.now = e.now.Add(ReportWait)
	if err := e.o.Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	a, _ := e.o.Get(t.Context(), testOrg, ord.ID)
	if a.State != OrderExpired || a.Reason != "the host did not answer" {
		t.Fatalf("approved = %+v", a)
	}
	plan, _ := e.st.Get(t.Context(), testOrg, ord.PlanID)
	if plan.State != StatePending {
		t.Fatalf("plan = %s", plan.State)
	}
	// A late report is kept.
	r := schema.CleanupReport{V: 1, OrderID: ord.ID.String(), State: schema.CleanupDone}
	if got, err := e.o.Report(t.Context(), testOrg, testNode, ord.ID, r); err != nil || got.State != OrderDone {
		t.Fatalf("late report: %+v %v", got, err)
	}
}
