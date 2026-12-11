package scan

import (
	"cmp"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/wire"
)

// Limits of a diff. The entry caps are the folder caps of disk_scans.
const (
	DiffMaxDepth    = 3
	diffMaxChildren = 50
	diffMaxEntries  = 200
)

var (
	// ErrRootMismatch is the error for two scans of other roots or OSes.
	ErrRootMismatch = errors.New("scan: the two scans have other roots")
	// ErrNoBase is the error when no scan to compare with exists.
	ErrNoBase = errors.New("scan: no older scan of the same root")
	// ErrPathNotInScan is the error for a path that neither scan holds.
	ErrPathNotInScan = errors.New("scan: path is not in the scans")
)

// NoBaseError is ErrNoBase with the facts for a message. Oldest is the
// finish time of the oldest done full scan of Root. It is zero when the
// node has no done full scan.
type NoBaseError struct {
	Root   string
	Since  time.Duration
	Oldest time.Time
}

func (e *NoBaseError) Error() string {
	if e.Oldest.IsZero() {
		return "scan: the node has no finished full scan"
	}
	return fmt.Sprintf("%v: the oldest scan of %s finished at %s", ErrNoBase, e.Root, e.Oldest.UTC().Format(time.RFC3339))
}

func (e *NoBaseError) Is(target error) bool { return target == ErrNoBase }

// DiffQuery selects the two jobs of a diff. To zero is the newest done
// full scan. From and Since zero is the previous done full scan of the same
// root. Since selects the newest done full scan of the same root that
// finished at or before the finish of To minus Since. Depth is 1 to 3; 0
// is 1.
type DiffQuery struct {
	From  uuid.UUID
	Since time.Duration
	To    uuid.UUID
	Path  string
	Depth int
}

// Limits of the since span in a request.
const (
	MinDiffSpan = time.Hour
	MaxDiffSpan = 30 * 24 * time.Hour
)

// ParseFrom sets From or Since from text: a job ID, "previous" or "" (the
// previous scan), or a span from 1h to 30d such as 90m, 24h or 7d.
func (q *DiffQuery) ParseFrom(text string) error {
	text = strings.TrimSpace(text)
	if text == "" || text == "previous" {
		return nil
	}
	if id, err := uuid.Parse(text); err == nil {
		q.From = id
		return nil
	}
	d, err := time.ParseDuration(text)
	if days, ok := strings.CutSuffix(text, "d"); ok {
		var n int
		n, err = strconv.Atoi(days)
		d = time.Duration(n) * 24 * time.Hour
	}
	if err != nil || d < MinDiffSpan || d > MaxDiffSpan {
		return fmt.Errorf("%w: from must be a scan job ID, previous, or a span from 1h to 30d such as 24h or 7d", ErrBadInput)
	}
	q.Since = d
	return nil
}

// DeltaStatus tells how an entry changed.
type DeltaStatus string

const (
	DeltaGrew   DeltaStatus = "grew"
	DeltaShrank DeltaStatus = "shrank"
	DeltaNew    DeltaStatus = "new"
	DeltaGone   DeltaStatus = "gone"
)

// DeltaEntry is one folder or file of a diff. FromBytes or ToBytes is nil
// when that tree does not hold the path. Estimate is true when that tree
// could have cut the path: its parent there has a small-items node or no
// children.
type DeltaEntry struct {
	Path      string
	Name      string
	Depth     int
	FromBytes *int64
	ToBytes   *int64
	Change    int64
	Status    DeltaStatus
	File      bool
	Estimate  bool
}

// DeltaFS is the used bytes of the file system on each side.
type DeltaFS struct {
	Mount            string
	FromUsed, ToUsed int64
	Change           int64
}

// DeltaPair is a size on each side and its change.
type DeltaPair struct {
	From, To, Change int64
}

// DeltaTree is the part of a diff that Diff computes. Change is the change
// of the folder at Path. Entries are in tree order: each level has the
// largest absolute change first, and the children of an entry come right
// after it. FS is nil when a side has no file system or the mounts differ.
// Unscanned is the space that no folder holds (fs.used minus
// scanned_bytes), only when the root is the mount point on both sides.
type DeltaTree struct {
	Root      string
	Path      string
	Change    int64
	FS        *DeltaFS
	Unscanned *DeltaPair
	Entries   []DeltaEntry
	Truncated bool
}

// Delta is a diff of two jobs.
type Delta struct {
	From, To Job
	DeltaTree
}

