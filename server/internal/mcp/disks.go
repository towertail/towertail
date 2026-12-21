package mcp

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strings"

	"github.com/google/jsonschema-go/jsonschema"
	"github.com/google/uuid"
	sdk "github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// DisksIn is the input of disks.
type DisksIn struct {
	Host  string `json:"host" jsonschema:"host ID or name"`
	Range string `json:"range,omitempty" jsonschema:"span up to now, 15m to 365d, for example 24h or 7d. Default 24h."`
}

// Mount is the use of one mount.
type Mount struct {
	Mount      string  `json:"mount"`
	FS         string  `json:"fs"`
	UsedBytes  uint64  `json:"used_bytes"`
	TotalBytes uint64  `json:"total_bytes"`
	Ratio      float64 `json:"ratio"`
	// ChangeBytes is the used bytes now minus the used bytes at the start of the range.
	ChangeBytes int64 `json:"change_bytes"`
}

// DisksOut is the output of disks.
type DisksOut struct {
	Host    string  `json:"host"`
	HostID  string  `json:"host_id"`
	From    string  `json:"from"`
	To      string  `json:"to"`
	Clamped bool    `json:"clamped,omitempty"`
	Mounts  []Mount `json:"mounts"`
}

func (s *Server) disks(ctx context.Context, _ *sdk.CallToolRequest, in DisksIn) (*sdk.CallToolResult, DisksOut, error) {
	c, err := callerOf(ctx)
	if err != nil {
		return nil, DisksOut{}, err
	}
	orgID := c.Token.OrgID
	from, to, err := parseRange(cmp.Or(in.Range, "24h"), "", "", s.now().UTC())
	if err != nil {
		return nil, DisksOut{}, err
	}
	if strings.TrimSpace(in.Host) == "" {
		return nil, DisksOut{}, badf("host is required")
	}
	node, err := s.q.ResolveHost(ctx, orgID, in.Host)
	if err != nil {
		return nil, DisksOut{}, s.toolError("disks", err)
	}
	res, err := s.q.Disks(ctx, orgID, node.ID, from, to)
	if err != nil {
		return nil, DisksOut{}, s.toolError("disks", err)
	}
	out := DisksOut{Host: node.DisplayName, HostID: node.ID.String(), From: ts(res.From), To: ts(res.To), Clamped: res.Clamped, Mounts: []Mount{}}
	// The points come in mount order, the oldest first.
	var first clickhouse.DiskPoint
	for i, p := range res.Points {
		if i == 0 || p.Mount != res.Points[i-1].Mount {
			first = p
			out.Mounts = append(out.Mounts, Mount{Mount: p.Mount})
		}
		m := &out.Mounts[len(out.Mounts)-1]
		m.FS, m.UsedBytes, m.TotalBytes = p.FS, p.Used, p.Total
		m.ChangeBytes = int64(p.Used) - int64(first.Used)
		m.Ratio = 0
		if p.Total > 0 {
			m.Ratio = float64(p.Used) / float64(p.Total)
		}
	}
	return nil, out, nil
}

// Limits of disk_scans.
const (
	maxScanJobs       = 5
	maxScanTop        = 20
	maxScanReads      = 5
	maxScanLimitDepth = 20
	maxScanDepth      = 3
	maxScanChildren   = 50
	maxScanEntries    = 200
)

// DiskScansIn is the input of disk_scans.
type DiskScansIn struct {
	Host  string `json:"host" jsonschema:"host ID or name"`
	JobID string `json:"job_id,omitempty" jsonschema:"scan job ID, from an earlier call. Default: the newest finished scan."`
	Path  string `json:"path,omitempty" jsonschema:"folder in the stored scan, an absolute path or ~/...: result.folder gives it and its largest children. Default: no folder."`
	Depth int    `json:"depth,omitempty" jsonschema:"levels of folder.children, 1 to 3. Default 1. Only with path."`
}

