package api

import (
	"encoding/json"
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/agents"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// handleControlNext is a short long-poll: samplers call this every
// heartbeat. We don't block here — we return 204 immediately if nothing
// is waiting. A blocking implementation can be added once we measure
// how noisy the poll is.
func (s *Server) handleControlNext(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	if t.Kind != store.TokenKindSampler || t.NodeID == nil {
		return echo.NewHTTPError(http.StatusForbidden, "sampler token required")
	}
	s.noteAllows(c.Request().Context(), c.Request().Header, t.OrgID, *t.NodeID, nil)
	msg, err := s.store.ClaimControl(c.Request().Context(), *t.NodeID)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			return c.NoContent(http.StatusNoContent)
		}
		return err
	}
	return c.JSON(http.StatusOK, wire.ControlNextResponse{
		ID:      msg.ID.String(),
		Kind:    msg.Kind,
		Payload: msg.Payload,
	})
}

// Limits of the grace time between SIGTERM and SIGKILL, in seconds.
const (
	defaultKillGraceS = 5
	maxKillGraceS     = 60
)

// parseStartTS reads an RFC 3339 time or Unix seconds. It gives RFC 3339.
func parseStartTS(v string) (string, bool) {
	if t, err := time.Parse(time.RFC3339Nano, v); err == nil {
		return t.UTC().Format(time.RFC3339Nano), true
	}
	if sec, err := strconv.ParseInt(v, 10, 64); err == nil && sec > 0 {
		return time.Unix(sec, 0).UTC().Format(time.RFC3339Nano), true
	}
	return "", false
}

// handleKillProcess enqueues a kill_process control message. With tree, the
// sampler stops the process and its children. The sampler does the work
// later, so the reply is 202 with no result.
func (s *Server) handleKillProcess(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	ctx := c.Request().Context()
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	// The node must belong to the org of the caller.
	node, err := s.store.GetNode(ctx, t.OrgID, id)
	if err != nil {
		return err
	}
	pidStr := c.QueryParam("pid")
	pid64, err := strconv.ParseInt(pidStr, 10, 32)
	if err != nil || pid64 == 0 {
		return echo.NewHTTPError(http.StatusBadRequest, "pid required")
	}
	payload := wire.KillProcessPayload{PID: int32(pid64)}
	if v := c.QueryParam("start_ts"); v != "" {
		ts, ok := parseStartTS(v)
		if !ok {
			return echo.NewHTTPError(http.StatusBadRequest, "start_ts must be an RFC 3339 time or Unix seconds")
		}
		payload.StartTS = ts
	}
	if v := c.QueryParam("tree"); v != "" {
		payload.Tree, err = strconv.ParseBool(v)
		if err != nil {
			return echo.NewHTTPError(http.StatusBadRequest, "tree must be 1 or true")
		}
	}
	if v := c.QueryParam("grace_s"); v != "" {
		g, err := strconv.Atoi(v)
		if err != nil || g < 1 || g > maxKillGraceS {
			return echo.NewHTTPError(http.StatusBadRequest, "grace_s must be 1 to 60")
		}
		payload.GraceS = g
	}
	var extra []any
	if payload.Tree {
		if payload.StartTS == "" {
			return &codedError{Status: http.StatusBadRequest, Code: "start_ts_required", Message: "start_ts is required with tree"}
		}
		if !s.agents.Supports(ctx, t.OrgID, id) {
			return errSamplerTooOld
		}
		if payload.GraceS == 0 {
			payload.GraceS = defaultKillGraceS
		}
		extra = append(extra, "tree", true, "start_ts", payload.StartTS, "grace_s", payload.GraceS)
		if key, ok := agents.KeyOf(payload.PID, payload.StartTS); ok {
			if _, title, found := s.agents.Session(id, key); found {
				extra = append(extra, "title", title)
			}
		}
	} else {
		payload.GraceS = 0
		if payload.StartTS != "" {
			extra = append(extra, "start_ts", payload.StartTS)
		}
	}
	if refuses(s.samplerAllows(t.OrgID, id), schema.AllowControl) {
		return errSamplerControlOff(node.DisplayName)
	}
	body, _ := json.Marshal(payload)
	if err := s.store.EnqueueControl(ctx, store.ControlMessage{NodeID: id, Kind: store.ControlKindKillProcess, Payload: body}); err != nil {
		return err
	}
	s.audit(c, "kill_process", "node", id, append([]any{"pid", pid64}, extra...)...)
	return c.NoContent(http.StatusAccepted)
}
