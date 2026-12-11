package api

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"

	"github.com/towertail/towertail/server/internal/actions"
	"github.com/towertail/towertail/server/internal/assistant"
	"github.com/towertail/towertail/server/internal/cleanup"
	"github.com/towertail/towertail/server/internal/mcp"
	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

type fakeWriterActions struct {
	diff      []store.FieldChange
	previews  int
	edits     int
	restores  []uuid.UUID
	modes     []actions.RestoreMode
	actors    []actions.Actor
	marks     []actions.AlertAction
	restoreEr error
	backup    uuid.UUID
}

func (f *fakeWriterActions) Preview(_ context.Context, a actions.Actor, _ actions.RulesEdit) (actions.RulesResult, error) {
	f.previews++
	f.actors = append(f.actors, a)
	return actions.RulesResult{Diff: f.diff}, nil
}

func (f *fakeWriterActions) EditRules(_ context.Context, a actions.Actor, _ actions.RulesEdit) (actions.RulesResult, error) {
	f.edits++
	f.actors = append(f.actors, a)
	return actions.RulesResult{Backup: store.RulesBackup{ID: f.backup}}, nil
}

func (f *fakeWriterActions) Restore(_ context.Context, a actions.Actor, id uuid.UUID, m actions.RestoreMode) (actions.RulesResult, error) {
	f.restores, f.modes = append(f.restores, id), append(f.modes, m)
	f.actors = append(f.actors, a)
	return actions.RulesResult{}, f.restoreEr
}

func (f *fakeWriterActions) MarkAlert(_ context.Context, a actions.Actor, _ uuid.UUID, act actions.AlertAction) (wire.Alert, error) {
	f.marks = append(f.marks, act)
	f.actors = append(f.actors, a)
	return wire.Alert{}, nil
}

func (f *fakeWriterActions) SnoozeHost(context.Context, actions.Actor, uuid.UUID, *time.Time) (store.Node, error) {
	return store.Node{}, nil
}

func (f *fakeWriterActions) SetMute(context.Context, actions.Actor, store.ThresholdMetric, *uuid.UUID, bool) (actions.MuteResult, error) {
	return actions.MuteResult{}, nil
}

func (f *fakeWriterActions) IgnoreAlert(context.Context, actions.Actor, uuid.UUID, actions.IgnoreScope, bool) (wire.Alert, actions.RulesResult, error) {
	return wire.Alert{}, actions.RulesResult{}, nil
}

func (f *fakeWriterActions) IgnoreProcesses(context.Context, actions.Actor, []actions.IgnoreItem, actions.IgnoreScope, bool) (actions.RulesResult, []error, error) {
	return actions.RulesResult{}, []error{nil}, nil
}

type fakeWriterTools struct {
	inputs []json.RawMessage
	// scanReq is the request of DiskScanRequestFor. Without it, the request has the root of the input.
	scanReq *wire.DiskScanRequest
	scanIn  []mcp.StartDiskScanIn
}

func (f *fakeWriterTools) DiskScanRequestFor(_ context.Context, _ uuid.UUID, _ store.Node, in mcp.StartDiskScanIn) (wire.DiskScanRequest, error) {
	f.scanIn = append(f.scanIn, in)
	if f.scanReq != nil {
		return *f.scanReq, nil
	}
	return wire.DiskScanRequest{Root: in.Root}, nil
}

func (f *fakeWriterTools) RulesEditFor(_ context.Context, _ string, args json.RawMessage) (actions.RulesEdit, error) {
	f.inputs = append(f.inputs, args)
	return actions.RulesEdit{}, nil
}

func (f *fakeWriterTools) SnoozeUntil(string, string, bool) (*time.Time, error) { return nil, nil }

type fakeSuggester struct {
	reqs []query.SuggestRequest
	err  error
}

