package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

type fixedLimits int

func (d fixedLimits) HistoryDays(context.Context, uuid.UUID) int { return int(d) }
func (d fixedLimits) MaxNodes(context.Context, uuid.UUID) int    { return -1 }

func rangeCtx(t *testing.T, query string) echo.Context {
	t.Helper()
	e := echo.New()
	req := httptest.NewRequest(http.MethodGet, "/v1/nodes/x/history?"+query, nil)
	c := e.NewContext(req, httptest.NewRecorder())
	c.SetParamNames("id")
	c.SetParamValues(uuid.NewString())
	authctx.Set(c, store.Token{OrgID: uuid.New(), Kind: store.TokenKindUser})
	return c
}

// fleetCtx is a context without :id, as the fleet route has it.
func fleetCtx(t *testing.T, query string) echo.Context {
	t.Helper()
	e := echo.New()
	req := httptest.NewRequest(http.MethodGet, "/v1/history?"+query, nil)
	c := e.NewContext(req, httptest.NewRecorder())
	authctx.Set(c, store.Token{OrgID: uuid.New(), Kind: store.TokenKindUser})
	return c
}

func TestParseRange(t *testing.T) {
	const plan = 30 * 24 * time.Hour
	for _, c := range []struct {
		name  string
		plan  query.Limits
		ctx   func(*testing.T, string) echo.Context
		query string
		check func(*testing.T, historyRange)
	}{
		{"clamps to plan", fixedLimits(30), rangeCtx, "from=now-2160h", func(t *testing.T, r historyRange) {
			if got := time.Since(r.From); !r.Clamped || got > plan+time.Minute || got < plan-time.Minute {
				t.Fatalf("range = %+v (from %v ago), want clamped to 30 days", r, got)
			}
		}},
		// A range that ends before the oldest allowed time becomes empty.
		{"to before limit", fixedLimits(30), rangeCtx, "from=now-2160h&to=now-1440h", func(t *testing.T, r historyRange) {
			if !r.Clamped || !r.To.Equal(r.From) {
				t.Fatalf("range = %+v, want an empty clamped range", r)
			}
		}},
		{"without id", nil, fleetCtx, "from=now-2h", func(t *testing.T, r historyRange) {
			if got := r.To.Sub(r.From); got < 119*time.Minute || got > 121*time.Minute {
				t.Fatalf("range = %v, want 2h", got)
			}
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := &Server{query: query.NewService(nil, nil, c.plan, nil)}
			c.check(t, s.parseRange(c.ctx(t, c.query), time.Hour))
		})
	}
}

func TestFleetHistoryRejectsLongRange(t *testing.T) {
	s := &Server{query: query.NewService(nil, nil, nil, nil)}
	q := "nodes=" + uuid.NewString() + "&metrics=cpu&from=now-48h"
	err := s.handleFleetHistory(fleetCtx(t, q))
	he, ok := err.(*echo.HTTPError)
	if !ok || he.Code != http.StatusBadRequest {
		t.Fatalf("err = %v, want 400", err)
	}
}

func TestFleetHistoryAcceptsNFSNames(t *testing.T) {
	s := &Server{query: query.NewService(nil, nil, nil, nil)}
	q := "nodes=" + uuid.NewString() + "&metrics=nfs_mounts,nfs_resets,kernel_panics&from=now-1h"
	err := s.handleFleetHistory(fleetCtx(t, q))
	if he, ok := err.(*echo.HTTPError); ok && he.Code == http.StatusBadRequest {
		t.Fatalf("err = %v, want no 400", err)
	}
	if got, err := parseMetricList("nfs_mounts,nfs_resets,kernel_panics", maxHistoryMetrics); err != nil || len(got) != 3 {
		t.Errorf("list = %v, %v", got, err)
	}
}

func TestFleetHistoryBadParams(t *testing.T) {
	s := &Server{query: query.NewService(nil, nil, nil, nil)}
	id := uuid.NewString()
	tooMany := id
	for range 200 {
		tooMany += "," + uuid.NewString()
	}
	for _, q := range []string{"metrics=cpu", "nodes=" + id, "nodes=nope&metrics=cpu", "nodes=" + id + "&metrics=a,b,c,d,e,f,g,h,i", "nodes=" + tooMany + "&metrics=cpu", "nodes=" + id + "&metrics=,"} {
		err := s.handleFleetHistory(fleetCtx(t, q))
		if he, ok := err.(*echo.HTTPError); !ok || he.Code != http.StatusBadRequest {
			t.Errorf("%q: err = %v, want 400", q, err)
		}
	}
}

func TestFleetRangeClampsToPlan(t *testing.T) {
	s := &Server{query: query.NewService(nil, nil, fixedLimits(1), nil)}
	r, err := s.parseFleetRange(fleetCtx(t, "from=now-30h&to=now-8h"))
	if err != nil {
		t.Fatal(err)
	}
	if !r.Clamped {
		t.Fatal("clamped = false, want true")
	}
	if got := time.Since(r.From); got > 24*time.Hour+time.Minute || got < 24*time.Hour-time.Minute {
		t.Fatalf("from is %v ago, want 24h", got)
	}
}

func TestFleetRangeDefault(t *testing.T) {
	s := &Server{query: query.NewService(nil, nil, nil, nil)}
	r, err := s.parseFleetRange(fleetCtx(t, ""))
	if err != nil {
		t.Fatal(err)
	}
	if got := r.To.Sub(r.From); got != 30*time.Minute {
		t.Fatalf("range = %v, want 30m", got)
	}
}

func TestHistoryMultiResponseShape(t *testing.T) {
	id := uuid.New()
	out := wire.NodeHistoryMultiResponse{
		NodeHistorySeries: wire.NodeHistorySeries{NodeID: id, Series: map[string][]wire.NodeHistoryPoint{
			"cpu": {{TS: time.Unix(0, 0).UTC(), Value: 1, Max: 2}},
		}},
		Resolution: "raw",
	}
	b, err := json.Marshal(out)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"node_id", "series", "from", "to", "resolution"} {
		if _, ok := m[k]; !ok {
			t.Errorf("missing key %q in %s", k, b)
		}
	}
	if _, ok := m["clamped"]; ok {
		t.Errorf("clamped must be omitted when false: %s", b)
	}

	old, _ := json.Marshal(wire.NodeHistoryResponse{NodeID: id, Metric: "cpu", Resolution: "raw", Points: []wire.NodeHistoryPoint{}})
	if want := `{"node_id":"` + id.String() + `","metric":"cpu","resolution":"raw","points":[]}`; string(old) != want {
		t.Errorf("old shape = %s, want %s", old, want)
	}
}
