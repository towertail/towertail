package scan

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"
)

var update = flag.Bool("update", false, "write the golden files again")

func dir(name string, b int64, kids ...schema.ScanNode) schema.ScanNode {
	return schema.ScanNode{N: name, B: b, C: kids}
}

func file(name string, b int64) schema.ScanNode { return schema.ScanNode{N: name, B: b, F: true} }

func small(b int64) schema.ScanNode { return schema.ScanNode{N: "other", B: b, O: true} }

func result(root string, kids ...schema.ScanNode) schema.ScanResult {
	var b int64
	for _, k := range kids {
		b += k.B
	}
	return schema.ScanResult{T: schema.ScanLineResult, V: schema.ScanVersion, Root: root, OS: "linux", Home: "/home/dev", ScannedBytes: b, Tree: dir(root, b, kids...)}
}

func mustDiff(t *testing.T, from, to schema.ScanResult, path string, depth int) DeltaTree {
	t.Helper()
	d, err := Diff(from, to, path, depth)
	if err != nil {
		t.Fatal(err)
	}
	return d
}

// rows gives each entry as path:status:change, with + for an estimate.
func rows(es []DeltaEntry) string {
	var out []string
	for _, e := range es {
		s := fmt.Sprintf("%s:%s:%d", e.Path, e.Status, e.Change)
		if e.Estimate {
			s += "+"
		}
		out = append(out, s)
	}
	return strings.Join(out, " ")
}

func TestDiffGrowAndShrink(t *testing.T) {
	from := result("/", dir("var", 100), dir("srv", 500), dir("opt", 50))
	to := result("/", dir("var", 400), dir("srv", 100), dir("opt", 50))
	d := mustDiff(t, from, to, "", 0)
	if got := rows(d.Entries); got != "/srv:shrank:-400 /var:grew:300" {
		t.Fatalf("rows = %s", got)
	}
	if d.Root != "/" || d.Path != "/" || d.Change != -100 || d.Truncated {
		t.Fatalf("tree = %+v", d)
	}
	if e := d.Entries[0]; *e.FromBytes != 500 || *e.ToBytes != 100 || e.Depth != 1 || e.Name != "srv" {
		t.Fatalf("srv = %+v", e)
	}
}

func TestDiffNewAndGone(t *testing.T) {
	from := result("/", dir("var", 100, file("old.log", 60), dir("keep", 40)))
	to := result("/", dir("var", 140, dir("keep", 40), dir("new", 100)))
	d := mustDiff(t, from, to, "/var", 1)
	if got := rows(d.Entries); got != "/var/new:new:100 /var/old.log:gone:-60" {
		t.Fatalf("rows = %s", got)
	}
	n, g := d.Entries[0], d.Entries[1]
	if n.FromBytes != nil || *n.ToBytes != 100 || n.File || n.Estimate {
		t.Errorf("new = %+v", n)
	}
	if g.ToBytes != nil || *g.FromBytes != 60 || !g.File || g.Estimate {
		t.Errorf("gone = %+v", g)
	}
}

func TestDiffEstimateCut(t *testing.T) {
	from := result("/", dir("var", 100, dir("lib", 70), small(30)), dir("opt", 10))
	to := result("/", dir("var", 300, dir("lib", 70), dir("cache", 200, dir("x", 200)), small(30)), dir("opt", 90, dir("bin", 80), small(10)))
	d := mustDiff(t, from, to, "", 3)
	// The small-items node of var could hold cache. opt has no children in
	// from, so the sampler cut all of them. The child of a cut entry is an
	// estimate too.
	if got := rows(d.Entries); got != "/var:grew:200 /var/cache:new:200+ /var/cache/x:new:200+ /opt:grew:80 /opt/bin:new:80+" {
		t.Fatalf("rows = %s", got)
	}
}

func TestDiffJoinedNames(t *testing.T) {
	from := result("/", dir("a/b", 100, dir("c", 100)))
	to := result("/", dir("a", 150, dir("b", 150, dir("c", 120), dir("d", 30))))
	d := mustDiff(t, from, to, "", 3)
	if got := rows(d.Entries); got != "/a:grew:50 /a/b:grew:50 /a/b/d:new:30 /a/b/c:grew:20" {
		t.Fatalf("rows = %s", got)
	}
	// The path can end in the middle of a joined name.
	d = mustDiff(t, to, from, "/a", 1)
	if d.Path != "/a" || rows(d.Entries) != "/a/b:shrank:-50" {
		t.Fatalf("path /a: %s %s", d.Path, rows(d.Entries))
	}
}