// ScanJobOut is one disk scan job.
type ScanJobOut struct {
	ID          string `json:"id"`
	State       string `json:"state"`
	Root        string `json:"root"`
	Created     string `json:"created"`
	Finished    string `json:"finished,omitempty"`
	Error       string `json:"error,omitempty"`
	ResultBytes int64  `json:"result_bytes"`
	// RefreshOf is the scope that a refresh job scans again, for example ~.
	RefreshOf string `json:"refresh_of,omitempty"`
	// Mode is the mode that ran, else the requested mode. Fallback is the
	// reason for a full walk in place of an incremental scan.
	Mode     string `json:"mode,omitempty"`
	Fallback string `json:"fallback,omitempty"`
	// Origin is daily for a scan that the daily schedule started.
	Origin string `json:"origin,omitempty"`
}

// ScanIncrementalOut gives the work of an incremental scan. BaseTS is the
// time of the scan that it starts from.
type ScanIncrementalOut struct {
	BaseTS       string `json:"base_ts,omitempty"`
	DirsChecked  int64  `json:"dirs_checked"`
	DirsRead     int64  `json:"dirs_read"`
	FilesChecked int64  `json:"files_checked"`
	Fallback     string `json:"fallback,omitempty"`
}

// ScanFSOut is the file system that holds the root of a scan.
type ScanFSOut struct {
	Mount string `json:"mount"`
	Total int64  `json:"total"`
	Used  int64  `json:"used"`
	Free  int64  `json:"free"`
}

// ScanPath is one path of a scan and its size.
type ScanPath struct {
	Path  string `json:"path"`
	Bytes int64  `json:"bytes"`
}

// ScanRecOut is a cleanup recommendation of a scan.
type ScanRecOut struct {
	Group    string `json:"group"`
	Label    string `json:"label"`
	Path     string `json:"path"`
	Bytes    int64  `json:"bytes"`
	Elevated bool   `json:"elevated,omitempty"`
}

// ScanEntry is a file or folder of the stored tree. Other is the node that
// holds the small items of its parent. It has no path.
type ScanEntry struct {
	Name     string      `json:"name"`
	Path     string      `json:"path,omitempty"`
	Bytes    int64       `json:"bytes"`
	File     bool        `json:"file,omitempty"`
	Other    bool        `json:"other,omitempty"`
	Category string      `json:"category,omitempty"`
	Children []ScanEntry `json:"children,omitempty"`
}

// ScanFolderOut is one folder of the stored tree. Children are the largest
// first: 50 for each folder and 200 in all. Truncated is true when these
// limits cut entries.
type ScanFolderOut struct {
	Path      string      `json:"path"`
	Bytes     int64       `json:"bytes"`
	Category  string      `json:"category,omitempty"`
	Children  []ScanEntry `json:"children,omitempty"`
	Truncated bool        `json:"truncated,omitempty"`
}

// ScanResultOut is the result of a finished scan. Top lists the 20 largest
// entries (files, or folders that the scan did not open further), the
// largest first. Sizes are allocated bytes. Folder is set when the call
// has a path.
type ScanResultOut struct {
	JobID        string         `json:"job_id"`
	Root         string         `json:"root"`
	RefreshOf    string         `json:"refresh_of,omitempty"`
	Folder       *ScanFolderOut `json:"folder,omitempty"`
	FS           *ScanFSOut     `json:"fs,omitempty"`
	ScannedBytes int64          `json:"scanned_bytes"`
	Top          []ScanPath     `json:"top"`
	Recs         []ScanRecOut   `json:"recs"`
	// Mode is the mode that ran. Incremental is set when the request was
	// incremental.
	Mode        string              `json:"mode,omitempty"`
	Incremental *ScanIncrementalOut `json:"incremental,omitempty"`
}

// DiskScansOut is the output of disk_scans. Jobs are the newest 5, the
// newest first.
type DiskScansOut struct {
	Host   string         `json:"host"`
	HostID string         `json:"host_id"`
	Jobs   []ScanJobOut   `json:"jobs"`
	Result *ScanResultOut `json:"result,omitempty"`
}

func newScanJob(j scan.Job) ScanJobOut {
	out := ScanJobOut{
		ID: j.ID.String(), State: string(j.State), Root: j.Root, Created: ts(j.CreatedTS), Finished: tsPtr(j.FinishedTS),
		Error: j.Error, ResultBytes: j.ResultBytes, RefreshOf: j.RefreshOf,
		Mode: cmp.Or(j.Ran, j.Mode), Fallback: j.Fallback, Origin: string(j.Origin),
	}
	return out
}

