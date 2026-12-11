package scan

import (
	"testing"

	"github.com/towertail/sampler/pkg/schema"
)

func TestTreeFindWindows(t *testing.T) {
	r := schema.ScanResult{Root: `C:\`, OS: "windows", Home: `C:\Users\Dev`, Tree: schema.ScanNode{N: `C:\`, B: 10, C: []schema.ScanNode{
		{N: `Users\Dev`, B: 10, C: []schema.ScanNode{{N: "Docs", B: 10}}},
	}}}
	tr := Tree{R: r}
	for _, p := range []string{`c:\users\dev\docs`, `C:/Users/Dev/Docs/`, `~\docs`, `~/Docs`} {
		if h := tr.Find(p); h.Node == nil || h.Path != `C:\Users\Dev\Docs` || h.Segs != 3 {
			t.Errorf("find(%q) = %+v", p, h)
		}
	}
	if h := tr.Find(`C:\`); h.Node == nil || h.Segs != 0 || h.Path != `C:\` {
		t.Errorf("root = %+v", h)
	}
	if h := tr.Find(`C:\Users`); h.Node != nil || h.Near != `C:\` {
		t.Errorf("mid chain = %+v", h)
	}
	if h := tr.Find(`D:\x`); h.Node != nil || h.Near != "" {
		t.Errorf("other drive = %+v", h)
	}
}
