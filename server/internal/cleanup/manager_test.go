package cleanup

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"
	bolt "go.etcd.io/bbolt"

	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

var testOrg = uuid.New()

type fakeScans struct {
	jobs    []scan.Job
	results map[uuid.UUID][]byte
}

func (f *fakeScans) List(_ context.Context, org, node uuid.UUID) ([]scan.Job, error) {
	var out []scan.Job
	for _, j := range f.jobs {
		if j.OrgID == org && j.NodeID == node {
			out = append(out, j)
		}
	}
	return out, nil
}

func (f *fakeScans) Result(_ context.Context, id uuid.UUID) ([]byte, error) {
	if gz, ok := f.results[id]; ok {
		return gz, nil
	}
	return nil, store.ErrNotFound
}

type gate bool

func (g gate) DiskCareAllowed(context.Context, uuid.UUID) bool { return bool(g) }

type frames struct{ got []wire.CleanupPlan }

func (f *frames) PublishCleanupPlan(_ uuid.UUID, p wire.CleanupPlan) { f.got = append(f.got, p) }

func gz(t *testing.T, r schema.ScanResult) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	if err := json.NewEncoder(zw).Encode(r); err != nil {
		t.Fatal(err)
	}
	_ = zw.Close()
	return buf.Bytes()
}

type env struct {
	m     *Manager
	st    *Store
	scans *fakeScans
	sent  *frames
	now   time.Time
}