// Diff compares two scan results of one root. path is a folder, an
// absolute path or ~/... ; "" is the root. depth is the number of levels
// of entries, 1 to 3; 0 is 1.
func Diff(from, to schema.ScanResult, path string, depth int) (DeltaTree, error) {
	if depth == 0 {
		depth = 1
	}
	if depth < 1 || depth > DiffMaxDepth {
		return DeltaTree{}, fmt.Errorf("%w: depth must be from 1 to %d", ErrBadInput, DiffMaxDepth)
	}
	ft, tt := Tree{R: from}, Tree{R: to}
	if from.OS != to.OS || tt.fold(tt.dir(from.Tree.N)) != tt.fold(tt.dir(to.Tree.N)) {
		return DeltaTree{}, fmt.Errorf("%w: %s and %s", ErrRootMismatch, from.Tree.N, to.Tree.N)
	}
	start := deltaPair{from: rootSeg(from), to: rootSeg(to)}
	at := to.Tree.N
	if path != "" {
		f, fcut, fpath := ft.walk(path)
		t, tcut, tpath := tt.walk(path)
		if f == nil && t == nil {
			return DeltaTree{}, fmt.Errorf("%w: %s", ErrPathNotInScan, path)
		}
		start = deltaPair{from: f, to: t, fromCut: fcut, toCut: tcut}
		at = cmp.Or(tpath, fpath)
	}
	out := DeltaTree{Root: to.Tree.N, Path: at, Change: start.toBytes() - start.fromBytes()}
	if a, b := from.FS, to.FS; a != nil && b != nil && tt.fold(tt.dir(a.Mount)) == tt.fold(tt.dir(b.Mount)) {
		out.FS = &DeltaFS{Mount: b.Mount, FromUsed: a.Used, ToUsed: b.Used, Change: b.Used - a.Used}
		if tt.fold(tt.dir(b.Mount)) == tt.fold(tt.dir(to.Tree.N)) {
			f, t := a.Used-from.ScannedBytes, b.Used-to.ScannedBytes
			out.Unscanned = &DeltaPair{From: f, To: t, Change: t - f}
		}
	}
	out.Entries, out.Truncated = tt.entries(start, tt.dir(at), depth)
	return out, nil
}

// seg is one folder or file of a tree with joined names split into single
// segments. rest holds the segments of a joined name below this one.
type seg struct {
	node *schema.ScanNode
	rest []string
}

func rootSeg(r schema.ScanResult) *seg { return &seg{node: &r.Tree} }

func (s *seg) file() bool { return len(s.rest) == 0 && s.node.F }

// cut is true when the sampler could have left out children of s.
func (s *seg) cut() bool {
	if len(s.rest) > 0 || s.node.F {
		return false
	}
	return len(s.node.C) == 0 || slices.ContainsFunc(s.node.C, func(k schema.ScanNode) bool { return k.O })
}

// kids gives the children of s by name, without the small-items node.
func (s *seg) kids(sep string) []named {
	if len(s.rest) > 0 {
		return []named{{s.rest[0], &seg{node: s.node, rest: s.rest[1:]}}}
	}
	var out []named
	for i := range s.node.C {
		k := &s.node.C[i]
		if k.O {
			continue
		}
		parts := strings.Split(k.N, sep)
		out = append(out, named{parts[0], &seg{node: k, rest: parts[1:]}})
	}
	return out
}

type named struct {
	name string
	seg  *seg
}

// walk finds the segment at path. When the tree does not hold it, cut
// tells whether the tree could have cut it. spelled is the path as the
// tree spells it.
func (t Tree) walk(path string) (s *seg, cut bool, spelled string) {
	sep := t.Sep()
	root := t.dir(t.R.Tree.N)
	abs := t.dir(t.Expand(path))
	if !strings.HasPrefix(t.fold(abs), t.fold(root)) {
		return nil, false, ""
	}
	s, dir := rootSeg(t.R), root
	for _, name := range strings.Split(strings.Trim(abs[len(root):], sep), sep) {
		if name == "" {
			continue
		}
		kids := s.kids(sep)
		i := slices.IndexFunc(kids, func(k named) bool { return t.fold(k.name) == t.fold(name) })
		if i < 0 {
			return nil, s.cut(), ""
		}
		s, dir = kids[i].seg, dir+kids[i].name+sep
	}
	return s, false, strings.TrimSuffix(dir, sep)
}

// deltaPair is one path on both sides. A nil side does not hold the path.
// Then its cut flag tells whether that tree could have cut the path.
type deltaPair struct {
	from, to       *seg
	fromCut, toCut bool
}

func (p deltaPair) fromBytes() int64 {
	if p.from == nil {
		return 0
	}
	return p.from.node.B
}

func (p deltaPair) toBytes() int64 {
	if p.to == nil {
		return 0
	}
	return p.to.node.B
}

