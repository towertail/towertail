package mcp

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	sdk "github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

type fakeScans struct {
	jobs    []scan.Job
	results map[uuid.UUID][]byte
	reqs    []wire.DiskScanRequest
	active  *scan.Job // Request gives this job and ErrActive
	err     error
	diffs   []scan.DiffQuery
	delta   scan.Delta
	diffErr error
}

func (f *fakeScans) Diff(_ context.Context, _, _ uuid.UUID, q scan.DiffQuery) (scan.Delta, error) {
	f.diffs = append(f.diffs, q)
	return f.delta, f.diffErr
}

func (f *fakeScans) Request(_ context.Context, org, node uuid.UUID, req wire.DiskScanRequest) (scan.Job, error) {
	f.reqs = append(f.reqs, req)
	if f.active != nil {
		return *f.active, scan.ErrActive
	}
	if f.err != nil {
		return scan.Job{}, f.err
	}
	j := scan.Job{ID: uuid.New(), OrgID: org, NodeID: node, State: scan.StateQueued, Root: req.Root, RefreshOf: req.RefreshOf, Mode: req.Mode, CreatedTS: now}
	f.jobs = append(f.jobs, j)
	return j, nil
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

func (f *fakeScans) Get(_ context.Context, id uuid.UUID) (scan.Job, error) {
	for _, j := range f.jobs {
		if j.ID == id {
			return j, nil
		}
	}
	return scan.Job{}, store.ErrNotFound
}

func (f *fakeScans) Result(_ context.Context, id uuid.UUID) ([]byte, error) {
	return f.results[id], nil
}

// scanFixture gives a gzip result with 25 files below /var, a small-files
// node and one folder with children.
func scanFixture(t *testing.T) []byte {
	t.Helper()
	var files []schema.ScanNode
	for i := 1; i <= 25; i++ {
		files = append(files, schema.ScanNode{N: fmt.Sprintf("f%02d", i), B: int64(i * 10), F: true})
	}
	files = append(files, schema.ScanNode{N: "(small)", B: 5000, O: true})
	res := schema.ScanResult{
		T: schema.ScanLineResult, V: schema.ScanVersion, Root: "/", OS: "linux", ScannedBytes: 4000,
		FS:   &schema.ScanFS{Mount: "/", Total: 100, Used: 60, Free: 40},
		Tree: schema.ScanNode{N: "/", B: 4000, C: []schema.ScanNode{{N: "var", B: 3000, C: files}, {N: "tmp", B: 15}}},
		Recs: []schema.ScanRec{{ID: "r1", Group: "cache", Label: "Old logs", Path: "/var/log", Bytes: 99, Elevated: true}},
	}
	return gzipScan(t, res)
}

func gzipScan(t *testing.T, res schema.ScanResult) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	if err := json.NewEncoder(zw).Encode(res); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

// homeScan is a result with the root /home/dev (the home folder). work
// has a small-items node, and .cache/pip is a joined name.
func homeScan() schema.ScanResult {
	return schema.ScanResult{
		T: schema.ScanLineResult, V: schema.ScanVersion, Root: "/home/dev", OS: "linux", Home: "/home/dev", ScannedBytes: 1000,
		Limits: &schema.ScanLimits{MaxDepth: 6, MinBytes: 1000},
		Tree: schema.ScanNode{N: "/home/dev", B: 1000, C: []schema.ScanNode{
			{N: "work", B: 900, Cat: "code", C: []schema.ScanNode{
				{N: "docs", B: 100},
				{N: "app", B: 500, C: []schema.ScanNode{
					{N: "build", B: 200},
					{N: "src", B: 300, C: []schema.ScanNode{{N: "main.go", B: 300, F: true}}},
				}},
				{N: "(small)", B: 300, O: true},
			}},
			{N: ".cache/pip", B: 100, C: []schema.ScanNode{{N: "wheels", B: 100}}},
		}},
	}
}

func names(es []ScanEntry) []string {
	var out []string
	for _, e := range es {
		out = append(out, e.Name)
	}
	return out
}

func doneJob(org, node uuid.UUID, ago time.Duration, root, refreshOf string) scan.Job {
	return scan.Job{ID: uuid.New(), OrgID: org, NodeID: node, State: scan.StateDone, Root: root, RefreshOf: refreshOf, CreatedTS: now.Add(-ago)}
}

func TestDiskScansFolder(t *testing.T) {
	f := newFake()
	node := f.nodes[0].ID
	full := doneJob(orgA, node, time.Hour, "~", "")
	// A refresh of the folder work, newer than the full scan.
	rs := schema.ScanResult{
		T: schema.ScanLineResult, V: schema.ScanVersion, Root: "/home/dev/work", OS: "linux", Home: "/home/dev",
		Tree: schema.ScanNode{N: "/home/dev/work", B: 50, C: []schema.ScanNode{{N: "app", B: 50, C: []schema.ScanNode{{N: "new", B: 50}}}}},
	}
	refresh := doneJob(orgA, node, time.Minute, "/home/dev/work", "~")
	scans := &fakeScans{
		jobs:    []scan.Job{refresh, full},
		results: map[uuid.UUID][]byte{full.ID: gzipScan(t, homeScan()), refresh.ID: gzipScan(t, rs)},
	}
	cs := connectOpts(t, f, tokenA(), func(o *Options) { o.Scans = scans })
	get := func(args map[string]any) DiskScansOut {
		args["host"] = "web-1"
		return decode[DiskScansOut](t, call(t, cs, "disk_scans", args))
	}

	t.Run("children largest first", func(t *testing.T) {
		out := get(map[string]any{"job_id": full.ID.String(), "path": "/home/dev/work"})
		fo := out.Result.Folder
		if fo == nil || fo.Path != "/home/dev/work" || fo.Bytes != 900 || fo.Category != "code" || fo.Truncated {
			t.Fatalf("folder = %+v", fo)
		}
		if got := strings.Join(names(fo.Children), ","); got != "app,(small),docs" {
			t.Fatalf("children = %s", got)
		}
		app, small := fo.Children[0], fo.Children[1]
		if app.Path != "/home/dev/work/app" || app.Bytes != 500 || len(app.Children) != 0 {
			t.Errorf("app = %+v", app)
		}
		if !small.Other || small.Path != "" {
			t.Errorf("small = %+v", small)
		}
		if out.Result.Top == nil || out.Result.JobID != full.ID.String() {
			t.Errorf("result = %+v", out.Result)
		}
	})
	t.Run("depth", func(t *testing.T) {
		fo := get(map[string]any{"job_id": full.ID.String(), "path": "/home/dev/work", "depth": 2}).Result.Folder
		app := fo.Children[0]
		if got := strings.Join(names(app.Children), ","); got != "src,build" || len(app.Children[0].Children) != 0 {
			t.Fatalf("app children = %s", got)
		}
		fo = get(map[string]any{"job_id": full.ID.String(), "path": "/home/dev/work", "depth": 3}).Result.Folder
		if src := fo.Children[0].Children[0]; len(src.Children) != 1 || !src.Children[0].File || src.Children[0].Path != "/home/dev/work/app/src/main.go" {
			t.Fatalf("src = %+v", src)
		}
		for _, d := range []int{4, -1} {
			args := map[string]any{"host": "web-1", "path": "/home/dev/work", "depth": d}
			if msg := failure(t, call(t, cs, "disk_scans", args)); !strings.Contains(msg, "depth must be from 1 to 3") {
				t.Fatalf("depth %d: %q", d, msg)
			}
		}
	})
	t.Run("joined name", func(t *testing.T) {
		fo := get(map[string]any{"job_id": full.ID.String(), "path": "/home/dev/.cache/pip"}).Result.Folder
		if fo == nil || fo.Path != "/home/dev/.cache/pip" || len(fo.Children) != 1 || fo.Children[0].Path != "/home/dev/.cache/pip/wheels" {
			t.Fatalf("folder = %+v", fo)
		}
		root := get(map[string]any{"job_id": full.ID.String(), "path": "/home/dev/"}).Result.Folder
		if root.Path != "/home/dev" || names(root.Children)[0] != "work" || root.Children[1].Name != ".cache/pip" || root.Children[1].Path != "/home/dev/.cache/pip" {
			t.Fatalf("root = %+v", root)
		}
	})
	t.Run("home", func(t *testing.T) {
		fo := get(map[string]any{"job_id": full.ID.String(), "path": "~/work/app"}).Result.Folder
		if fo == nil || fo.Path != "/home/dev/work/app" || fo.Bytes != 500 {
			t.Fatalf("folder = %+v", fo)
		}
		if fo := get(map[string]any{"job_id": full.ID.String(), "path": "~"}).Result.Folder; fo == nil || fo.Path != "/home/dev" {
			t.Fatalf("home = %+v", fo)
		}
	})
	t.Run("outside the tree", func(t *testing.T) {
		msg := failure(t, call(t, cs, "disk_scans", map[string]any{"host": "web-1", "job_id": full.ID.String(), "path": "/home/dev/work/app/src/lib"}))
		if !strings.Contains(msg, "deepest folder that the scan holds is /home/dev/work/app/src") || !strings.Contains(msg, "start_disk_scan") {
			t.Fatalf("text = %q", msg)
		}
		// A file and the small-items node are not folders.
		msg = failure(t, call(t, cs, "disk_scans", map[string]any{"host": "web-1", "job_id": full.ID.String(), "path": "/home/dev/work/app/src/main.go"}))
		if !strings.Contains(msg, "is /home/dev/work/app/src") {
			t.Fatalf("file: %q", msg)
		}
		msg = failure(t, call(t, cs, "disk_scans", map[string]any{"host": "web-1", "path": "/etc"}))
		if !strings.Contains(msg, "no finished disk scan holds /etc") || !strings.Contains(msg, "start_disk_scan") {
			t.Fatalf("no scan: %q", msg)
		}
		if msg := failure(t, call(t, cs, "disk_scans", map[string]any{"host": "web-1", "path": "work"})); !strings.Contains(msg, "absolute") {
			t.Fatalf("relative: %q", msg)
		}
	})
	t.Run("newest scan that holds the path", func(t *testing.T) {
		out := get(map[string]any{"path": "/home/dev/work/app"})
		r := out.Result
		if r.JobID != refresh.ID.String() || r.RefreshOf != "~" || r.Root != "/home/dev/work" || r.Folder == nil || r.Folder.Bytes != 50 {
			t.Fatalf("result = %+v", r)
		}
		if out.Jobs[0].RefreshOf != "~" || out.Jobs[1].RefreshOf != "" {
			t.Errorf("jobs = %+v", out.Jobs)
		}
		// The refresh does not hold this path: the full scan answers.
		r = get(map[string]any{"path": "/home/dev/.cache/pip"}).Result
		if r.JobID != full.ID.String() || r.Folder == nil {
			t.Fatalf("result = %+v", r)
		}
	})
	t.Run("no path", func(t *testing.T) {
		r := get(map[string]any{}).Result
		if r.JobID != full.ID.String() || r.RefreshOf != "" || r.Folder != nil {
			t.Fatalf("result = %+v", r)
		}
	})
}

func TestDiskScansFolderCaps(t *testing.T) {
	f := newFake()
	var dirs []schema.ScanNode
	for i := range 10 {
		var kids []schema.ScanNode
		for j := range 30 {
			kids = append(kids, schema.ScanNode{N: fmt.Sprintf("k%02d", j), B: int64(j + 1)})
		}
		dirs = append(dirs, schema.ScanNode{N: fmt.Sprintf("d%02d", i), B: int64(1000 - i), C: kids})
	}
	var many []schema.ScanNode
	for i := range 60 {
		many = append(many, schema.ScanNode{N: fmt.Sprintf("m%02d", i), B: int64(i + 1), F: true})
	}
	dirs = append(dirs, schema.ScanNode{N: "many", B: 10, C: many})
	res := schema.ScanResult{Root: "/", OS: "linux", Tree: schema.ScanNode{N: "/", B: 99999, C: dirs}}
	j := doneJob(orgA, f.nodes[0].ID, time.Hour, "", "")
	scans := &fakeScans{jobs: []scan.Job{j}, results: map[uuid.UUID][]byte{j.ID: gzipScan(t, res)}}
	cs := connectOpts(t, f, tokenA(), func(o *Options) { o.Scans = scans })
	fo := decode[DiskScansOut](t, call(t, cs, "disk_scans", map[string]any{"host": "web-1", "path": "/many"})).Result.Folder
	if len(fo.Children) != 50 || !fo.Truncated || fo.Children[0].Name != "m59" {
		t.Fatalf("children = %d, truncated = %v", len(fo.Children), fo.Truncated)
	}
	fo = decode[DiskScansOut](t, call(t, cs, "disk_scans", map[string]any{"host": "web-1", "path": "/", "depth": 2})).Result.Folder
	total := len(fo.Children)
	for _, c := range fo.Children {
		total += len(c.Children)
	}
	if len(fo.Children) != 11 || total != 200 || !fo.Truncated {
		t.Fatalf("children = %d, total = %d, truncated = %v", len(fo.Children), total, fo.Truncated)
	}
	fo = decode[DiskScansOut](t, call(t, cs, "disk_scans", map[string]any{"host": "web-1", "path": "/d00"})).Result.Folder
	if len(fo.Children) != 30 || fo.Truncated {
		t.Fatalf("children = %d, truncated = %v", len(fo.Children), fo.Truncated)
	}
}

func TestDiskScanDiffTool(t *testing.T) {
	f := newFake()
	node := f.nodes[0].ID
	// In the older scan, work/docs is larger and work/app/build is smaller.
	old := homeScan()
	work := &old.Tree.C[0]
	work.C[0].B, work.C[1].B, work.C[1].C[0].B = 150, 350, 50
	work.B, old.Tree.B = 800, 900
	tree, err := scan.Diff(old, homeScan(), "/home/dev/work", 2)
	if err != nil {
		t.Fatal(err)
	}
	from, to := doneJob(orgA, node, 25*time.Hour, "~", ""), doneJob(orgA, node, 0, "~", "")
	scans := &fakeScans{delta: scan.Delta{From: from, To: to, DeltaTree: tree}}
	cs := connectOpts(t, f, tokenA(), func(o *Options) { o.Scans = scans })

	out := decode[DiskScanDiffOut](t, call(t, cs, "disk_scan_diff", map[string]any{"host": "web-1", "from": "24h", "path": "/home/dev/work", "depth": 2}))
	if q := scans.diffs[0]; q != (scan.DiffQuery{Since: 24 * time.Hour, Path: "/home/dev/work", Depth: 2}) {
		t.Fatalf("query = %+v", q)
	}
	if out.HostID != node.String() || out.From.ID != from.ID.String() || out.To.ID != to.ID.String() || out.Path != "/home/dev/work" || out.Change != 100 {
		t.Fatalf("out = %+v", out)
	}
	var got []string
	for _, e := range out.Entries {
		got = append(got, fmt.Sprintf("%s:%d:%s:%d", e.Path, e.Depth, e.Status, e.Change))
	}
	want := "/home/dev/work/app:1:grew:150 /home/dev/work/app/build:2:grew:150 /home/dev/work/docs:1:shrank:-50"
	if strings.Join(got, " ") != want {
		t.Fatalf("entries = %v", got)
	}

	t.Run("from", func(t *testing.T) {
		scans.diffs = nil
		call(t, cs, "disk_scan_diff", map[string]any{"host": "web-1"})
		call(t, cs, "disk_scan_diff", map[string]any{"host": "web-1", "from": from.ID.String(), "to": to.ID.String()})
		if len(scans.diffs) != 2 || scans.diffs[0] != (scan.DiffQuery{}) || scans.diffs[1] != (scan.DiffQuery{From: from.ID, To: to.ID}) {
			t.Fatalf("queries = %+v", scans.diffs)
		}
	})
	t.Run("bad input", func(t *testing.T) {
		for _, args := range []map[string]any{
			{"from": "30m"}, {"from": "60d"}, {"from": "soon"}, {"to": "x"}, {"depth": 4}, {"path": "work"}, {"host": ""},
		} {
			if _, ok := args["host"]; !ok {
				args["host"] = "web-1"
			}
			if res := call(t, cs, "disk_scan_diff", args); !res.IsError {
				t.Errorf("%v: no tool error", args)
			}
		}
	})
	t.Run("errors", func(t *testing.T) {
		oldest := time.Date(2026, 12, 6, 9, 0, 0, 0, time.UTC)
		for _, tc := range []struct {
			err  error
			from string
			want string
		}{
			{&scan.NoBaseError{}, "", "no finished full disk scan"},
			{&scan.NoBaseError{Root: "/", Since: 7 * 24 * time.Hour, Oldest: oldest}, "7d", "No scan of / from 7d before the newest scan. The oldest is from Dec 6 09:00 UTC. Use from: previous."},
			{&scan.NoBaseError{Root: "/", Oldest: oldest}, "", "only one finished full scan of /"},
			{store.ErrNotFound, "", "disk scan not found"},
			{scan.ErrRootMismatch, "", "other roots"},
			{scan.ErrPathNotInScan, "", "neither scan holds"},
		} {
			scans.diffErr = tc.err
			msg := failure(t, call(t, cs, "disk_scan_diff", map[string]any{"host": "web-1", "from": tc.from}))
			if !strings.Contains(msg, tc.want) {
				t.Errorf("%v: %q", tc.err, msg)
			}
		}
	})
}

func TestDiskScansTool(t *testing.T) {
	f := newFake()
	node := f.nodes[0].ID
	var jobs []scan.Job
	done := uuid.New()
	// The store gives the newest job first.
	for i := range 7 {
		j := scan.Job{ID: uuid.New(), OrgID: orgA, NodeID: node, State: scan.StateFailed, Root: "/", CreatedTS: now.Add(-time.Duration(i) * time.Hour), Error: "x"}
		if i == 0 {
			j.State, j.Error = scan.StateRunning, ""
		}
		if i == 2 {
			j.ID, j.State, j.Error = done, scan.StateDone, ""
			fin := j.CreatedTS.Add(time.Minute)
			j.FinishedTS, j.ResultBytes = &fin, 1234
		}
		jobs = append(jobs, j)
	}
	other := scan.Job{ID: uuid.New(), OrgID: uuid.New(), NodeID: node, State: scan.StateDone}
	scans := &fakeScans{jobs: append(jobs, other), results: map[uuid.UUID][]byte{done: scanFixture(t)}}
	cs := connectOpts(t, f, tokenA(), func(o *Options) { o.Scans = scans })

	out := decode[DiskScansOut](t, call(t, cs, "disk_scans", map[string]any{"host": "web-1"}))
	if len(out.Jobs) != 5 || out.Jobs[0].State != "running" || out.Jobs[2].ID != done.String() || out.Jobs[2].Finished == "" || out.Jobs[2].ResultBytes != 1234 {
		t.Fatalf("jobs = %+v", out.Jobs)
	}
	r := out.Result
	if r == nil || r.JobID != done.String() || r.Root != "/" || r.FS == nil || r.FS.Free != 40 || r.ScannedBytes != 4000 {
		t.Fatalf("result = %+v", r)
	}
	if len(r.Top) != 20 || r.Top[0] != (ScanPath{"/var/f25", 250}) || r.Top[19].Path != "/var/f06" {
		t.Fatalf("top = %+v", r.Top)
	}
	for _, p := range r.Top {
		if p.Path == "/tmp" || strings.Contains(p.Path, "small") {
			t.Errorf("top has %q", p.Path)
		}
	}
	if len(r.Recs) != 1 || r.Recs[0].Label != "Old logs" || !r.Recs[0].Elevated {
		t.Errorf("recs = %+v", r.Recs)
	}

	t.Run("job id", func(t *testing.T) {
		out := decode[DiskScansOut](t, call(t, cs, "disk_scans", map[string]any{"host": "web-1", "job_id": done.String()}))
		if out.Result == nil || out.Result.JobID != done.String() {
			t.Fatalf("result = %+v", out.Result)
		}
		res := call(t, cs, "disk_scans", map[string]any{"host": "web-1", "job_id": jobs[0].ID.String()})
		if !res.IsError || !strings.Contains(text(res), "not done") {
			t.Fatalf("running job: text = %q", text(res))
		}
	})
	t.Run("other org", func(t *testing.T) {
		res := call(t, cs, "disk_scans", map[string]any{"host": "web-1", "job_id": other.ID.String()})
		if !res.IsError || text(res) != "disk scan not found" {
			t.Fatalf("IsError = %v, text = %q", res.IsError, text(res))
		}
		res = call(t, cs, "disk_scans", map[string]any{"host": "web-1", "job_id": uuid.NewString()})
		if !res.IsError || text(res) != "disk scan not found" {
			t.Fatalf("unknown job: text = %q", text(res))
		}
	})
	t.Run("no done job", func(t *testing.T) {
		out := decode[DiskScansOut](t, call(t, cs, "disk_scans", map[string]any{"host": "db-1"}))
		if len(out.Jobs) != 0 || out.Result != nil {
			t.Fatalf("out = %+v", out)
		}
	})
	t.Run("scans off", func(t *testing.T) {
		cs := connect(t, f, tokenA())
		res := call(t, cs, "disk_scans", map[string]any{"host": "web-1"})
		if !res.IsError || text(res) != "disk scans are off" {
			t.Fatalf("IsError = %v, text = %q", res.IsError, text(res))
		}
	})
	t.Run("host", func(t *testing.T) {
		if res := call(t, cs, "disk_scans", map[string]any{"host": ""}); !res.IsError || !strings.Contains(text(res), "host is required") {
			t.Fatalf("text = %q", text(res))
		}
	})
}

// scanEnv gives a write env with disk scans on for web-1 and off for db-1.
func scanEnv(t *testing.T, ai store.AIChanges) (*writeEnv, *fakeScans) {
	t.Helper()
	e := newWriteEnv(t, ai)
	web := e.web
	web.Kind, web.Enabled, web.AllowDiskScan = "ssh", true, true
	if err := e.st.PutNode(t.Context(), orgA, web); err != nil {
		t.Fatal(err)
	}
	fs := &fakeScans{}
	e.srv.scans = fs
	return e, fs
}

func TestStartDiskScanTool(t *testing.T) {
	e, fs := scanEnv(t, store.AIChangesAlerts)
	out := decode[StartDiskScanOut](t, call(t, e.member(t), "start_disk_scan", map[string]any{"host": "web-1", "root": " ~ "}))
	if out.Host != "web-1" || out.HostID != e.web.ID.String() || out.Active || out.Job.State != "queued" || out.Job.Root != "~" {
		t.Fatalf("out = %+v", out)
	}
	if len(fs.reqs) != 1 || fs.reqs[0] != (wire.DiskScanRequest{Root: "~"}) {
		t.Fatalf("requests = %+v", fs.reqs)
	}
	f := fieldOf(out.Change, "disk_scan")
	if len(out.Change.Targets) != 1 || out.Change.Targets[0].Kind != "host" || f == nil || f.Target != e.web.ID.String() || f.After != out.Job.ID || out.Change.BackupID != "" {
		t.Fatalf("change = %+v", out.Change)
	}

	t.Run("default root", func(t *testing.T) {
		out := decode[StartDiskScanOut](t, call(t, e.member(t), "start_disk_scan", map[string]any{"host": e.web.ID.String()}))
		if out.Job.Root != "" || fs.reqs[len(fs.reqs)-1] != (wire.DiskScanRequest{}) {
			t.Fatalf("out = %+v, requests = %+v", out, fs.reqs)
		}
	})
	t.Run("scan active", func(t *testing.T) {
		run := scan.Job{ID: uuid.New(), OrgID: orgA, NodeID: e.web.ID, State: scan.StateRunning, Root: "/", CreatedTS: now}
		fs.active = &run
		defer func() { fs.active = nil }()
		res := call(t, e.member(t), "start_disk_scan", map[string]any{"host": "web-1"})
		if res.IsError {
			t.Fatalf("tool error: %s", text(res))
		}
		out := decode[StartDiskScanOut](t, res)
		if !out.Active || out.Job.ID != run.ID.String() || out.Job.State != "running" {
			t.Fatalf("out = %+v", out)
		}
	})
	t.Run("bad input", func(t *testing.T) {
		fs.err = fmt.Errorf("%w: root too long", scan.ErrBadInput)
		defer func() { fs.err = nil }()
		if msg := failure(t, call(t, e.member(t), "start_disk_scan", map[string]any{"host": "web-1"})); !strings.Contains(msg, "root too long") {
			t.Fatalf("text = %q", msg)
		}
	})
	t.Run("scans off for host", func(t *testing.T) {
		n := len(fs.reqs)
		msg := failure(t, call(t, e.member(t), "start_disk_scan", map[string]any{"host": "db-1"}))
		if !strings.Contains(msg, "disk scans are off for host db-1") || !strings.Contains(msg, "host settings") || len(fs.reqs) != n {
			t.Fatalf("text = %q, requests = %d", msg, len(fs.reqs))
		}
	})
	t.Run("sampler refuses scans", func(t *testing.T) {
		e.srv.allows = func(uuid.UUID, uuid.UUID) []string { return []string{"control"} }
		defer func() { e.srv.allows = nil }()
		n := len(fs.reqs)
		msg := failure(t, call(t, e.member(t), "start_disk_scan", map[string]any{"host": "web-1"}))
		if !strings.Contains(msg, "Turn them on in the Towertail app.") || len(fs.reqs) != n {
			t.Fatalf("text = %q, requests = %d", msg, len(fs.reqs))
		}
	})
	t.Run("host", func(t *testing.T) {
		if msg := failure(t, call(t, e.member(t), "start_disk_scan", map[string]any{"host": ""})); !strings.Contains(msg, "host is required") {
			t.Fatalf("text = %q", msg)
		}
		if msg := failure(t, call(t, e.member(t), "start_disk_scan", map[string]any{"host": "nope"})); !strings.Contains(msg, "not found") {
			t.Fatalf("unknown host: %q", msg)
		}
	})
	t.Run("rights", func(t *testing.T) {
		key := e.session(t, store.Token{ID: uuid.New(), OrgID: orgA, Kind: store.TokenKindAPI}, store.RoleAdmin)
		if msg := failure(t, call(t, key, "start_disk_scan", map[string]any{"host": "web-1"})); !strings.Contains(msg, "API key") {
			t.Fatalf("api key: %q", msg)
		}
		_, _, err := e.srv.startDiskScan(ctxOf(store.Token{OrgID: orgA, Kind: store.TokenKindAPI}, store.RoleAdmin), nil, StartDiskScanIn{Host: "web-1"})
		if !errors.Is(err, ErrNoScope) {
			t.Fatalf("api key error = %v, want ErrNoScope", err)
		}
		viewer := e.session(t, e.token(alertsScope...), store.RoleViewer)
		if msg := failure(t, call(t, viewer, "start_disk_scan", map[string]any{"host": "web-1"})); !strings.Contains(msg, "Your role is viewer") {
			t.Fatalf("viewer: %q", msg)
		}
	})
}

func TestStartDiskScanChangesByAIOff(t *testing.T) {
	e, fs := scanEnv(t, store.AIChangesOff)
	msg := failure(t, call(t, e.member(t), "start_disk_scan", map[string]any{"host": "web-1"}))
	if !strings.Contains(msg, "Changes by AI is off") || len(fs.reqs) != 0 {
		t.Fatalf("text = %q, requests = %d", msg, len(fs.reqs))
	}
}

func TestStartDiskScanScansNil(t *testing.T) {
	e, _ := scanEnv(t, store.AIChangesAlerts)
	e.srv.scans = nil
	if msg := failure(t, call(t, e.member(t), "start_disk_scan", map[string]any{"host": "web-1"})); msg != "disk scans are off" {
		t.Fatalf("text = %q", msg)
	}
}

func TestStartDiskScanPath(t *testing.T) {
	e, fs := scanEnv(t, store.AIChangesAlerts)
	full := doneJob(orgA, e.web.ID, time.Hour, "", "")
	refresh := doneJob(orgA, e.web.ID, time.Minute, "/home/dev/work", "~")
	rs := homeScan()
	rs.Root, rs.Tree.N = "/home/dev/work", "/home/dev/work"
	fs.jobs = []scan.Job{refresh, full}
	fs.results = map[uuid.UUID][]byte{full.ID: gzipScan(t, homeScan()), refresh.ID: gzipScan(t, rs)}
	last := func() wire.DiskScanRequest { return fs.reqs[len(fs.reqs)-1] }
	start := func(args map[string]any) StartDiskScanOut {
		args["host"] = "web-1"
		return decode[StartDiskScanOut](t, call(t, e.member(t), "start_disk_scan", args))
	}

	t.Run("refresh", func(t *testing.T) {
		out := start(map[string]any{"path": "/home/dev/work/app"})
		r := last()
		if r.Root != "/home/dev/work/app" || r.RefreshOf != "~" || r.MinFrac == nil || *r.MinFrac != 0 || r.MinBytes != 1000 || r.MaxDepth != 4 {
			t.Fatalf("request = %+v", r)
		}
		if out.Job.RefreshOf != "~" || out.Job.Root != "/home/dev/work/app" {
			t.Fatalf("job = %+v", out.Job)
		}
	})
	t.Run("home", func(t *testing.T) {
		start(map[string]any{"path": "~/.cache/pip"})
		if r := last(); r.Root != "/home/dev/.cache/pip" || r.RefreshOf != "~" || r.MaxDepth != 4 {
			t.Fatalf("request = %+v", r)
		}
	})
	t.Run("given limits win", func(t *testing.T) {
		start(map[string]any{"path": "/home/dev/work/app", "max_depth": 9, "min_bytes": 77})
		if r := last(); r.RefreshOf != "~" || r.MaxDepth != 9 || r.MinBytes != 77 || r.MinFrac == nil {
			t.Fatalf("request = %+v", r)
		}
	})
	t.Run("root of the scan", func(t *testing.T) {
		start(map[string]any{"path": "~"})
		if r := last(); r.RefreshOf != "" || r.Root != "" || r.MinFrac != nil || r.MaxDepth != 0 {
			t.Fatalf("request = %+v", r)
		}
	})
	t.Run("not in a full scan", func(t *testing.T) {
		start(map[string]any{"path": "/etc"})
		if r := last(); r.Root != "/etc" || r.RefreshOf != "" || r.MinFrac != nil {
			t.Fatalf("request = %+v", r)
		}
		// Only a refresh holds the path: a refresh is not a full scan.
		fs.jobs = []scan.Job{refresh}
		start(map[string]any{"path": "/home/dev/work/app", "max_depth": 2, "min_bytes": 5})
		if r := last(); r != (wire.DiskScanRequest{Root: "/home/dev/work/app", MaxDepth: 2, MinBytes: 5}) {
			t.Fatalf("request = %+v", r)
		}
	})
	t.Run("no scan", func(t *testing.T) {
		fs.jobs = nil
		out := start(map[string]any{"path": "/var/log"})
		if r := last(); r != (wire.DiskScanRequest{Root: "/var/log"}) || out.Job.RefreshOf != "" {
			t.Fatalf("request = %+v", r)
		}
	})
	t.Run("limits of the tool", func(t *testing.T) {
		n := len(fs.reqs)
		for args, want := range map[string]string{
			`{"root":"/a","path":"/b"}`: "root or path",
			`{"max_depth":21}`:          "max_depth must be from 1 to 20",
			`{"max_depth":-1}`:          "max_depth must be from 1 to 20",
			`{"min_bytes":-1}`:          "min_bytes",
			`{"path":"rel/x"}`:          "absolute",
		} {
			in := map[string]any{"host": "web-1"}
			if err := json.Unmarshal([]byte(args), &in); err != nil {
				t.Fatal(err)
			}
			in["host"] = "web-1"
			if msg := failure(t, call(t, e.member(t), "start_disk_scan", in)); !strings.Contains(msg, want) {
				t.Errorf("%s: text = %q", args, msg)
			}
		}
		if len(fs.reqs) != n {
			t.Errorf("requests = %d, want %d", len(fs.reqs), n)
		}
	})
}

func TestStartDiskScanMode(t *testing.T) {
	e, fs := scanEnv(t, store.AIChangesAlerts)
	start := func(args map[string]any) *sdk.CallToolResult {
		args["host"] = "web-1"
		return call(t, e.member(t), "start_disk_scan", args)
	}
	out := decode[StartDiskScanOut](t, start(map[string]any{"root": "/", "mode": "incremental"}))
	if r := fs.reqs[len(fs.reqs)-1]; r != (wire.DiskScanRequest{Root: "/", Mode: "incremental"}) {
		t.Fatalf("request = %+v", r)
	}
	if out.Job.Mode != "incremental" {
		t.Fatalf("job = %+v", out.Job)
	}

	full := doneJob(orgA, e.web.ID, time.Hour, "", "")
	fs.jobs = []scan.Job{full}
	fs.results = map[uuid.UUID][]byte{full.ID: gzipScan(t, homeScan())}
	n := len(fs.reqs)
	if msg := failure(t, start(map[string]any{"path": "/home/dev/work/app", "mode": "incremental"})); !strings.Contains(msg, "refresh of a folder") {
		t.Fatalf("refresh: text = %q", msg)
	}
	if msg := failure(t, start(map[string]any{"mode": "fast"})); !strings.Contains(msg, "full or incremental") {
		t.Fatalf("bad mode: text = %q", msg)
	}
	if len(fs.reqs) != n {
		t.Fatalf("requests = %d, want %d", len(fs.reqs), n)
	}
	// The root of the scan is no refresh, so incremental works.
	start(map[string]any{"path": "~", "mode": "incremental"})
	if r := fs.reqs[len(fs.reqs)-1]; r.Mode != "incremental" || r.RefreshOf != "" {
		t.Fatalf("root: request = %+v", r)
	}

	for err, want := range map[error]string{scan.ErrPlan: "paid plan", scan.ErrSamplerOld: "update the sampler"} {
		fs.err = err
		msg := failure(t, start(map[string]any{"mode": "incremental"}))
		if !strings.Contains(msg, want) || !strings.Contains(msg, "mode full") {
			t.Errorf("%v: text = %q", err, msg)
		}
	}
}

func TestDiskScansIncremental(t *testing.T) {
	f := newFake()
	node := f.nodes[0].ID
	j := doneJob(orgA, node, time.Hour, "/", "")
	fin := now
	j.FinishedTS, j.Mode, j.Ran, j.Fallback = &fin, "incremental", "full", "index_old"
	j.Incremental = &wire.DiskScanIncremental{BaseTS: "2026-12-02T09:00:00.000Z", Source: "mtime", DirsChecked: 9, DirsRead: 2, FilesChecked: 3, Fallback: "index_old"}
	scans := &fakeScans{jobs: []scan.Job{j}, results: map[uuid.UUID][]byte{j.ID: scanFixture(t)}}
	cs := connectOpts(t, f, tokenA(), func(o *Options) { o.Scans = scans })
	out := decode[DiskScansOut](t, call(t, cs, "disk_scans", map[string]any{"host": "web-1"}))
	if got := out.Jobs[0]; got.Mode != "full" || got.Fallback != "index_old" {
		t.Fatalf("job = %+v", got)
	}
	r := out.Result
	want := ScanIncrementalOut{BaseTS: "2026-12-02T09:00:00.000Z", DirsChecked: 9, DirsRead: 2, FilesChecked: 3, Fallback: "index_old"}
	if r == nil || r.Mode != "full" || r.Incremental == nil || *r.Incremental != want {
		t.Fatalf("result = %+v", r)
	}
}