var errScanNotFound = errors.New("disk scan not found")

func (s *Server) diskScans(ctx context.Context, _ *sdk.CallToolRequest, in DiskScansIn) (*sdk.CallToolResult, DiskScansOut, error) {
	c, err := callerOf(ctx)
	if err != nil {
		return nil, DiskScansOut{}, err
	}
	orgID := c.Token.OrgID
	if s.scans == nil {
		return nil, DiskScansOut{}, badf("disk scans are off")
	}
	if strings.TrimSpace(in.Host) == "" {
		return nil, DiskScansOut{}, badf("host is required")
	}
	var want uuid.UUID
	if in.JobID != "" {
		if want, err = uuid.Parse(strings.TrimSpace(in.JobID)); err != nil {
			return nil, DiskScansOut{}, badf("job_id must be a scan job ID")
		}
	}
	path := strings.TrimSpace(in.Path)
	if path != "" && !validScanPath(path) {
		return nil, DiskScansOut{}, badf("path must be an absolute path or start with ~")
	}
	if in.Depth != 0 && (in.Depth < 1 || in.Depth > maxScanDepth) {
		return nil, DiskScansOut{}, badf("depth must be from 1 to %d", maxScanDepth)
	}
	node, err := s.q.ResolveHost(ctx, orgID, in.Host)
	if err != nil {
		return nil, DiskScansOut{}, s.toolError("disk_scans", err)
	}
	jobs, err := s.scans.List(ctx, orgID, node.ID)
	if err != nil {
		return nil, DiskScansOut{}, s.toolError("disk_scans", err)
	}
	out := DiskScansOut{Host: node.DisplayName, HostID: node.ID.String(), Jobs: []ScanJobOut{}}
	for _, j := range jobs[:min(len(jobs), maxScanJobs)] {
		out.Jobs = append(out.Jobs, newScanJob(j))
	}
	var (
		job  *scan.Job
		tree scan.Tree
		hit  scan.Hit
	)
	switch {
	case want != uuid.Nil:
		j, err := s.scans.Get(ctx, want)
		if errors.Is(err, store.ErrNotFound) || (err == nil && (j.OrgID != orgID || j.NodeID != node.ID)) {
			return nil, DiskScansOut{}, errScanNotFound
		}
		if err != nil {
			return nil, DiskScansOut{}, s.toolError("disk_scans", err)
		}
		if j.State != scan.StateDone {
			return nil, DiskScansOut{}, badf("disk scan %s is not done: its state is %s", j.ID, j.State)
		}
		res, err := s.readScan(ctx, j.ID)
		if err != nil {
			return nil, DiskScansOut{}, s.toolError("disk_scans", err)
		}
		job, tree = &j, scan.Tree{R: res}
		if path != "" {
			if hit = tree.Find(path); hit.Node == nil {
				return nil, DiskScansOut{}, errPathNotInScan(path, hit.Near)
			}
		}
	case path != "":
		c, err := s.coveringScan(ctx, jobs, path, false)
		if err != nil {
			return nil, DiskScansOut{}, s.toolError("disk_scans", err)
		}
		if c.hit.Node == nil {
			return nil, DiskScansOut{}, errPathNotInScan(path, c.near)
		}
		job, tree, hit = &c.job, c.tree, c.hit
	default:
		i := slices.IndexFunc(jobs, func(j scan.Job) bool { return j.State == scan.StateDone && j.RefreshOf == "" })
		if i < 0 {
			return nil, out, nil
		}
		res, err := s.readScan(ctx, jobs[i].ID)
		if err != nil {
			return nil, DiskScansOut{}, s.toolError("disk_scans", err)
		}
		job, tree = &jobs[i], scan.Tree{R: res}
	}
	out.Result = newScanResult(job.ID, tree.R)
	out.Result.RefreshOf, out.Result.Mode = job.RefreshOf, job.Ran
	if inc := job.Incremental; inc != nil {
		out.Result.Incremental = &ScanIncrementalOut{
			BaseTS: inc.BaseTS, DirsChecked: inc.DirsChecked, DirsRead: inc.DirsRead, FilesChecked: inc.FilesChecked, Fallback: inc.Fallback,
		}
	}
	if hit.Node != nil {
		out.Result.Folder = scanFolder(tree, hit, cmp.Or(in.Depth, 1))
	}
	return nil, out, nil
}

