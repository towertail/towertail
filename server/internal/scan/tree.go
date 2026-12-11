package scan

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"io"
	"strings"

	"github.com/towertail/sampler/pkg/schema"
)

// Tree is a stored scan result. It finds folders by path.
type Tree struct{ R schema.ScanResult }

// Hit is the result of Tree.Find. Node is nil when the tree has no such
// folder. Near is then the deepest folder that the tree holds on the way to
// the path, or "" when the path is not below the root. Path is the path of
// the folder as the tree spells it. Segs is the number of path segments
// below the root. Dir is Path with one separator at the end.
type Hit struct {
	Node *schema.ScanNode
	Path string
	Segs int
	Near string
	Dir  string
}

// Sep gives the path separator of the scanned host.
func (t Tree) Sep() string {
	if t.windows() {
		return `\`
	}
	return "/"
}

func (t Tree) windows() bool { return t.R.OS == "windows" }

// dir gives p with exactly one separator at the end.
func (t Tree) dir(p string) string {
	sep := t.Sep()
	return strings.TrimRight(p, sep) + sep
}

// Expand gives the absolute form of path. ~ is the home folder.
func (t Tree) Expand(path string) string {
	sep := t.Sep()
	if t.windows() {
		path = strings.ReplaceAll(path, "/", sep)
	}
	switch {
	case path == "~":
		return t.R.Home
	case strings.HasPrefix(path, "~"+sep) && t.R.Home != "":
		return t.dir(t.R.Home) + path[2:]
	}
	return path
}

// fold gives the form of p for a compare: Windows paths have no case.
func (t Tree) fold(p string) string {
	if t.windows() {
		return strings.ToLower(p)
	}
	return p
}

// Find gives the folder at path, an absolute path or ~/... . It matches
// the names of the nodes in full, so a joined name such as a/b matches two
// segments. It skips files and the nodes for small items.
func (t Tree) Find(path string) Hit {
	sep := t.Sep()
	root := t.dir(t.R.Tree.N)
	abs := t.dir(t.Expand(path))
	if !strings.HasPrefix(t.fold(abs), t.fold(root)) {
		return Hit{}
	}
	var segs []string
	if rest := strings.Trim(abs[len(root):], sep); rest != "" {
		segs = strings.Split(rest, sep)
	}
	h := Hit{Node: &t.R.Tree, Path: t.R.Tree.N, Near: t.R.Tree.N, Dir: root}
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
			return Hit{Near: h.Path}
		}
		h.Dir += next.N + sep
		h.Path = strings.TrimSuffix(h.Dir, sep)
		h.Node, h.Near = next, h.Path
		h.Segs += len(names)
		segs = segs[len(names):]
	}
	return h
}

// ReadResult decodes the gzip body of a scan result.
func ReadResult(gz []byte) (schema.ScanResult, error) {
	var r schema.ScanResult
	zr, err := gzip.NewReader(bytes.NewReader(gz))
	if err != nil {
		return r, err
	}
	defer zr.Close()
	lr := &io.LimitedReader{R: zr, N: MaxResultJSONBytes + 1}
	if err := json.NewDecoder(lr).Decode(&r); err != nil {
		return r, err
	}
	if lr.N <= 0 {
		return r, ErrTooLarge
	}
	return r, nil
}
