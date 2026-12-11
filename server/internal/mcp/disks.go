package mcp

import (
	"bytes"
	"cmp"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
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
		tree scanTree
		hit  scanHit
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
		job, tree = &j, scanTree{res}
		if path != "" {
			if hit = tree.find(path); hit.Node == nil {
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
		job, tree = &jobs[i], scanTree{res}
	}
	out.Result = newScanResult(job.ID, tree.r)
	out.Result.RefreshOf = job.RefreshOf
	if hit.Node != nil {
		out.Result.Folder = tree.folder(hit, cmp.Or(in.Depth, 1))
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
	return readScanResult(gz)
}

// scanCover is the newest scan whose tree holds a path. When no tree holds
// the path, near is the deepest folder of a tree below whose root the path is.
type scanCover struct {
	job  scan.Job
	tree scanTree
	hit  scanHit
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
		t := scanTree{res}
		h := t.find(path)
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

// scanTree is a stored scan result. It finds folders by path.
type scanTree struct{ r schema.ScanResult }

// scanHit is the result of scanTree.find. Node is nil when the tree has no
// such folder. Near is then the deepest folder that the tree holds on the
// way to the path, or "" when the path is not below the root. Path is the
// path of the folder as the tree spells it. Segs is the number of path
// segments below the root.
type scanHit struct {
	Node *schema.ScanNode
	Path string
	Segs int
	Near string
	dir  string
}

func (t scanTree) sep() string {
	if t.r.OS == "windows" {
		return `\`
	}
	return "/"
}

func (t scanTree) windows() bool { return t.r.OS == "windows" }

// dir gives p with exactly one separator at the end.
func (t scanTree) dir(p string) string {
	sep := t.sep()
	return strings.TrimRight(p, sep) + sep
}

// expand gives the absolute form of path. ~ is the home folder.
func (t scanTree) expand(path string) string {
	sep := t.sep()
	if t.windows() {
		path = strings.ReplaceAll(path, "/", sep)
	}
	switch {
	case path == "~":
		return t.r.Home
	case strings.HasPrefix(path, "~"+sep) && t.r.Home != "":
		return t.dir(t.r.Home) + path[2:]
	}
	return path
}

func (t scanTree) fold(p string) string {
	if t.windows() {
		return strings.ToLower(p)
	}
	return p
}

// find gives the folder at path, an absolute path or ~/... . It matches
// the names of the nodes in full, so a joined name such as a/b matches two
// segments. It skips files and the nodes for small items.
func (t scanTree) find(path string) scanHit {
	sep := t.sep()
	root := t.dir(t.r.Tree.N)
	abs := t.dir(t.expand(path))
	if !strings.HasPrefix(t.fold(abs), t.fold(root)) {
		return scanHit{}
	}
	var segs []string
	if rest := strings.Trim(abs[len(root):], sep); rest != "" {
		segs = strings.Split(rest, sep)
	}
	h := scanHit{Node: &t.r.Tree, Path: t.r.Tree.N, Near: t.r.Tree.N, dir: root}
	for len(segs) > 0 {
		var next *schema.ScanNode
		var names []string
		for i := range h.Node.C {
			k := &h.Node.C[i]
			if k.O || k.F {
				continue
			}
			ks := strings.Split(k.N, sep)
			if len(ks) <= len(segs) && t.fold(strings.Join(ks, sep)) == t.fold(strings.Join(segs[:len(ks)], sep)) {
				next, names = k, ks
				break
			}
		}
		if next == nil {
			return scanHit{Near: h.Path}
		}
		h.dir += next.N + sep
		h.Path = strings.TrimSuffix(h.dir, sep)
		h.Node, h.Near = next, h.Path
		h.Segs += len(names)
		segs = segs[len(names):]
	}
	return h
}

// folder lists the children of the folder at hit, depth levels deep. It
// fills the levels in order, so a large folder cannot use all the entries
// of the levels below it.
func (t scanTree) folder(hit scanHit, depth int) *ScanFolderOut {
	n := hit.Node
	out := &ScanFolderOut{Path: hit.Path, Bytes: n.B, Category: n.Cat}
	type todo struct {
		node  *schema.ScanNode
		dir   string
		into  *[]ScanEntry
		level int
	}
	left := maxScanEntries
	queue := []todo{{n, hit.dir, &out.Children, 1}}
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
				queue = append(queue, todo{k, q.dir + k.N + t.sep(), &entries[i].Children, q.level + 1})
			}
		}
	}
	return out
}

// readScanResult decodes the gzip body of a scan result.
func readScanResult(gz []byte) (schema.ScanResult, error) {
	var r schema.ScanResult
	zr, err := gzip.NewReader(bytes.NewReader(gz))
	if err != nil {
		return r, err
	}
	defer zr.Close()
	lr := &io.LimitedReader{R: zr, N: scan.MaxResultJSONBytes + 1}
	if err := json.NewDecoder(lr).Decode(&r); err != nil {
		return r, err
	}
	if lr.N <= 0 {
		return r, scan.ErrTooLarge
	}
	return r, nil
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

// StartDiskScanIn is the input of start_disk_scan.
type StartDiskScanIn struct {
	Host     string `json:"host" jsonschema:"host ID or name"`
	Root     string `json:"root,omitempty" jsonschema:"folder to scan: an absolute path or ~. Default: the default of the sampler."`
	Path     string `json:"path,omitempty" jsonschema:"one folder to scan, an absolute path or ~/... . Below a finished scan, it refreshes that scan. Not with root."`
	MaxDepth int    `json:"max_depth,omitempty" jsonschema:"levels of folders to keep, 1 to 20. Default: the limit of the earlier scan, or the default of the sampler."`
	MinBytes int64  `json:"min_bytes,omitempty" jsonschema:"smallest size of an entry to keep, in bytes. Default: the limit of the earlier scan, or the default of the sampler."`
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
	req := wire.DiskScanRequest{Root: root, MaxDepth: in.MaxDepth, MinBytes: in.MinBytes}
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
	}
	maxDepth, minBytes := defaultScanDepth, int64(defaultScanMinBytes)
	if l := c.tree.r.Limits; l != nil {
		maxDepth, minBytes = l.MaxDepth, l.MinBytes
	}
	zero := 0.0
	req.Root, req.RefreshOf, req.MinFrac = c.hit.Path, scope, &zero
	req.MaxDepth = cmp.Or(in.MaxDepth, max(1, maxDepth-c.hit.Segs))
	req.MinBytes = cmp.Or(in.MinBytes, minBytes)
	return req, nil
}