// withScanSchema gives the tool its output schema. The schema generator
// cannot handle ScanEntry, because it holds itself. The schema says that
// children is a list of objects.
func withScanSchema(t *sdk.Tool) *sdk.Tool {
	str := func() *jsonschema.Schema { return &jsonschema.Schema{Type: "string"} }
	entry := &jsonschema.Schema{
		Type:                 "object",
		AdditionalProperties: &jsonschema.Schema{Not: &jsonschema.Schema{}},
		Required:             []string{"name", "bytes"},
		Properties: map[string]*jsonschema.Schema{
			"name":     str(),
			"path":     str(),
			"bytes":    {Type: "integer"},
			"file":     {Type: "boolean"},
			"other":    {Type: "boolean"},
			"category": str(),
			"children": {Type: "array", Items: &jsonschema.Schema{Type: "object"}},
		},
	}
	opts := &jsonschema.ForOptions{TypeSchemas: map[reflect.Type]*jsonschema.Schema{reflect.TypeFor[ScanEntry](): entry}}
	out, err := jsonschema.For[DiskScansOut](opts)
	if err != nil {
		panic(fmt.Sprintf("mcp: tool %q: output schema: %v", t.Name, err))
	}
	t.OutputSchema = out
	return t
}

func errPathNotInScan(path, near string) error {
	if near == "" {
		return badf("no finished disk scan holds %s. To scan it, call start_disk_scan with path.", path)
	}
	return badf("%s is not in the stored disk scan. The deepest folder that the scan holds is %s. To scan %s, call start_disk_scan with path.", path, near, path)
}

// readScan reads the stored result of a scan job.
func (s *Server) readScan(ctx context.Context, id uuid.UUID) (schema.ScanResult, error) {
	gz, err := s.scans.Result(ctx, id)
	if err != nil {
		return schema.ScanResult{}, err
	}
	return scan.ReadResult(gz)
}

// scanCover is the newest scan whose tree holds a path. When no tree holds
// the path, near is the deepest folder of a tree below whose root the path is.
type scanCover struct {
	job  scan.Job
	tree scan.Tree
	hit  scan.Hit
	near string
}

// coveringScan reads the results of the newest done jobs, 5 at most, and
// stops at the first tree that holds path. fullOnly skips refresh jobs.
func (s *Server) coveringScan(ctx context.Context, jobs []scan.Job, path string, fullOnly bool) (scanCover, error) {
	var c scanCover
	reads := 0
	for _, j := range jobs {
		if j.State != scan.StateDone || (fullOnly && j.RefreshOf != "") {
			continue
		}
		if reads == maxScanReads {
			break
		}
		reads++
		res, err := s.readScan(ctx, j.ID)
		if err != nil {
			return scanCover{}, err
		}
		t := scan.Tree{R: res}
		h := t.Find(path)
		if h.Node != nil {
			return scanCover{job: j, tree: t, hit: h}, nil
		}
		if len(h.Near) > len(c.near) {
			c.near = h.Near
		}
	}
	return c, nil
}

// validScanPath is true for an absolute path (Unix, UNC or drive) or a path
// that starts with ~.
func validScanPath(p string) bool {
	return strings.HasPrefix(p, "/") || strings.HasPrefix(p, `\\`) || strings.HasPrefix(p, "~") ||
		len(p) >= 3 && p[1] == ':' && (p[2] == '\\' || p[2] == '/')
}