func (f *fakeSuggester) SuggestThresholds(_ context.Context, r query.SuggestRequest) (query.Suggestion, error) {
	f.reqs = append(f.reqs, r)
	if f.err != nil {
		return query.Suggestion{}, f.err
	}
	cur := store.ThresholdPair{Warn: 0.8, Critical: 0.95}
	out := query.Suggestion{
		From: r.From, To: r.To, Clamped: true,
		Candidates: []query.Candidate{{Pair: cur, Current: true, Count: countOf(214)}},
	}
	for _, p := range r.Candidates {
		out.Candidates = append(out.Candidates, query.Candidate{Pair: p, Count: countOf(31)})
	}
	return out, nil
}

type fakeHosts struct{ node store.Node }

func (f fakeHosts) ResolveHost(context.Context, uuid.UUID, string) (store.Node, error) {
	return f.node, nil
}

func countOf(n int) (c struct {
	Alerts, Critical, Notifications int
	WarnTime, CriticalTime          time.Duration
}) {
	c.Notifications = n
	return c
}

func newTestWriter() (*assistantWriter, *fakeWriterActions, *fakeWriterTools, *fakeSuggester) {
	fa, ft, fs := &fakeWriterActions{backup: uuid.New()}, &fakeWriterTools{}, &fakeSuggester{}
	w := newAssistantWriter(fa, ft, fs, fakeHosts{store.Node{ID: uuid.New(), DisplayName: "web-1"}}, nil, nil)
	w.now = func() time.Time { return time.Date(2026, 11, 25, 12, 0, 0, 0, time.UTC) }
	return w, fa, ft, fs
}

var testActor = assistant.Actor{OrgID: uuid.New(), UserID: uuid.New(), Role: store.RoleAdmin}

func TestWriterPlanThresholds(t *testing.T) {
	w, fa, _, fs := newTestWriter()
	fa.diff = []store.FieldChange{
		{Target: "org", Path: "thresholds.cpuWarn", Before: json.RawMessage(`0.8`), After: json.RawMessage(`0.97`)},
		{Target: "org", Path: "alerts.cpu.notify", Before: json.RawMessage(`"all"`), After: json.RawMessage(`"critical"`)},
	}
	in := json.RawMessage(`{"metric":"cpu","warn":0.97,"critical":0.99}`)
	ch, err := w.Plan(context.Background(), testActor, "set_thresholds", in)
	if err != nil {
		t.Fatal(err)
	}
	if fa.previews != 1 || fa.edits != 0 {
		t.Fatalf("previews %d edits %d", fa.previews, fa.edits)
	}
	if ch.Kind != "rules" || ch.MinRole != store.RoleAdmin || !ch.Backup || len(ch.Rows) != 2 {
		t.Fatalf("change = %+v", ch)
	}
	want := assistant.ChangeRow{ID: "r1", Target: "Organization", Field: "thresholds.cpuWarn", Old: "0.8", New: "0.97", Checked: true}
	if ch.Rows[0] != want || ch.Rows[1].Old != "all" || ch.Rows[1].New != "critical" {
		t.Fatalf("rows = %+v", ch.Rows)
	}
	if ch.Impact == nil || ch.Impact.Before != 214 || ch.Impact.After != 31 || ch.Impact.Window != "30d" || ch.Impact.Note == "" {
		t.Fatalf("impact = %+v", ch.Impact)
	}
	if len(fs.reqs) != 1 || len(fs.reqs[0].Candidates) != 1 || fs.reqs[0].Metric != store.MetricCPU {
		t.Fatalf("suggest = %+v", fs.reqs)
	}
	if string(ch.Input) != string(in) {
		t.Fatalf("input = %s", ch.Input)
	}
	if a := fa.actors[0]; a.Client != store.ClientAI || a.Device != "assistant" || a.OrgID != testActor.OrgID || a.By != testActor.UserID {
		t.Fatalf("actor = %+v", a)
	}

	// A replay error gives no impact. The change stays.
	fs.err = errors.New("no history")
	if ch, err = w.Plan(context.Background(), testActor, "set_thresholds", in); err != nil || ch.Impact != nil || len(ch.Rows) != 2 {
		t.Fatalf("with error: %+v %v", ch, err)
	}

	// One value: the writer reads the current pair first.
	fs.err, fs.reqs = nil, nil
	ch, err = w.Plan(context.Background(), testActor, "set_thresholds", json.RawMessage(`{"metric":"cpu","warn":0.9}`))
	if err != nil || len(fs.reqs) != 2 || fs.reqs[1].Candidates[0] != (store.ThresholdPair{Warn: 0.9, Critical: 0.95}) || ch.Impact == nil {
		t.Fatalf("partial: %+v %v %+v", ch, err, fs.reqs)
	}
}