// children gives the pairs of the children by name. A child that one side
// does not hold gets the cut flag from its parent on that side.
func (p deltaPair) children(t Tree) map[string]*deltaPair {
	sep := t.Sep()
	out := map[string]*deltaPair{}
	names := map[string]string{}
	get := func(name string) *deltaPair {
		key := t.fold(name)
		c, ok := out[key]
		if !ok {
			c = &deltaPair{}
			out[key] = c
		}
		names[key] = name
		return c
	}
	if p.from != nil {
		for _, k := range p.from.kids(sep) {
			get(k.name).from = k.seg
		}
	}
	if p.to != nil {
		for _, k := range p.to.kids(sep) {
			get(k.name).to = k.seg
		}
	}
	res := make(map[string]*deltaPair, len(out))
	for key, c := range out {
		c.fromCut = c.from == nil && (p.from == nil && p.fromCut || p.from != nil && p.from.cut())
		c.toCut = c.to == nil && (p.to == nil && p.toCut || p.to != nil && p.to.cut())
		res[names[key]] = c
	}
	return res
}

// deltaNode is an entry and its children before the flat list.
type deltaNode struct {
	e    DeltaEntry
	kids []*deltaNode
}

// entries fills the levels in order, so a large folder cannot use all the
// entries of the levels below it. Then it gives them in tree order.
func (t Tree) entries(start deltaPair, dir string, depth int) ([]DeltaEntry, bool) {
	type todo struct {
		p     deltaPair
		dir   string
		into  *[]*deltaNode
		level int
	}
	var top []*deltaNode
	left, truncated := diffMaxEntries, false
	queue := []todo{{start, dir, &top, 1}}
	for len(queue) > 0 {
		q := queue[0]
		queue = queue[1:]
		var rows []*deltaNode
		pairs := map[*deltaNode]*deltaPair{}
		for name, c := range q.p.children(t) {
			e := DeltaEntry{Path: q.dir + name, Name: name, Depth: q.level, Change: c.toBytes() - c.fromBytes()}
			if e.Change == 0 {
				continue
			}
			switch {
			case c.from == nil:
				e.Status, e.Estimate = DeltaNew, c.fromCut
			case c.to == nil:
				e.Status, e.Estimate = DeltaGone, c.toCut
			case e.Change > 0:
				e.Status = DeltaGrew
			default:
				e.Status = DeltaShrank
			}
			if c.from != nil {
				b := c.from.node.B
				e.FromBytes, e.File = &b, c.from.file()
			}
			if c.to != nil {
				b := c.to.node.B
				e.ToBytes, e.File = &b, c.to.file()
			}
			n := &deltaNode{e: e}
			rows = append(rows, n)
			pairs[n] = c
		}
		slices.SortFunc(rows, func(a, b *deltaNode) int {
			return cmp.Or(cmp.Compare(magnitude(b.e.Change), magnitude(a.e.Change)), strings.Compare(a.e.Name, b.e.Name))
		})
		take := min(len(rows), diffMaxChildren, left)
		if take < len(rows) {
			truncated = true
		}
		left -= take
		*q.into = rows[:take]
		if q.level >= depth {
			continue
		}
		for _, n := range rows[:take] {
			if !n.e.File {
				queue = append(queue, todo{*pairs[n], n.e.Path + t.Sep(), &n.kids, q.level + 1})
			}
		}
	}
	out := []DeltaEntry{}
	var flat func([]*deltaNode)
	flat = func(ns []*deltaNode) {
		for _, n := range ns {
			out = append(out, n.e)
			flat(n.kids)
		}
	}
	flat(top)
	return out, truncated
}

func magnitude(v int64) int64 {
	if v < 0 {
		return -v
	}
	return v
}

// Wire gives the computed part of a diff as the app sees it.
func (t DeltaTree) Wire() wire.DiskScanDelta {
	out := wire.DiskScanDelta{Root: t.Root, Path: t.Path, Change: t.Change, Entries: make([]wire.DiskScanDiffEntry, len(t.Entries)), Truncated: t.Truncated}
	if f := t.FS; f != nil {
		out.FS = &wire.DiskScanDiffFS{Mount: f.Mount, FromUsed: f.FromUsed, ToUsed: f.ToUsed, Change: f.Change}
	}
	if u := t.Unscanned; u != nil {
		out.Unscanned = &wire.DiskScanDiffPair{From: u.From, To: u.To, Change: u.Change}
	}
	for i, e := range t.Entries {
		out.Entries[i] = wire.DiskScanDiffEntry{
			Path: e.Path, Name: e.Name, Depth: e.Depth, FromBytes: e.FromBytes, ToBytes: e.ToBytes,
			Change: e.Change, Status: string(e.Status), File: e.File, Estimate: e.Estimate,
		}
	}
	return out
}

// Wire gives the diff as the app sees it.
func (d Delta) Wire() wire.DiskScanDiff {
	return wire.DiskScanDiff{From: d.From.Wire(), To: d.To.Wire(), DiskScanDelta: d.DeltaTree.Wire()}
}