// scanFolder lists the children of the folder at hit, depth levels deep. It
// fills the levels in order, so a large folder cannot use all the entries
// of the levels below it.
func scanFolder(t scan.Tree, hit scan.Hit, depth int) *ScanFolderOut {
	n := hit.Node
	out := &ScanFolderOut{Path: hit.Path, Bytes: n.B, Category: n.Cat}
	type todo struct {
		node  *schema.ScanNode
		dir   string
		into  *[]ScanEntry
		level int
	}
	left := maxScanEntries
	queue := []todo{{n, hit.Dir, &out.Children, 1}}
	for len(queue) > 0 {
		q := queue[0]
		queue = queue[1:]
		kids := slices.Clone(q.node.C)
		slices.SortStableFunc(kids, func(a, b schema.ScanNode) int { return cmp.Compare(b.B, a.B) })
		take := min(len(kids), maxScanChildren, left)
		if take < len(kids) {
			out.Truncated = true
		}
		left -= take
		entries := make([]ScanEntry, take)
		for i, k := range kids[:take] {
			e := ScanEntry{Name: k.N, Bytes: k.B, File: k.F, Other: k.O, Category: k.Cat}
			if !k.O {
				e.Path = q.dir + k.N
			}
			entries[i] = e
		}
		*q.into = entries
		if q.level >= depth {
			continue
		}
		for i := range entries {
			if k := &kids[i]; len(k.C) > 0 {
				queue = append(queue, todo{k, q.dir + k.N + t.Sep(), &entries[i].Children, q.level + 1})
			}
		}
	}
	return out
}

func newScanResult(id uuid.UUID, r schema.ScanResult) *ScanResultOut {
	out := &ScanResultOut{JobID: id.String(), Root: r.Root, ScannedBytes: r.ScannedBytes, Top: scanTop(r), Recs: []ScanRecOut{}}
	if f := r.FS; f != nil {
		out.FS = &ScanFSOut{Mount: f.Mount, Total: f.Total, Used: f.Used, Free: f.Free}
	}
	for _, rec := range r.Recs {
		out.Recs = append(out.Recs, ScanRecOut{Group: rec.Group, Label: rec.Label, Path: rec.Path, Bytes: rec.Bytes, Elevated: rec.Elevated})
	}
	return out
}