func TestWriterPlanAlertAction(t *testing.T) {
	w, fa, _, fs := newTestWriter()
	id := uuid.New()
	ch, err := w.Plan(context.Background(), testActor, "ack_alert", json.RawMessage(`{"alert_id":"`+id.String()+`"}`))
	if err != nil {
		t.Fatal(err)
	}
	if fa.previews != 0 || len(fs.reqs) != 0 {
		t.Fatal("an alert action must not preview or replay")
	}
	if ch.Kind != "alerts" || ch.MinRole != store.RoleMember || ch.Backup || ch.Impact != nil || len(ch.Rows) != 1 {
		t.Fatalf("change = %+v", ch)
	}
	r := ch.Rows[0]
	if r.Target != "alert "+id.String() || r.Field != "ack" || r.Old != "open" || r.New != "acknowledged" || !r.Checked {
		t.Fatalf("row = %+v", r)
	}
	if _, err := w.Plan(context.Background(), testActor, "ack_alert", json.RawMessage(`{"alert_id":"x"}`)); err == nil {
		t.Fatal("a bad alert id must fail")
	}
}

func TestWriterApplyThresholdsDropsUncheckedField(t *testing.T) {
	w, fa, ft, _ := newTestWriter()
	ch := assistant.Change{
		Tool: "set_thresholds", Kind: "rules", Input: json.RawMessage(`{"metric":"cpu","warn":0.9,"critical":0.99}`),
		Rows: []assistant.ChangeRow{
			{ID: "r1", Field: "thresholds.cpuCritical"},
			{ID: "r2", Field: "thresholds.cpuWarn"},
		},
	}
	ap, err := w.Apply(context.Background(), testActor, ch, []string{"r1"})
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	if err := json.Unmarshal(ft.inputs[0], &got); err != nil {
		t.Fatal(err)
	}
	if _, has := got["warn"]; has || got["critical"] != 0.99 || got["metric"] != "cpu" {
		t.Fatalf("input = %v", got)
	}
	if fa.edits != 1 || ap.BackupID != fa.backup {
		t.Fatalf("edits %d backup %v", fa.edits, ap.BackupID)
	}

	// Other tools cannot drop a row.
	ch.Tool, ch.Input = "ignore_process", json.RawMessage(`{"name":"x"}`)
	_, err = w.Apply(context.Background(), testActor, ch, []string{"r1"})
	var ce *codedError
	if !errors.As(err, &ce) || ce.Status != http.StatusBadRequest {
		t.Fatalf("split of ignore_process: %v", err)
	}
}

func TestWriterUndo(t *testing.T) {
	w, fa, _, _ := newTestWriter()
	backup := uuid.New()
	rules := assistant.Change{Tool: "set_thresholds", Kind: "rules"}
	if err := w.Undo(context.Background(), testActor, rules, assistant.Applied{BackupID: backup}); err != nil {
		t.Fatal(err)
	}
	if len(fa.restores) != 1 || fa.restores[0] != backup || fa.modes[0] != actions.RestoreIfUnchanged {
		t.Fatalf("restore = %v %v", fa.restores, fa.modes)
	}

	fa.restoreEr = &actions.ConflictError{Targets: []string{"org"}}
	err := w.Undo(context.Background(), testActor, rules, assistant.Applied{BackupID: backup})
	var he *echo.HTTPError
	if !errors.As(err, &he) || he.Code != http.StatusConflict || !strings.Contains(he.Message.(string), "org") {
		t.Fatalf("conflict = %v", err)
	}

	id := uuid.New()
	in := json.RawMessage(`{"alert_id":"` + id.String() + `"}`)
	ack := assistant.Change{Tool: "ack_alert", Kind: "alerts", Input: in}
	ap, err := w.Apply(context.Background(), testActor, ack, nil)
	if err != nil || len(ap.Inverse) == 0 {
		t.Fatalf("apply ack: %+v %v", ap, err)
	}
	if err := w.Undo(context.Background(), testActor, ack, ap); err != nil {
		t.Fatal(err)
	}
	if len(fa.marks) != 2 || fa.marks[0].Undo || !fa.marks[1].Undo || fa.marks[1].Kind != actions.ActAck {
		t.Fatalf("marks = %+v", fa.marks)
	}
	for _, a := range fa.actors {
		if a.Client != store.ClientAI || a.Device != "assistant" {
			t.Fatalf("actor = %+v", a)
		}
	}
	if slices.Contains(fa.restores, uuid.Nil) {
		t.Fatal("a nil backup must not restore")
	}
}

