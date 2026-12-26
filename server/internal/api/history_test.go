package api

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/store"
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

func TestFleetHistoryRejectsLongRange(t *testing.T) {
	s := &Server{query: query.NewService(nil, nil, nil, nil)}
	q := "nodes=" + uuid.NewString() + "&metrics=cpu&from=now-48h"
	err := s.handleFleetHistory(fleetCtx(t, q))
	he, ok := err.(*echo.HTTPError)
	if !ok || he.Code != http.StatusBadRequest {
		t.Fatalf("err = %v, want 400", err)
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

// historyReader gives the same points for each query.
type historyReader struct {
	query.Reader
	series map[uuid.UUID]map[string][]clickhouse.HistoryPoint
	got    clickhouse.HistoryMultiQuery
}

func (r *historyReader) QueryHistoryMulti(_ context.Context, q clickhouse.HistoryMultiQuery) (map[uuid.UUID]map[string][]clickhouse.HistoryPoint, time.Duration, error) {
	r.got = q
	return r.series, q.Step, nil
}

func TestHistoryRange(t *testing.T) {
	const day = 24 * time.Hour
	id := uuid.NewString()
	for _, tc := range []struct {
		name     string
		days     int
		fleet    bool
		query    string
		from, to time.Duration // before now
		step     time.Duration
		clamped  bool
	}{
		{"node default", 0, false, "", time.Hour, 0, time.Minute, false},
		{"node plan limit", 30, false, "from=now-2160h&step=1h", 30 * day, 0, time.Hour, true},
		// A range that ends before the oldest allowed time becomes empty.
		{"node to before limit", 30, false, "metrics=cpu&from=now-2160h&to=now-1440h", 30 * day, 30 * day, time.Minute, true},
		{"fleet default", 0, true, "", 30 * time.Minute, 0, time.Minute, false},
		{"fleet plan limit", 1, true, "from=now-30h&to=now-8h", day, 8 * time.Hour, time.Minute, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			rd := &historyReader{}
			s := chServer(rd, fixedLimits(tc.days))
			c, handle := rangeCtx(t, tc.query), s.handleHistory
			if tc.fleet {
				c, handle = fleetCtx(t, "nodes="+id+"&metrics=cpu&"+tc.query), s.handleFleetHistory
			}
			if err := handle(c); err != nil {
				t.Fatal(err)
			}
			now := time.Now()
			if d := now.Sub(rd.got.From) - tc.from; d < 0 || d > time.Minute {
				t.Errorf("from is %v ago, want %v", now.Sub(rd.got.From), tc.from)
			}
			if d := now.Sub(rd.got.To) - tc.to; d < 0 || d > time.Minute {
				t.Errorf("to is %v ago, want %v", now.Sub(rd.got.To), tc.to)
			}
			if rd.got.Step != tc.step {
				t.Errorf("step = %v, want %v", rd.got.Step, tc.step)
			}
			body := c.Response().Writer.(*httptest.ResponseRecorder).Body.Bytes()
			if jsonHas(body, `"clamped":true`) != tc.clamped {
				t.Errorf("clamped is not %v: %s", tc.clamped, body)
			}
		})
	}
}

func TestHistoryBody(t *testing.T) {
	c := rangeCtx(t, "metric=mem&step=5m")
	id := uuid.MustParse(c.Param("id"))
	at := time.Unix(0, 0).UTC()
	s := chServer(&historyReader{series: map[uuid.UUID]map[string][]clickhouse.HistoryPoint{
		id: {"cpu": {{TS: at, Value: 1, Max: 2}}},
	}}, nil)
	body := func(c echo.Context, handle echo.HandlerFunc) string {
		t.Helper()
		if err := handle(c); err != nil {
			t.Fatal(err)
		}
		return strings.TrimSpace(c.Response().Writer.(*httptest.ResponseRecorder).Body.String())
	}
	node := `{"node_id":"` + id.String() + `",`
	if got, want := body(c, s.handleHistory), node+`"metric":"mem","resolution":"5m0s","points":[]}`; got != want {
		t.Errorf("one metric: %s, want %s", got, want)
	}

	series := node + `"series":{"cpu":[{"ts":"1970-01-01T00:00:00Z","value":1,"max":2}],"mem":[]}`
	const window = `"from":"1970-01-01T00:00:00Z","to":"1970-01-01T01:00:00Z","resolution":"1m0s"`
	c = rangeCtx(t, "metrics=cpu,mem&from=1970-01-01T00:00:00Z&to=1970-01-01T01:00:00Z")
	c.SetParamValues(id.String())
	if got, want := body(c, s.handleHistory), series+","+window+"}"; got != want {
		t.Errorf("metric list: %s, want %s", got, want)
	}
	// A node with no points has no entry.
	c = fleetCtx(t, "nodes="+uuid.NewString()+","+id.String()+"&metrics=cpu,mem&from=1970-01-01T00:00:00Z&to=1970-01-01T01:00:00Z")
	if got, want := body(c, s.handleFleetHistory), "{"+window+`,"nodes":[`+series+"}]}"; got != want {
		t.Errorf("fleet: %s, want %s", got, want)
	}
}
