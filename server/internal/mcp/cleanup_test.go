package mcp

import (
	"context"
	"reflect"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/internal/cleanup"
	"github.com/towertail/towertail/server/store"
)

type fakeCleanup struct {
	plan  cleanup.Plan
	same  bool
	err   error
	sels  []cleanup.Selection
	reqs  []cleanup.Request
	nodes []uuid.UUID
}

func (f *fakeCleanup) Draft(_ context.Context, _, node uuid.UUID, _ *uuid.UUID, sel cleanup.Selection) (cleanup.Plan, error) {
	f.sels, f.nodes = append(f.sels, sel), append(f.nodes, node)
	return f.plan, f.err
}

func (f *fakeCleanup) Request(_ context.Context, _, node uuid.UUID, r cleanup.Request) (cleanup.Plan, bool, error) {
	f.reqs, f.nodes = append(f.reqs, r), append(f.nodes, node)
	if f.err != nil {
		return cleanup.Plan{}, false, f.err
	}
	p := f.plan
	p.ID, p.State, p.CreatedTS, p.ExpiresTS = uuid.New(), cleanup.StatePending, now, now.Add(cleanup.PlanTTL)
	return p, f.same, nil
}

func cleanupEnv(t *testing.T, ai store.AIChanges) (*writeEnv, *fakeCleanup) {
	t.Helper()
	e := newWriteEnv(t, ai)
	fc := &fakeCleanup{plan: cleanup.Plan{
		JobID: uuid.New(), State: cleanup.StateDraft, Digest: "abc123", TotalBytes: 300, ScanFinishedTS: now,
		Items:   []cleanup.Item{{ID: "xcode/1", RecID: "xcode", Label: "Xcode", Group: "safe", Action: schema.ActionDeleteTree, Path: "/home/dev/x", Bytes: 300}},
		Skipped: []cleanup.Skip{{RecID: "apt", Label: "APT", Bytes: 70, Reason: cleanup.SkipElevated}},
	}}
	e.srv.cleanup = fc
	return e, fc
}

func TestPlanDiskCleanupTool(t *testing.T) {
	e, fc := cleanupEnv(t, store.AIChangesOff)
	key := e.session(t, store.Token{ID: uuid.New(), OrgID: orgA, Kind: store.TokenKindAPI, Label: "key", Scopes: []store.Scope{store.ScopeFleetRead}}, store.RoleViewer)
	out := decode[PlanDiskCleanupOut](t, call(t, key, "plan_disk_cleanup", map[string]any{"host": "web-1", "rec_ids": []string{"dl"}, "review": true}))
	if out.HostID != e.web.ID.String() || out.Digest != "abc123" || out.TotalBytes != 300 || len(out.Items) != 1 || out.Items[0].Action != "delete_tree" ||
		len(out.Skipped) != 1 || out.Skipped[0].Reason != "elevated" || !strings.Contains(out.Next, "request_cleanup_approval") {
		t.Fatalf("out = %+v", out)
	}
	if len(fc.sels) != 1 || !fc.sels[0].Review || fc.sels[0].RecIDs[0] != "dl" || fc.nodes[0] != e.web.ID {
		t.Fatalf("selections = %+v", fc.sels)
	}

	fc.err = cleanup.ErrPlan
	if msg := failure(t, call(t, key, "plan_disk_cleanup", map[string]any{"host": "web-1"})); !strings.Contains(msg, "paid plan") {
		t.Fatalf("free org: %q", msg)
	}
	fc.err = cleanup.ErrNoScan
	if msg := failure(t, call(t, key, "plan_disk_cleanup", map[string]any{"host": "web-1"})); !strings.Contains(msg, "start_disk_scan") {
		t.Fatalf("no scan: %q", msg)
	}
	if msg := failure(t, call(t, key, "plan_disk_cleanup", map[string]any{"host": "web-1", "job_id": "x"})); !strings.Contains(msg, "job_id") {
		t.Fatalf("bad job: %q", msg)
	}
	e.srv.cleanup = nil
	if msg := failure(t, call(t, key, "plan_disk_cleanup", map[string]any{"host": "web-1"})); msg != "cleanup plans are off" {
		t.Fatalf("off: %q", msg)
	}
}