type fakeWriterScans struct {
	reqs   []wire.DiskScanRequest
	nodes  []uuid.UUID
	active bool
}

func (f *fakeWriterScans) Request(_ context.Context, org, node uuid.UUID, req wire.DiskScanRequest) (scan.Job, error) {
	f.reqs, f.nodes = append(f.reqs, req), append(f.nodes, node)
	j := scan.Job{ID: uuid.New(), OrgID: org, NodeID: node, State: scan.StateQueued, Root: req.Root}
	if f.active {
		return j, scan.ErrActive
	}
	return j, nil
}

func newScanWriter(allow bool, fs writerScans) (*assistantWriter, store.Node) {
	return newScanWriterWith(allow, &fakeWriterTools{}, fs)
}

func newScanWriterWith(allow bool, tools *fakeWriterTools, fs writerScans) (*assistantWriter, store.Node) {
	n := store.Node{ID: uuid.New(), DisplayName: "web-1", AllowDiskScan: allow}
	return newAssistantWriter(&fakeWriterActions{}, tools, &fakeSuggester{}, fakeHosts{n}, fs, nil), n
}

func TestWriterStartDiskScanRefresh(t *testing.T) {
	zero := 0.0
	want := wire.DiskScanRequest{Root: "/home/dev/work", MaxDepth: 4, MinBytes: 1000, MinFrac: &zero, RefreshOf: "~"}
	tools := &fakeWriterTools{scanReq: &want}
	fs := &fakeWriterScans{}
	w, n := newScanWriterWith(true, tools, fs)
	ctx := context.Background()
	in := json.RawMessage(`{"host":"web-1","path":"~/work"}`)
	ch, err := w.Plan(ctx, testActor, "start_disk_scan", in)
	if err != nil {
		t.Fatal(err)
	}
	row := assistant.ChangeRow{ID: "r1", Target: "web-1", Field: "disk scan", Old: "none", New: "refresh of /home/dev/work", Checked: true}
	if len(ch.Rows) != 1 || ch.Rows[0] != row || len(fs.reqs) != 0 || tools.scanIn[0].Path != "~/work" {
		t.Fatalf("change = %+v, requests = %d, inputs = %+v", ch, len(fs.reqs), tools.scanIn)
	}
	if _, err := w.Apply(ctx, testActor, ch, []string{"r1"}); err != nil {
		t.Fatal(err)
	}
	if len(fs.reqs) != 1 || fs.reqs[0].RefreshOf != "~" || fs.reqs[0].Root != "/home/dev/work" || fs.reqs[0].MinFrac == nil || *fs.reqs[0].MinFrac != 0 || fs.reqs[0].MaxDepth != 4 || fs.nodes[0] != n.ID {
		t.Fatalf("requests = %+v", fs.reqs)
	}
}