func newEnv(t *testing.T, g Gate) *env {
	t.Helper()
	db, err := bolt.Open(filepath.Join(t.TempDir(), "plans.db"), 0o600, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	st, err := NewStore(db)
	if err != nil {
		t.Fatal(err)
	}
	e := &env{st: st, scans: &fakeScans{results: map[uuid.UUID][]byte{}}, sent: &frames{}, now: finished.Add(time.Hour)}
	e.m = NewManager(st, e.scans, g, e.sent, nil, func() time.Time { return e.now })
	return e
}

// addJob adds a done full job of testNode with the test result.
func (e *env) addJob(t *testing.T) scan.Job {
	fin := finished
	j := scan.Job{ID: uuid.New(), OrgID: testOrg, NodeID: testNode, State: scan.StateDone, FinishedTS: &fin, ResultBytes: 10, CreatedTS: finished}
	e.scans.jobs = append([]scan.Job{j}, e.scans.jobs...)
	e.scans.results[j.ID] = gz(t, testResult())
	return j
}

func TestManagerDraftNoScan(t *testing.T) {
	e := newEnv(t, nil)
	refresh := scan.Job{ID: uuid.New(), OrgID: testOrg, NodeID: testNode, State: scan.StateDone, RefreshOf: "~", ResultBytes: 1}
	e.scans.jobs = []scan.Job{refresh}
	if _, err := e.m.Draft(t.Context(), testOrg, testNode, nil, Selection{}); !errors.Is(err, ErrNoScan) {
		t.Fatalf("err = %v", err)
	}
	if _, err := e.m.Draft(t.Context(), testOrg, testNode, &refresh.ID, Selection{}); !errors.Is(err, ErrBadInput) {
		t.Fatalf("refresh job: %v", err)
	}
}

func TestManagerDraft(t *testing.T) {
	e := newEnv(t, nil)
	j := e.addJob(t)
	p, err := e.m.Draft(t.Context(), testOrg, testNode, nil, Selection{})
	if err != nil {
		t.Fatal(err)
	}
	if p.JobID != j.ID || p.OrgID != testOrg || len(p.Items) != 2 || p.ID != uuid.Nil || len(e.sent.got) != 0 {
		t.Fatalf("plan = %+v", p)
	}
	if plans, _ := e.st.ListForNode(t.Context(), testOrg, testNode); len(plans) != 0 {
		t.Fatalf("draft stored %d plans", len(plans))
	}
}

func TestManagerGate(t *testing.T) {
	e := newEnv(t, gate(false))
	e.addJob(t)
	if _, err := e.m.Draft(t.Context(), testOrg, testNode, nil, Selection{}); !errors.Is(err, ErrPlan) {
		t.Fatalf("draft: %v", err)
	}
	if _, _, err := e.m.Request(t.Context(), testOrg, testNode, Request{}); !errors.Is(err, ErrPlan) {
		t.Fatalf("request: %v", err)
	}
	if _, err := e.m.List(t.Context(), testOrg, testNode); !errors.Is(err, ErrPlan) {
		t.Fatalf("list: %v", err)
	}
	e = newEnv(t, gate(true))
	e.addJob(t)
	if _, err := e.m.Draft(t.Context(), testOrg, testNode, nil, Selection{}); err != nil {
		t.Fatalf("allowed: %v", err)
	}
}

func TestManagerRequestDigest(t *testing.T) {
	e := newEnv(t, nil)
	e.addJob(t)
	if _, _, err := e.m.Request(t.Context(), testOrg, testNode, Request{Digest: strings.Repeat("0", 64)}); !errors.Is(err, ErrDigest) {
		t.Fatalf("err = %v", err)
	}
	if plans, _ := e.st.ListForNode(t.Context(), testOrg, testNode); len(plans) != 0 || len(e.sent.got) != 0 {
		t.Fatalf("stored %d plans, sent %d frames", len(plans), len(e.sent.got))
	}
}

func TestManagerRequestSame(t *testing.T) {
	e := newEnv(t, nil)
	e.addJob(t)
	by := uuid.New()
	d, _ := e.m.Draft(t.Context(), testOrg, testNode, nil, Selection{})
	p, same, err := e.m.Request(t.Context(), testOrg, testNode, Request{Digest: strings.ToUpper(d.Digest), Source: SourceAI, By: &by, Client: store.ClientAI, Note: " free space "})
	if err != nil || same {
		t.Fatalf("first: same = %v, err = %v", same, err)
	}
	if p.State != StatePending || p.Source != SourceAI || *p.RequestedBy != by || p.Note != "free space" || !p.ExpiresTS.Equal(e.now.Add(PlanTTL)) || p.Digest != d.Digest {
		t.Fatalf("plan = %+v", p)
	}
	if len(e.sent.got) != 1 || e.sent.got[0].ID != p.ID || e.sent.got[0].State != "pending" {
		t.Fatalf("frames = %+v", e.sent.got)
	}
	q, same, err := e.m.Request(t.Context(), testOrg, testNode, Request{Source: SourceUser})
	if err != nil || !same || q.ID != p.ID || len(e.sent.got) != 1 {
		t.Fatalf("second: id = %s, same = %v, err = %v", q.ID, same, err)
	}
	r, same, err := e.m.Request(t.Context(), testOrg, testNode, Request{Selection: Selection{ItemIDs: []string{"xcode/1"}}})
	if err != nil || same || r.ID == p.ID {
		t.Fatalf("subset: same = %v, err = %v", same, err)
	}
}

func TestManagerRequestTooMany(t *testing.T) {
	e := newEnv(t, nil)
	e.addJob(t)
	for i := range MaxPending {
		e.now = e.now.Add(time.Second)
		p := Plan{ID: uuid.New(), OrgID: testOrg, NodeID: testNode, State: StatePending, Digest: strings.Repeat("a", i+1)}
		if err := e.st.Put(t.Context(), p); err != nil {
			t.Fatal(err)
		}
	}
	if _, _, err := e.m.Request(t.Context(), testOrg, testNode, Request{}); !errors.Is(err, ErrTooMany) {
		t.Fatalf("err = %v", err)
	}
}

func TestManagerDismissFinal(t *testing.T) {
	e := newEnv(t, nil)
	e.addJob(t)
	p, _, err := e.m.Request(t.Context(), testOrg, testNode, Request{})
	if err != nil {
		t.Fatal(err)
	}
	by := uuid.New()
	d, err := e.m.Dismiss(t.Context(), testOrg, p.ID, by)
	if err != nil || d.State != StateDismissed || *d.DismissedBy != by || len(e.sent.got) != 2 {
		t.Fatalf("dismiss: %+v, %v", d, err)
	}
	if _, err := e.m.Dismiss(t.Context(), testOrg, p.ID, by); !errors.Is(err, ErrFinal) {
		t.Fatalf("second dismiss: %v", err)
	}
	// A dismissed plan does not count as the same plan.
	q, same, err := e.m.Request(t.Context(), testOrg, testNode, Request{})
	if err != nil || same || q.ID == p.ID {
		t.Fatalf("after dismiss: same = %v, err = %v", same, err)
	}
}

func TestStoreExpire(t *testing.T) {
	e := newEnv(t, nil)
	e.addJob(t)
	p, _, err := e.m.Request(t.Context(), testOrg, testNode, Request{})
	if err != nil {
		t.Fatal(err)
	}
	old := Plan{ID: uuid.New(), OrgID: testOrg, NodeID: testNode, State: StateDismissed, UpdatedTS: e.now.Add(-FinalTTL - time.Hour)}
	if err := e.st.Put(t.Context(), old); err != nil {
		t.Fatal(err)
	}
	e.now = e.now.Add(PlanTTL - time.Minute)
	if err := e.m.Sweep(t.Context()); err != nil || len(e.sent.got) != 1 {
		t.Fatalf("early sweep: frames %d, err %v", len(e.sent.got), err)
	}
	e.now = e.now.Add(time.Minute)
	if err := e.m.Sweep(t.Context()); err != nil {
		t.Fatal(err)
	}
	got, err := e.m.Get(t.Context(), testOrg, p.ID)
	if err != nil || got.State != StateExpired || len(e.sent.got) != 2 || e.sent.got[1].State != "expired" {
		t.Fatalf("plan = %+v, frames = %d, err = %v", got, len(e.sent.got), err)
	}
	if _, err := e.st.Get(t.Context(), testOrg, old.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("old final plan: %v", err)
	}
}

func TestStoreOrgScope(t *testing.T) {
	e := newEnv(t, nil)
	e.addJob(t)
	p, _, err := e.m.Request(t.Context(), testOrg, testNode, Request{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := e.m.Get(t.Context(), uuid.New(), p.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("get: %v", err)
	}
	if _, err := e.m.Dismiss(t.Context(), uuid.New(), p.ID, uuid.New()); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("dismiss: %v", err)
	}
}

// TestManagerCannotApprove keeps the security rule: no method approves a
// plan or makes an order.
func TestManagerCannotApprove(t *testing.T) {
	typ := reflect.TypeFor[*Manager]()
	for i := range typ.NumMethod() {
		n := strings.ToLower(typ.Method(i).Name)
		if strings.Contains(n, "approve") || strings.Contains(n, "order") {
			t.Fatalf("Manager has method %s", typ.Method(i).Name)
		}
	}
}

func TestPlanWire(t *testing.T) {
	p, _ := Build(testNode, testJob, testResult(), finished, Selection{})
	data, err := json.Marshal(p.Wire())
	if err != nil {
		t.Fatal(err)
	}
	s := string(data)
	for _, k := range []string{`"state":"draft"`, `"node_id":"` + testNode.String(), `"fp":{"dev":1,"ino":2,"kind":"dir","size":0,"mtime":3}`, `"total_bytes":300`, `"reason":"review"`} {
		if !strings.Contains(s, k) {
			t.Errorf("missing %s in %s", k, s)
		}
	}
	for _, k := range []string{`"id":"00000000`, `"created_ts"`, `"expires_ts"`} {
		if strings.Contains(s, k) {
			t.Errorf("draft has %s: %s", k, s)
		}
	}
}