func TestRequestCleanupApprovalTool(t *testing.T) {
	e, fc := cleanupEnv(t, store.AIChangesAlerts)
	args := map[string]any{"host": "web-1", "item_ids": []string{"xcode/1"}, "digest": "abc123", "note": "disk is full"}
	out := decode[RequestCleanupApprovalOut](t, call(t, e.member(t), "request_cleanup_approval", args))
	if out.Plan.State != "pending" || out.Plan.Items != 1 || out.Same || out.HostID != e.web.ID.String() {
		t.Fatalf("out = %+v", out)
	}
	f := fieldOf(out.Change, "cleanup_plan")
	if f == nil || f.After != out.Plan.ID || f.Target != e.web.ID.String() {
		t.Fatalf("change = %+v", out.Change)
	}
	r := fc.reqs[0]
	if r.Source != cleanup.SourceAI || r.Client != store.ClientAI || r.By == nil || *r.By != e.user || r.Digest != "abc123" || r.Selection.ItemIDs[0] != "xcode/1" || r.Note != "disk is full" {
		t.Fatalf("request = %+v", r)
	}

	t.Run("same", func(t *testing.T) {
		fc.same = true
		defer func() { fc.same = false }()
		if out := decode[RequestCleanupApprovalOut](t, call(t, e.member(t), "request_cleanup_approval", args)); !out.Same {
			t.Fatalf("out = %+v", out)
		}
	})
	t.Run("digest", func(t *testing.T) {
		fc.err = cleanup.ErrDigest
		defer func() { fc.err = nil }()
		if msg := failure(t, call(t, e.member(t), "request_cleanup_approval", args)); !strings.Contains(msg, "call plan_disk_cleanup again") {
			t.Fatalf("text = %q", msg)
		}
	})
	t.Run("required", func(t *testing.T) {
		n := len(fc.reqs)
		if msg := failure(t, call(t, e.member(t), "request_cleanup_approval", map[string]any{"host": "web-1", "item_ids": []string{}, "digest": " "})); !strings.Contains(msg, "digest are required") || len(fc.reqs) != n {
			t.Fatalf("text = %q", msg)
		}
	})
	t.Run("api key", func(t *testing.T) {
		n := len(fc.reqs)
		key := e.session(t, store.Token{ID: uuid.New(), OrgID: orgA, Kind: store.TokenKindAPI, Label: "key", Scopes: []store.Scope{store.ScopeFleetRead}}, store.RoleViewer)
		if msg := failure(t, call(t, key, "request_cleanup_approval", args)); !strings.Contains(msg, "API keys can only read") || len(fc.reqs) != n {
			t.Fatalf("text = %q", msg)
		}
	})
	t.Run("viewer", func(t *testing.T) {
		if msg := failure(t, call(t, e.session(t, e.token(alertsScope...), store.RoleViewer), "request_cleanup_approval", args)); !strings.Contains(msg, "needs the role member") {
			t.Fatalf("text = %q", msg)
		}
	})
}

func TestRequestCleanupApprovalChangesByAIOff(t *testing.T) {
	e, fc := cleanupEnv(t, store.AIChangesOff)
	msg := failure(t, call(t, e.member(t), "request_cleanup_approval", map[string]any{"host": "web-1", "item_ids": []string{"xcode/1"}, "digest": "abc123"}))
	if !strings.Contains(msg, "Changes by AI is off") || len(fc.reqs) != 0 {
		t.Fatalf("text = %q", msg)
	}
}

func TestCleanupToolsCannotApprove(t *testing.T) {
	typ := reflect.TypeFor[CleanupPlans]()
	for i := range typ.NumMethod() {
		n := strings.ToLower(typ.Method(i).Name)
		if strings.Contains(n, "approve") || strings.Contains(n, "order") || strings.Contains(n, "delete") {
			t.Fatalf("CleanupPlans has method %s", typ.Method(i).Name)
		}
	}
	for _, tl := range newServer(newFake()).Tools(ToolSetLatest) {
		if strings.Contains(tl.Name, "approve") || strings.Contains(tl.Name, "delete") {
			t.Fatalf("tool %s", tl.Name)
		}
	}
}

// TestNoMCPApprove: no field of Options can hold the cleanup orders, so no
// tool of /mcp or /mcp/v1 can create or approve an order.
func TestNoMCPApprove(t *testing.T) {
	orders := reflect.TypeFor[*cleanup.Orders]()
	typ := reflect.TypeFor[Options]()
	for i := range typ.NumField() {
		f := typ.Field(i)
		if f.Type == orders || (f.Type.Kind() == reflect.Interface && orders.Implements(f.Type)) {
			t.Fatalf("Options.%s can hold *cleanup.Orders", f.Name)
		}
	}
	for _, set := range []ToolSet{ToolSetLatest, ToolSetV1} {
		for _, tl := range newServer(newFake()).Tools(set) {
			if strings.Contains(tl.Name, "order") || strings.Contains(tl.Name, "approver") || strings.Contains(tl.Name, "pairing") {
				t.Fatalf("tool %s", tl.Name)
			}
		}
	}
}