// scanTop gives the largest nodes of the pruned tree that have no children
// in the tree. The node that holds the small files of a folder is left out.
func scanTop(r schema.ScanResult) []ScanPath {
	sep := "/"
	if r.OS == "windows" {
		sep = `\`
	}
	var all []ScanPath
	var walk func(n schema.ScanNode, path string)
	walk = func(n schema.ScanNode, path string) {
		if len(n.C) == 0 {
			if !n.O {
				all = append(all, ScanPath{Path: path, Bytes: n.B})
			}
			return
		}
		for _, c := range n.C {
			walk(c, strings.TrimSuffix(path, sep)+sep+c.N)
		}
	}
	walk(r.Tree, r.Tree.N)
	slices.SortStableFunc(all, func(a, b ScanPath) int { return cmp.Compare(b.Bytes, a.Bytes) })
	return all[:min(len(all), maxScanTop)]
}

// DiskScanDiffIn is the input of disk_scan_diff.
type DiskScanDiffIn struct {
	Host  string `json:"host" jsonschema:"host ID or name"`
	From  string `json:"from,omitempty" jsonschema:"the older scan: a scan job ID, previous (the scan of the same root before to) or a span from 1h to 30d such as 24h or 7d (the newest scan of the same root that finished that long before to). Default previous."`
	To    string `json:"to,omitempty" jsonschema:"the newer scan: a scan job ID. Default: the newest finished full scan."`
	Path  string `json:"path,omitempty" jsonschema:"folder to compare, an absolute path or ~/... . Default: the root of the scans."`
	Depth int    `json:"depth,omitempty" jsonschema:"levels of entries below path, 1 to 3. Default 1."`
}

// DiffFSOut is the used bytes of the file system in each scan.
type DiffFSOut struct {
	Mount    string `json:"mount"`
	FromUsed int64  `json:"from_used"`
	ToUsed   int64  `json:"to_used"`
	Change   int64  `json:"change"`
}

// DiffPairOut is the space that no folder holds in each scan.
type DiffPairOut struct {
	From   int64 `json:"from"`
	To     int64 `json:"to"`
	Change int64 `json:"change"`
}

// DiffEntryOut is one folder or file that changed. A scan that does not
// hold the path has no bytes. Estimate is true when that scan could have
// cut the path.
type DiffEntryOut struct {
	Path      string `json:"path"`
	Name      string `json:"name"`
	Depth     int    `json:"depth"`
	FromBytes *int64 `json:"from_bytes,omitempty"`
	ToBytes   *int64 `json:"to_bytes,omitempty"`
	Change    int64  `json:"change"`
	Status    string `json:"status"`
	File      bool   `json:"file,omitempty"`
	Estimate  bool   `json:"estimate,omitempty"`
}

// DiskScanDiffOut is the output of disk_scan_diff. Change is the change of
// the folder at path. Entries are in tree order: each level has the
// largest absolute change first, and the children of an entry come right
// after it. Unscanned is the space that no folder holds, only when the
// root is a mount point.
type DiskScanDiffOut struct {
	Host      string         `json:"host"`
	HostID    string         `json:"host_id"`
	From      ScanJobOut     `json:"from"`
	To        ScanJobOut     `json:"to"`
	Root      string         `json:"root"`
	Path      string         `json:"path"`
	Change    int64          `json:"change"`
	FS        *DiffFSOut     `json:"fs,omitempty"`
	Unscanned *DiffPairOut   `json:"unscanned,omitempty"`
	Entries   []DiffEntryOut `json:"entries"`
	Truncated bool           `json:"truncated,omitempty"`
}

func (s *Server) diskScanDiff(ctx context.Context, _ *sdk.CallToolRequest, in DiskScanDiffIn) (*sdk.CallToolResult, DiskScanDiffOut, error) {
	c, err := callerOf(ctx)
	if err != nil {
		return nil, DiskScanDiffOut{}, err
	}
	orgID := c.Token.OrgID
	if s.scans == nil {
		return nil, DiskScanDiffOut{}, badf("disk scans are off")
	}
	if strings.TrimSpace(in.Host) == "" {
		return nil, DiskScanDiffOut{}, badf("host is required")
	}
	q := scan.DiffQuery{Path: strings.TrimSpace(in.Path), Depth: in.Depth}
	if q.Path != "" && !validScanPath(q.Path) {
		return nil, DiskScanDiffOut{}, badf("path must be an absolute path or start with ~")
	}
	if in.Depth < 0 || in.Depth > scan.DiffMaxDepth {
		return nil, DiskScanDiffOut{}, badf("depth must be from 1 to %d", scan.DiffMaxDepth)
	}
	if err := q.ParseFrom(in.From); err != nil {
		return nil, DiskScanDiffOut{}, badf("from must be a scan job ID, previous, or a span from 1h to 30d such as 24h or 7d")
	}
	if to := strings.TrimSpace(in.To); to != "" {
		if q.To, err = uuid.Parse(to); err != nil {
			return nil, DiskScanDiffOut{}, badf("to must be a scan job ID")
		}
	}
	node, err := s.q.ResolveHost(ctx, orgID, in.Host)
	if err != nil {
		return nil, DiskScanDiffOut{}, s.toolError("disk_scan_diff", err)
	}
	d, err := s.scans.Diff(ctx, orgID, node.ID, q)
	if err != nil {
		return nil, DiskScanDiffOut{}, s.diffError(node, strings.TrimSpace(in.From), q.Path, err)
	}
	out := DiskScanDiffOut{
		Host: node.DisplayName, HostID: node.ID.String(), From: newScanJob(d.From), To: newScanJob(d.To),
		Root: d.Root, Path: d.Path, Change: d.Change, Entries: make([]DiffEntryOut, len(d.Entries)), Truncated: d.Truncated,
	}
	if f := d.FS; f != nil {
		out.FS = &DiffFSOut{Mount: f.Mount, FromUsed: f.FromUsed, ToUsed: f.ToUsed, Change: f.Change}
	}
	if u := d.Unscanned; u != nil {
		out.Unscanned = &DiffPairOut{From: u.From, To: u.To, Change: u.Change}
	}
	for i, e := range d.Entries {
		out.Entries[i] = DiffEntryOut{
			Path: e.Path, Name: e.Name, Depth: e.Depth, FromBytes: e.FromBytes, ToBytes: e.ToBytes,
			Change: e.Change, Status: string(e.Status), File: e.File, Estimate: e.Estimate,
		}
	}
	return nil, out, nil
}

// diffError gives the tool error of a failed diff with a next step.
func (s *Server) diffError(node store.Node, from, path string, err error) error {
	var nb *scan.NoBaseError
	switch {
	case errors.As(err, &nb) && nb.Oldest.IsZero():
		return badf("host %s has no finished full disk scan. To start one, call start_disk_scan.", node.DisplayName)
	case errors.As(err, &nb) && nb.Since > 0:
		return badf("No scan of %s from %s before the newest scan. The oldest is from %s. Use from: previous.", cmp.Or(nb.Root, "the default root"), from, nb.Oldest.UTC().Format("Jan 2 15:04 UTC"))
	case errors.As(err, &nb):
		return badf("host %s has only one finished full scan of %s (from %s). To compare, call start_disk_scan with the same root, then call disk_scan_diff again.", node.DisplayName, cmp.Or(nb.Root, "the default root"), nb.Oldest.UTC().Format("Jan 2 15:04 UTC"))
	case errors.Is(err, store.ErrNotFound):
		return errScanNotFound
	case errors.Is(err, scan.ErrRootMismatch):
		return badf("the two scans have other roots. Give from and to of one root, or call disk_scans for the job IDs.")
	case errors.Is(err, scan.ErrPathNotInScan):
		return badf("neither scan holds %s. Give a folder that disk_scans shows.", path)
	case errors.Is(err, scan.ErrBadInput):
		return &inputError{msg: err.Error()}
	}
	return s.toolError("disk_scan_diff", err)
}

// StartDiskScanIn is the input of start_disk_scan.
type StartDiskScanIn struct {
	Host     string `json:"host" jsonschema:"host ID or name"`
	Root     string `json:"root,omitempty" jsonschema:"folder to scan: an absolute path or ~. Default: the default of the sampler."`
	Path     string `json:"path,omitempty" jsonschema:"one folder to scan, an absolute path or ~/... . Below a finished scan, it refreshes that scan. Not with root."`
	MaxDepth int    `json:"max_depth,omitempty" jsonschema:"levels of folders to keep, 1 to 20. Default: the limit of the earlier scan, or the default of the sampler."`
	MinBytes int64  `json:"min_bytes,omitempty" jsonschema:"smallest size of an entry to keep, in bytes. Default: the limit of the earlier scan, or the default of the sampler."`
	Mode     string `json:"mode,omitempty" jsonschema:"full or incremental. Default full. Incremental reads again only the folders that changed since the last scan of the root, and does a full walk when it must. It needs a paid plan. Not with a refresh of a folder."`
}

// StartDiskScanOut is the output of start_disk_scan. Active is true when
// the host had a scan already. Job is that scan then. A refresh job has
// refresh_of.
type StartDiskScanOut struct {
	Host   string     `json:"host"`
	HostID string     `json:"host_id"`
	Job    ScanJobOut `json:"job"`
	Active bool       `json:"active,omitempty"`
	Change Change     `json:"change"`
}

func (s *Server) startDiskScan(ctx context.Context, _ *sdk.CallToolRequest, in StartDiskScanIn) (*sdk.CallToolResult, StartDiskScanOut, error) {
	w, err := s.begin(ctx, "start_disk_scan", needAlerts)
	if err != nil {
		return nil, StartDiskScanOut{}, err
	}
	out, err := w.startDiskScan(ctx, in)
	return nil, out, w.done(out.Change, err)
}

func (w *writeCall) startDiskScan(ctx context.Context, in StartDiskScanIn) (StartDiskScanOut, error) {
	if w.s.scans == nil {
		return StartDiskScanOut{}, badf("disk scans are off")
	}
	node, err := w.s.requireHost(ctx, w.actor.OrgID, in.Host)
	if err != nil {
		return StartDiskScanOut{}, err
	}
	if !node.AllowDiskScan {
		return StartDiskScanOut{}, badf("disk scans are off for host %s. A user can turn them on in the host settings.", node.DisplayName)
	}
	if w.s.allows != nil {
		if a := w.s.allows(w.actor.OrgID, node.ID); a != nil && !slices.Contains(a, schema.AllowDiskScan) {
			return StartDiskScanOut{}, badf("the sampler of host %s does not accept disk scans. Run towertail-sampler start --allow-disk-scan on the host.", node.DisplayName)
		}
	}
	req, err := w.s.DiskScanRequestFor(ctx, w.actor.OrgID, node, in)
	if err != nil {
		return StartDiskScanOut{}, err
	}
	job, err := w.s.scans.Request(ctx, w.actor.OrgID, node.ID, req)
	active := errors.Is(err, scan.ErrActive)
	switch {
	case active:
	case errors.Is(err, scan.ErrBadInput):
		return StartDiskScanOut{}, &inputError{msg: err.Error()}
	case errors.Is(err, scan.ErrPlan):
		return StartDiskScanOut{}, badf("incremental scans need a paid plan. Use mode full.")
	case errors.Is(err, scan.ErrSamplerOld):
		return StartDiskScanOut{}, badf("incremental scans need sampler %s or newer, and host %s has an older one. Use mode full, or update the sampler of the host.", scan.MinIncrementalSampler, node.DisplayName)
	case err != nil:
		return StartDiskScanOut{}, err
	}
	out := StartDiskScanOut{Host: node.DisplayName, HostID: node.ID.String(), Job: newScanJob(job), Active: active, Change: newChange(hostChangeTarget(node))}
	out.Change.Fields = append(out.Change.Fields, ChangeField{Target: node.ID.String(), Path: "disk_scan", After: job.ID.String()})
	return out, nil
}

// Defaults of a refresh when the earlier scan has no limits.
const (
	defaultScanDepth    = 6
	defaultScanMinBytes = 50_000_000
)

// DiskScanRequestFor builds the scan request of start_disk_scan. With a
// path below the root of a finished full scan, it is a refresh of that
// scan with the limits of that scan. The tool and the assistant use it. It
// does not check the rights of the caller or the host switch.
func (s *Server) DiskScanRequestFor(ctx context.Context, orgID uuid.UUID, node store.Node, in StartDiskScanIn) (wire.DiskScanRequest, error) {
	root, path := strings.TrimSpace(in.Root), strings.TrimSpace(in.Path)
	switch {
	case root != "" && path != "":
		return wire.DiskScanRequest{}, badf("give root or path, not both")
	case in.MaxDepth != 0 && (in.MaxDepth < 1 || in.MaxDepth > maxScanLimitDepth):
		return wire.DiskScanRequest{}, badf("max_depth must be from 1 to %d", maxScanLimitDepth)
	case in.MinBytes < 0:
		return wire.DiskScanRequest{}, badf("min_bytes must not be negative")
	}
	mode := strings.TrimSpace(in.Mode)
	if mode != "" && mode != wire.DiskScanModeFull && mode != wire.DiskScanModeIncremental {
		return wire.DiskScanRequest{}, badf("mode must be full or incremental")
	}
	req := wire.DiskScanRequest{Root: root, MaxDepth: in.MaxDepth, MinBytes: in.MinBytes, Mode: mode}
	if path == "" {
		return req, nil
	}
	if !validScanPath(path) {
		return req, badf("path must be an absolute path or start with ~")
	}
	req.Root = path
	if s.scans == nil {
		return req, badf("disk scans are off")
	}
	jobs, err := s.scans.List(ctx, orgID, node.ID)
	if err != nil {
		return req, s.toolError("start_disk_scan", err)
	}
	c, err := s.coveringScan(ctx, jobs, path, true)
	if err != nil {
		return req, s.toolError("start_disk_scan", err)
	}
	scope := cmp.Or(c.job.Root, "~")
	switch {
	case c.hit.Node == nil:
		return req, nil
	case c.hit.Segs == 0:
		req.Root = c.job.Root
		return req, nil
	case scope != "~" && strings.HasPrefix(scope, "~"):
		// The server cannot match this scope. A plain scan is the choice left.
		return req, nil
	case mode == wire.DiskScanModeIncremental:
		return req, badf("mode incremental does not work with a refresh of a folder. Use mode full, or give the root of the scan.")
	}
	maxDepth, minBytes := defaultScanDepth, int64(defaultScanMinBytes)
	if l := c.tree.R.Limits; l != nil {
		maxDepth, minBytes = l.MaxDepth, l.MinBytes
	}
	zero := 0.0
	req.Root, req.RefreshOf, req.MinFrac = c.hit.Path, scope, &zero
	req.MaxDepth = cmp.Or(in.MaxDepth, max(1, maxDepth-c.hit.Segs))
	req.MinBytes = cmp.Or(in.MinBytes, minBytes)
	return req, nil
}