func TestWriterStartDiskScan(t *testing.T) {
	fs := &fakeWriterScans{}
	w, n := newScanWriter(true, fs)
	ctx := context.Background()
	in := json.RawMessage(`{"host":"web-1","root":"~/work"}`)
	ch, err := w.Plan(ctx, testActor, "start_disk_scan", in)
	if err != nil {
		t.Fatal(err)
	}
	want := assistant.ChangeRow{ID: "r1", Target: "web-1", Field: "disk scan", Old: "none", New: "scan of ~/work", Checked: true}
	if ch.Kind != "alerts" || ch.MinRole != store.RoleMember || ch.Backup || len(ch.Rows) != 1 || ch.Rows[0] != want || len(fs.reqs) != 0 {
		t.Fatalf("change = %+v, requests = %d", ch, len(fs.reqs))
	}
	def, err := w.Plan(ctx, testActor, "start_disk_scan", json.RawMessage(`{"host":"web-1"}`))
	if err != nil || def.Rows[0].New != "scan of the default folder" {
		t.Fatalf("default: %+v %v", def, err)
	}

	ap, err := w.Apply(ctx, testActor, ch, []string{"r1"})
	if err != nil || len(ap.Inverse) != 0 {
		t.Fatalf("apply: %+v %v", ap, err)
	}
	if len(fs.reqs) != 1 || fs.reqs[0] != (wire.DiskScanRequest{Root: "~/work"}) || fs.nodes[0] != n.ID {
		t.Fatalf("requests = %+v", fs.reqs)
	}

	// A scan cannot be undone.
	err = w.Undo(ctx, testActor, ch, ap)
	var ce *codedError
	if !errors.As(err, &ce) || ce.Status != http.StatusConflict || ce.Message != "This change cannot be undone." {
		t.Fatalf("undo = %v", err)
	}

	// A scan that runs already is not an error.
	fs.active = true
	if ap, err = w.Apply(ctx, testActor, ch, []string{"r1"}); err != nil || len(ap.Inverse) != 0 {
		t.Fatalf("active: %+v %v", ap, err)
	}
}

func TestWriterStartDiskScanIncremental(t *testing.T) {
	fs := &fakeWriterScans{}
	tools := &fakeWriterTools{scanReq: &wire.DiskScanRequest{Root: "/", Mode: "incremental"}}
	w, _ := newScanWriterWith(true, tools, fs)
	ch, err := w.Plan(context.Background(), testActor, "start_disk_scan", json.RawMessage(`{"host":"web-1","root":"/","mode":"incremental"}`))
	if err != nil {
		t.Fatal(err)
	}
	if len(ch.Rows) != 1 || ch.Rows[0].New != "incremental scan of /" || tools.scanIn[0].Mode != "incremental" {
		t.Fatalf("change = %+v, inputs = %+v", ch, tools.scanIn)
	}
}

func TestWriterStartDiskScanRefused(t *testing.T) {
	in := json.RawMessage(`{"host":"web-1"}`)
	ctx := context.Background()

	fs := &fakeWriterScans{}
	w, _ := newScanWriter(false, fs)
	_, err := w.Plan(ctx, testActor, "start_disk_scan", in)
	if err == nil || !strings.Contains(err.Error(), "disk scans are off for host web-1") {
		t.Fatalf("plan with the host switch off: %v", err)
	}
	ch := assistant.Change{Tool: "start_disk_scan", Kind: "alerts", Input: in}
	var ce *codedError
	if _, err = w.Apply(ctx, testActor, ch, nil); !errors.As(err, &ce) || ce.Status != http.StatusBadRequest || len(fs.reqs) != 0 {
		t.Fatalf("apply with the host switch off: %v", err)
	}

	w, _ = newScanWriter(true, nil)
	if _, err = w.Plan(ctx, testActor, "start_disk_scan", in); err == nil || err.Error() != "disk scans are off" {
		t.Fatalf("plan with no scan manager: %v", err)
	}
	if _, err = w.Apply(ctx, testActor, ch, nil); !errors.As(err, &ce) || ce.Message != "disk scans are off" {
		t.Fatalf("apply with no scan manager: %v", err)
	}
}

type fakeWriterCleanup struct {
	plan     cleanup.Plan
	same     bool
	reqs     []cleanup.Request
	dismiss  []uuid.UUID
	dismissE error
}