func TestDiffUnscanned(t *testing.T) {
	from := result("/", dir("var", 100))
	to := result("/", dir("var", 150))
	from.FS = &schema.ScanFS{Mount: "/", Used: 1000}
	to.FS = &schema.ScanFS{Mount: "/", Used: 1200}
	d := mustDiff(t, from, to, "", 0)
	if d.FS == nil || *d.FS != (DeltaFS{Mount: "/", FromUsed: 1000, ToUsed: 1200, Change: 200}) {
		t.Fatalf("fs = %+v", d.FS)
	}
	if d.Unscanned == nil || *d.Unscanned != (DeltaPair{From: 900, To: 1050, Change: 150}) {
		t.Fatalf("unscanned = %+v", d.Unscanned)
	}

	from, to = result("/home/dev", dir("a", 1)), result("/home/dev", dir("a", 2))
	from.FS, to.FS = &schema.ScanFS{Mount: "/", Used: 10}, &schema.ScanFS{Mount: "/", Used: 20}
	if d := mustDiff(t, from, to, "", 0); d.FS == nil || d.Unscanned != nil {
		t.Fatalf("below the mount: fs = %+v, unscanned = %+v", d.FS, d.Unscanned)
	}
	to.FS = &schema.ScanFS{Mount: "/home", Used: 20}
	if d := mustDiff(t, from, to, "", 0); d.FS != nil {
		t.Fatalf("other mounts: fs = %+v", d.FS)
	}
}

func TestDiffRootMismatch(t *testing.T) {
	if _, err := Diff(result("/"), result("/Users/a"), "", 0); !errors.Is(err, ErrRootMismatch) {
		t.Fatalf("err = %v", err)
	}
	other := result("/")
	other.OS = "darwin"
	if _, err := Diff(result("/"), other, "", 0); !errors.Is(err, ErrRootMismatch) {
		t.Fatalf("other OS: err = %v", err)
	}
	win := func(root string, b int64) schema.ScanResult {
		r := result(root, dir("Users", b))
		r.OS = "windows"
		return r
	}
	d, err := Diff(win(`C:\`, 10), win(`c:\`, 30), `c:\users`, 1)
	if err != nil || d.Change != 20 || d.Path != `c:\Users` {
		t.Fatalf("windows: %+v %v", d, err)
	}
}

func TestDiffPath(t *testing.T) {
	from := result("/", dir("var", 100))
	to := result("/", dir("var", 100), dir("srv", 50, dir("app", 50)))
	d := mustDiff(t, from, to, "/srv", 1)
	if d.Path != "/srv" || d.Change != 50 || rows(d.Entries) != "/srv/app:new:50" {
		t.Fatalf("new folder: %+v", d)
	}
	if _, err := Diff(from, to, "/etc", 1); !errors.Is(err, ErrPathNotInScan) {
		t.Fatalf("err = %v", err)
	}
	for _, depth := range []int{-1, 4} {
		if _, err := Diff(from, to, "", depth); !errors.Is(err, ErrBadInput) {
			t.Fatalf("depth %d: err = %v", depth, err)
		}
	}
}

func TestDiffCaps(t *testing.T) {
	var a, b []schema.ScanNode
	for i := range 300 {
		var ka, kb []schema.ScanNode
		for j := range 5 {
			ka = append(ka, dir(fmt.Sprintf("k%d", j), 2))
			kb = append(kb, dir(fmt.Sprintf("k%d", j), int64(4+i)))
		}
		a = append(a, dir(fmt.Sprintf("d%03d", i), 10, ka...))
		b = append(b, dir(fmt.Sprintf("d%03d", i), int64(20+5*i), kb...))
	}
	d := mustDiff(t, result("/", a...), result("/", b...), "", 1)
	if len(d.Entries) != 50 || !d.Truncated || d.Entries[0].Name != "d299" {
		t.Fatalf("entries = %d, truncated = %v", len(d.Entries), d.Truncated)
	}
	d = mustDiff(t, result("/", dir("x", 10, a...)), result("/", dir("x", 20, b...)), "", 3)
	levels := map[int]int{}
	for _, e := range d.Entries {
		levels[e.Depth]++
	}
	if len(d.Entries) != 200 || !d.Truncated || levels[1] != 1 || levels[2] != 50 || levels[3] != 149 {
		t.Fatalf("entries = %d, levels = %v", len(d.Entries), levels)
	}
}

func TestDiffFixture(t *testing.T) {
	read := func(name string) schema.ScanResult {
		data, err := os.ReadFile("testdata/diff/" + name)
		if err != nil {
			t.Fatal(err)
		}
		var r schema.ScanResult
		if err := json.Unmarshal(data, &r); err != nil {
			t.Fatal(err)
		}
		return r
	}
	d := mustDiff(t, read("from.json"), read("to.json"), "", DiffMaxDepth)
	got, err := json.MarshalIndent(d.Wire(), "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	got = append(got, '\n')
	const path = "testdata/diff/want.json"
	if *update {
		if err := os.WriteFile(path, got, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	want, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Errorf("the diff differs from %s:\n%s", path, got)
	}
}

func TestDiffQueryParseFrom(t *testing.T) {
	id := uuid.New()
	for text, want := range map[string]DiffQuery{
		"":          {},
		"previous":  {},
		id.String(): {From: id},
		"24h":       {Since: 24 * time.Hour},
		"7d":        {Since: 7 * 24 * time.Hour},
		" 90m ":     {Since: 90 * time.Minute},
		"30d":       {Since: MaxDiffSpan},
	} {
		var q DiffQuery
		if err := q.ParseFrom(text); err != nil || q != want {
			t.Errorf("%q: %+v %v", text, q, err)
		}
	}
	for _, text := range []string{"59m", "31d", "x", "-1h", "1.5d"} {
		var q DiffQuery
		if err := q.ParseFrom(text); !errors.Is(err, ErrBadInput) {
			t.Errorf("%q: err = %v", text, err)
		}
	}
}
