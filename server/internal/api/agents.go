package api

import (
	"compress/gzip"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/agents"
	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/wire"
)

// maxAgentDetailBytes is the limit of the detail body, before and after
// gunzip.
const maxAgentDetailBytes = 2 << 20

const defaultAgentsLimit = 50

var errSamplerTooOld = &codedError{
	Status:  http.StatusConflict,
	Code:    "sampler_too_old",
	Message: "The sampler of this host is too old. Update it in the Towertail app.",
}

func (s *Server) handleRequestAgentDetail(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	ctx := c.Request().Context()
	nodeID, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	pid, err := strconv.ParseInt(c.QueryParam("pid"), 10, 32)
	if err != nil || pid <= 0 {
		return echo.NewHTTPError(http.StatusBadRequest, "pid required")
	}
	start, err := time.Parse(time.RFC3339Nano, c.QueryParam("start_ts"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "start_ts must be an RFC 3339 time")
	}
	if _, err := s.store.GetNode(ctx, t.OrgID, nodeID); err != nil {
		return err
	}
	if !s.agents.Supports(ctx, t.OrgID, nodeID) {
		return errSamplerTooOld
	}
	job, err := s.details.Request(ctx, t.OrgID, nodeID, int32(pid), start, t.ID)
	if err != nil {
		return err
	}
	s.audit(c, "agent_detail_request", "node", nodeID, "job_id", job.ID, "pid", pid)
	return c.JSON(http.StatusAccepted, job)
}

func (s *Server) handleGetAgentDetail(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	id, err := uuid.Parse(c.Param("job"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad job id")
	}
	job, err := s.details.Job(t.OrgID, id)
	if err != nil {
		return agentJobError(err)
	}
	return c.JSON(http.StatusOK, job)
}

func (s *Server) handleAgentDetailResult(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	ctx := c.Request().Context()
	id, err := uuid.Parse(c.Param("job"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad job id")
	}
	if t.NodeID == nil {
		return echo.NewHTTPError(http.StatusForbidden, "sampler token required")
	}
	var r io.Reader = http.MaxBytesReader(c.Response().Writer, c.Request().Body, maxAgentDetailBytes)
	if strings.EqualFold(c.Request().Header.Get(echo.HeaderContentEncoding), "gzip") {
		zr, err := gzip.NewReader(r)
		if err != nil {
			return echo.NewHTTPError(http.StatusBadRequest, "bad gzip")
		}
		defer zr.Close()
		r = io.LimitReader(zr, maxAgentDetailBytes+1)
	}
	body, err := io.ReadAll(r)
	if err != nil {
		return bodyError(err)
	}
	if len(body) > maxAgentDetailBytes {
		return echo.NewHTTPError(http.StatusRequestEntityTooLarge, "body too large")
	}
	var d wire.AgentDetail
	if err := json.Unmarshal(body, &d); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad detail body")
	}
	node, err := s.store.GetNode(ctx, t.OrgID, *t.NodeID)
	if err != nil {
		return err
	}
	if node.HideProcFolders {
		hideFolders(&d)
	}
	if _, err := s.details.Result(ctx, t.OrgID, *t.NodeID, id, d); err != nil {
		return agentJobError(err)
	}
	return c.NoContent(http.StatusNoContent)
}

// hideFolders clears the folders of the rows. The sampler already drops
// them for a node that hides folders.
func hideFolders(d *wire.AgentDetail) {
	for _, rows := range [][]schema.ProcSample{d.Chain, d.Tree} {
		for i := range rows {
			rows[i].Cwd, rows[i].Repo = "", ""
		}
	}
	if d.Agent != nil {
		d.Agent.Cwd, d.Agent.Repo = "", ""
	}
}

func agentJobError(err error) error {
	switch {
	case errors.Is(err, agents.ErrJobNotFound):
		return echo.NewHTTPError(http.StatusNotFound, "job not found")
	case errors.Is(err, agents.ErrJobNode):
		return echo.NewHTTPError(http.StatusForbidden, "the job is not for the node of this token")
	}
	return err
}

// handleNodeAgents gives the AI sessions of a node over a range. The
// default range is the last hour.
func (s *Server) handleNodeAgents(c echo.Context) error {
	id, err := parseNodeID(c)
	if err != nil {
		return err
	}
	limit, err := intParam(c, "limit", defaultAgentsLimit, query.MaxAgents)
	if err != nil {
		return err
	}
	by := c.QueryParam("by")
	if by != "" && by != "cpu" && by != "mem" {
		return echo.NewHTTPError(http.StatusBadRequest, query.ErrBadAgentOrder.Error())
	}
	var series int
	if v := c.QueryParam("series"); v != "" {
		series, err = strconv.Atoi(v)
		if err != nil || series < 0 || series > query.MaxAgentSeries {
			return echo.NewHTTPError(http.StatusBadRequest, "bad series")
		}
	}
	// With no client, the query service answers 503.
	if s.ch != nil {
		if err := s.requireCH(c); err != nil {
			return err
		}
	}
	t, _ := authctx.TokenFrom(c)
	ctx := c.Request().Context()
	if _, err := s.store.GetNode(ctx, t.OrgID, id); err != nil {
		return err
	}
	from, to, _ := rangeBounds(c, time.Hour)
	out, err := s.query.Agents(ctx, query.AgentsRequest{OrgID: t.OrgID, NodeID: id, From: from, To: to, Limit: limit, By: by, Series: series})
	if err != nil {
		return fleetQueryError(err)
	}
	return c.JSON(http.StatusOK, out)
}
