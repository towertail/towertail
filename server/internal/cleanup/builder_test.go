package cleanup

import (
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	digest "github.com/towertail/sampler/pkg/cleanup"
)

var (
	testNode = uuid.MustParse("6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4")
	testJob  = uuid.MustParse("b2e4d6f8-1a3c-4e5f-8a9b-0c1d2e3f4a5b")
	finished = time.Date(2026, 12, 10, 9, 0, 0, 0, time.UTC)
)

func item(id, path string, bytes int64) schema.CleanupItem {
	return schema.CleanupItem{ID: id, Action: schema.ActionDeleteTree, Path: path, Bytes: bytes, FP: schema.Fingerprint{Dev: 1, Ino: 2, Kind: "dir", Mtime: 3}}
}

// testResult has a safe rec, a review rec, an elevated rec and an old rec.
func testResult() schema.ScanResult {
	return schema.ScanResult{T: schema.ScanLineResult, V: 1, Root: "/", Recs: []schema.ScanRec{
		{ID: "xcode", Group: "safe", Label: "Xcode", Path: "~/x", Bytes: 300, Kind: schema.KindBuildOutput, Regen: schema.RegenYes,
			Actions: []string{schema.ActionDeleteTree}, Items: []schema.CleanupItem{item("xcode/1", "/home/dev/x", 100), item("xcode/2", "/home/dev/y", 200)}},
		{ID: "downloads", Group: "review", Label: "Old downloads", Path: "~/Downloads", Bytes: 50,
			Items: []schema.CleanupItem{{ID: "downloads/1", Action: schema.ActionDeleteGlob, Path: "/home/dev/Downloads", Glob: "*.dmg", Bytes: 50}}},
		{ID: "apt", Group: "safe", Label: "APT", Path: "/var/cache/apt", Bytes: 70, Elevated: true},
		{ID: "old", Group: "safe", Label: "Old sampler", Path: "~/o", Bytes: 10},
	}}
}

func TestBuildSafeDefault(t *testing.T) {
	p, err := Build(testNode, testJob, testResult(), finished, Selection{})
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Items) != 2 || p.Items[0].ID != "xcode/1" || p.Items[1].RecID != "xcode" || p.TotalBytes != 300 || p.Items[0].Kind != schema.KindBuildOutput {
		t.Fatalf("items = %+v, total = %d", p.Items, p.TotalBytes)
	}
	want := digest.PlanDigest(testNode.String(), testJob.String(), []schema.CleanupItem{item("xcode/2", "/home/dev/y", 200), item("xcode/1", "/home/dev/x", 100)})
	if p.Digest != want || p.State != StateDraft || !p.ScanFinishedTS.Equal(finished) {
		t.Fatalf("digest = %s, want %s; plan = %+v", p.Digest, want, p)
	}
	reasons := map[string]string{}
	for _, s := range p.Skipped {
		reasons[s.RecID] = s.Reason
	}
	if reasons["downloads"] != SkipReview || reasons["apt"] != SkipElevated || reasons["old"] != SkipNoItems || len(reasons) != 3 {
		t.Fatalf("skipped = %+v", p.Skipped)
	}
}

func TestBuildReviewNamed(t *testing.T) {
	for _, sel := range []Selection{{RecIDs: []string{"downloads"}}, {Review: true}} {
		p, err := Build(testNode, testJob, testResult(), finished, sel)
		if err != nil {
			t.Fatal(err)
		}
		if len(p.Items) != 3 || p.Items[2].Glob != "*.dmg" || p.TotalBytes != 350 {
			t.Fatalf("%+v: items = %+v", sel, p.Items)
		}
	}
}

func TestBuildItemIDs(t *testing.T) {
	p, err := Build(testNode, testJob, testResult(), finished, Selection{ItemIDs: []string{"xcode/2", "downloads/1"}})
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Items) != 2 || p.Items[0].ID != "xcode/2" || p.Items[1].ID != "downloads/1" || p.TotalBytes != 250 {
		t.Fatalf("items = %+v", p.Items)
	}
	all, _ := Build(testNode, testJob, testResult(), finished, Selection{})
	if p.Digest == all.Digest {
		t.Fatal("a subset has the digest of the default plan")
	}
}

func TestBuildBadIDs(t *testing.T) {
	for _, sel := range []Selection{{RecIDs: []string{"nope"}}, {ItemIDs: []string{"xcode/9"}}} {
		if _, err := Build(testNode, testJob, testResult(), finished, sel); !errors.Is(err, ErrBadInput) {
			t.Fatalf("%+v: err = %v", sel, err)
		}
	}
}

func TestBuildNoItems(t *testing.T) {
	r := testResult()
	r.Recs = r.Recs[2:]
	p, err := Build(testNode, testJob, r, finished, Selection{})
	if !errors.Is(err, ErrNoItems) || len(p.Skipped) != 2 {
		t.Fatalf("err = %v, skipped = %+v", err, p.Skipped)
	}
}

func TestBuildDropsBadItems(t *testing.T) {
	r := testResult()
	r.Recs[0].Items[0].Action = "rm -rf /"
	r.Recs[0].Items[1].Path = "relative/path"
	p, err := Build(testNode, testJob, r, finished, Selection{Review: true})
	if err != nil {
		t.Fatal(err)
	}
	if len(p.Items) != 1 || p.Items[0].ID != "downloads/1" || p.Skipped[0].Reason != SkipBadItem {
		t.Fatalf("items = %+v, skipped = %+v", p.Items, p.Skipped)
	}
	if _, err := Build(testNode, testJob, r, finished, Selection{ItemIDs: []string{"xcode/1"}}); !errors.Is(err, ErrBadInput) {
		t.Fatalf("named bad item: %v", err)
	}
}

func TestBuildToolItem(t *testing.T) {
	r := schema.ScanResult{Recs: []schema.ScanRec{{ID: "docker-images", Group: "review", Items: []schema.CleanupItem{
		{ID: "docker-images/1", Action: schema.ActionDockerPruneImages, Path: "~/Library/Containers/com.docker.docker", Bytes: 9, Params: map[string]int64{schema.ParamUntilHours: 168}},
	}}}}
	p, err := Build(testNode, testJob, r, finished, Selection{Review: true})
	if err != nil || len(p.Items) != 1 || p.Items[0].Params[schema.ParamUntilHours] != 168 {
		t.Fatalf("plan = %+v, err = %v", p, err)
	}
}
