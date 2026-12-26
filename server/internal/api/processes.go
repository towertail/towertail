package api

import (
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/labstack/echo/v4"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/wire"
)

const (
	defaultOffenderLimit = 40
	maxOffenderLimit     = 50
	defaultSnapLimit     = 20
	maxSnapLimit         = 50
	maxProcessSeries     = 120
)

// offenderLimit reads the limit value of the range endpoint. A value above the maximum is clamped.
func offenderLimit(v string) (int, error) {
	if v == "" {
		return defaultOffenderLimit, nil
	}
	n, err := strconv.Atoi(v)
	if err != nil || n < 1 {
		return 0, errors.New("bad limit")
	}
	return min(n, maxOffenderLimit), nil
}

// handleProcesses returns the top processes of a node in a range.
func (s *Server) handleProcesses(c echo.Context) error {
	id, err := parseNodeID(c)
	if err != nil {
		return err
	}
	limit, err := offenderLimit(c.QueryParam("limit"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	by, err := query.ParseProcOrder(c.QueryParam("by"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	var series int
	if v := c.QueryParam("series"); v != "" {
		series, err = strconv.Atoi(v)
		if err != nil || series < 0 || series > maxProcessSeries {
			return echo.NewHTTPError(http.StatusBadRequest, "bad series")
		}
	}
	if err := s.requireCH(c); err != nil {
		return err
	}
	t, _ := authctx.TokenFrom(c)
	from, to, now := rangeBounds(c, time.Hour)
	from, clamped := s.query.Clamp(c.Request().Context(), t.OrgID, from, now)
	if to.Before(from) {
		to = from
	}
	r := clickhouse.RangeQuery{OrgID: t.OrgID, NodeID: id, From: from, To: to}
	procs, err := s.ch.TopProcesses(c.Request().Context(), r, by, limit)
	if err != nil {
		return err
	}
	out := wire.NodeProcessesResponse{
		NodeID:    r.NodeID,
		From:      r.From,
		To:        r.To,
		Clamped:   clamped,
		Processes: make([]wire.TopProcess, 0, len(procs)),
	}
	for _, p := range procs {
		out.Processes = append(out.Processes, wire.TopProcess{
			Key:  wire.ProcessKey{Name: p.Name, CmdHash: p.CmdHash},
			Name: p.Name, Cmd: p.Cmd, Repo: p.Repo, Cwd: p.Cwd, Parent: p.Parent,
			CPUPctAvg: p.CPUPctAvg, CPUPctMax: p.CPUPctMax, RSSMax: p.RSSMax, IOBpsAvg: p.IOBpsAvg,
		})
	}
	if series > 0 && len(procs) > 0 {
		if err := s.addProcessSeries(c, &out, r, series); err != nil {
			return err
		}
	}
	return c.JSON(http.StatusOK, out)
}

// addProcessSeries gives each row of out a series of about n points.
func (s *Server) addProcessSeries(c echo.Context, out *wire.NodeProcessesResponse, r clickhouse.RangeQuery, n int) error {
	span := r.To.Sub(r.From)
	step := clickhouse.SeriesStep(span, time.Since(r.From), n)
	keys := make([]wire.ProcessKey, len(out.Processes))
	for i, p := range out.Processes {
		keys[i] = p.Key
	}
	pts, err := s.ch.ProcessSeries(c.Request().Context(), clickhouse.ProcSeriesQuery{RangeQuery: r, Keys: keys, Step: step})
	if err != nil {
		return err
	}
	from := alignDown(r.From, step)
	count := int(r.To.Sub(from)/step) + 1
	out.SeriesFrom, out.SeriesStepS = &from, int(step/time.Second)
	for i := range out.Processes {
		out.Processes[i].Series = denseSeries(pts[out.Processes[i].Key], from, step, count)
	}
	return nil
}

// alignDown gives the last multiple of step, since the Unix epoch, that
// is not after t.
func alignDown(t time.Time, step time.Duration) time.Time {
	s := int64(step / time.Second)
	return time.Unix(t.Unix()/s*s, 0).UTC()
}

// denseSeries puts the points on n slots from "from", one for each step.
// A slot with no point is 0.
func denseSeries(pts []clickhouse.ProcPoint, from time.Time, step time.Duration, n int) *wire.ProcSeries {
	out := &wire.ProcSeries{CPU: make([]float64, n), RSS: make([]uint64, n), IO: make([]float64, n)}
	for _, p := range pts {
		i := int(p.TS.Sub(from) / step)
		if i < 0 || i >= n {
			continue
		}
		out.CPU[i], out.RSS[i], out.IO[i] = p.CPUPct, p.RSS, p.IOBps
	}
	return out
}

// handleProcessesAt returns the top processes of a node at one time.
func (s *Server) handleProcessesAt(c echo.Context) error {
	id, err := parseNodeID(c)
	if err != nil {
		return err
	}
	at := time.Now().UTC()
	if v := c.QueryParam("ts"); v != "" {
		at = parseRangeBound(v, time.Time{})
		if at.IsZero() {
			return echo.NewHTTPError(http.StatusBadRequest, "bad ts")
		}
	}
	by, err := query.ParseProcOrder(c.QueryParam("by"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	limit := defaultSnapLimit
	if v := c.QueryParam("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > maxSnapLimit {
			return echo.NewHTTPError(http.StatusBadRequest, "bad limit")
		}
		limit = n
	}
	if err := s.requireCH(c); err != nil {
		return err
	}
	t, _ := authctx.TokenFrom(c)
	out, err := s.query.ProcessesAt(c.Request().Context(), query.SnapshotRequest{OrgID: t.OrgID, NodeID: id, At: at, By: by, Limit: limit})
	if err != nil {
		return err
	}
	return c.JSON(http.StatusOK, out)
}

// handleProcess returns the points and the facts of one process.
func (s *Server) handleProcess(c echo.Context) error {
	id, err := parseNodeID(c)
	if err != nil {
		return err
	}
	key, err := wire.ParseProcessKey(c.Param("key"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad key")
	}
	if err := s.requireCH(c); err != nil {
		return err
	}
	t, _ := authctx.TokenFrom(c)
	from, to, _ := rangeBounds(c, time.Hour)
	h, err := s.query.ProcessHistory(c.Request().Context(), query.ProcessHistoryRequest{
		OrgID: t.OrgID, NodeID: id, Key: key, From: from, To: to, Step: historyStep(c),
	})
	if errors.Is(err, query.ErrProcessNotFound) {
		return echo.NewHTTPError(http.StatusNotFound, "process not found")
	}
	if err != nil {
		return err
	}
	out := wire.ProcessDetail{
		NodeID: id, Key: key, Name: key.Name, Cmd: h.Cmd, Repo: h.Repo,
		From: h.From, To: h.To, Resolution: resolution(h.Step), Clamped: h.Clamped,
		Points: make([]wire.ProcPoint, 0, len(h.Points)),
	}
	for _, p := range h.Points {
		out.Points = append(out.Points, wire.ProcPoint{TS: p.TS, CPUPct: p.CPUPct, RSS: p.RSS, IOBps: p.IOBps})
	}
	if f := h.Facts; f != nil {
		out.Facts = &wire.ProcessFacts{
			SeenAt: f.SeenAt, PID: f.PID, PPID: f.PPID, Parent: f.Parent, User: f.User, Cwd: f.Cwd,
			State: f.State, Threads: f.Threads, StartTS: f.StartTS, ListenTCP: f.ListenTCP, ListenUDP: f.ListenUDP,
		}
	}
	return c.JSON(http.StatusOK, out)
}