func (f *fakeWriterCleanup) Draft(context.Context, uuid.UUID, uuid.UUID, *uuid.UUID, cleanup.Selection) (cleanup.Plan, error) {
	return f.plan, nil
}

func (f *fakeWriterCleanup) Request(_ context.Context, _, _ uuid.UUID, r cleanup.Request) (cleanup.Plan, bool, error) {
	f.reqs = append(f.reqs, r)
	p := f.plan
	p.ID = uuid.New()
	return p, f.same, nil
}

func (f *fakeWriterCleanup) Dismiss(_ context.Context, _, id, _ uuid.UUID) (cleanup.Plan, error) {
	f.dismiss = append(f.dismiss, id)
	return cleanup.Plan{}, f.dismissE
}

func TestAssistantWriterCleanup(t *testing.T) {
	fc := &fakeWriterCleanup{plan: cleanup.Plan{Digest: "abc", TotalBytes: 1_500_000_000, Items: []cleanup.Item{{ID: "x/1"}, {ID: "x/2"}}}}
	n := store.Node{ID: uuid.New(), DisplayName: "web-1"}
	w := newAssistantWriter(&fakeWriterActions{}, &fakeWriterTools{}, &fakeSuggester{}, fakeHosts{n}, nil, fc)
	ctx := context.Background()
	in := json.RawMessage(`{"host":"web-1","item_ids":["x/1","x/2"],"digest":"abc"}`)
	ch, err := w.Plan(ctx, testActor, "request_cleanup_approval", in)
	if err != nil {
		t.Fatal(err)
	}
	row := assistant.ChangeRow{ID: "r1", Target: "web-1", Field: "cleanup plan", Old: "none", New: "ask admins to approve 2 items, 1.5 GB", Checked: true}
	if len(ch.Rows) != 1 || ch.Rows[0] != row || ch.Kind != "alerts" || len(fc.reqs) != 0 {
		t.Fatalf("change = %+v", ch)
	}
	if _, err := w.Plan(ctx, testActor, "request_cleanup_approval", json.RawMessage(`{"host":"web-1","item_ids":["x/1"],"digest":"old"}`)); err == nil || !strings.Contains(err.Error(), "Make the plan again") {
		t.Fatalf("wrong digest: %v", err)
	}

	ap, err := w.Apply(ctx, testActor, ch, []string{"r1"})
	if err != nil || ap.PlanID == uuid.Nil || len(fc.reqs) != 1 || fc.reqs[0].Source != cleanup.SourceAI || *fc.reqs[0].By != testActor.UserID {
		t.Fatalf("apply: %+v, %v, requests %+v", ap, err, fc.reqs)
	}
	if err := w.Undo(ctx, testActor, ch, ap); err != nil || len(fc.dismiss) != 1 || fc.dismiss[0] != ap.PlanID {
		t.Fatalf("undo: %v, dismiss %v", err, fc.dismiss)
	}
	fc.dismissE = cleanup.ErrFinal
	var ce *codedError
	if err := w.Undo(ctx, testActor, ch, ap); !errors.As(err, &ce) || ce.Status != http.StatusConflict || !strings.Contains(ce.Message, "An admin acted") {
		t.Fatalf("undo after an order: %v", err)
	}

	fc.same = true
	ap, err = w.Apply(ctx, testActor, ch, []string{"r1"})
	if err != nil || ap.PlanID != uuid.Nil {
		t.Fatalf("same: %+v, %v", ap, err)
	}
	if err := w.Undo(ctx, testActor, ch, ap); !errors.As(err, &ce) || ce.Status != http.StatusConflict {
		t.Fatalf("undo of a plan that was there: %v", err)
	}

	w = newAssistantWriter(&fakeWriterActions{}, &fakeWriterTools{}, &fakeSuggester{}, fakeHosts{n}, nil, nil)
	if _, err := w.Plan(ctx, testActor, "request_cleanup_approval", in); err == nil || err.Error() != "cleanup plans are off" {
		t.Fatalf("off: %v", err)
	}
}
