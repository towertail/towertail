package api

import (
	"net/http"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/agents"
	"github.com/towertail/towertail/server/wire"
)

func (s *Server) handleCreateStopOrder(c echo.Context) error {
	t, user, err := humanUser(c)
	if err != nil {
		return err
	}
	nodeID, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	var req wire.StopOrderRequest
	if err := s.cleanupBody(c, &req); err != nil {
		return err
	}
	stop, opts, err := s.orders.CreateStop(c.Request().Context(), t.OrgID, user, nodeID, req.PID, req.StartTS, req.Tree)
	if err != nil {
		return orderError(err)
	}
	kv := []any{"node_id", nodeID, "pid", req.PID, "start_ts", stop.Wire.StartTS, "tree", req.Tree}
	if key, ok := agents.KeyOf(req.PID, stop.Wire.StartTS); ok {
		if _, title, found := s.agents.Session(nodeID, key); found {
			kv = append(kv, "title", title)
		}
	}
	s.audit(c, "stop_order_create", "stop_order", stop.ID, kv...)
	return c.JSON(http.StatusCreated, wire.StopOrderReply{Order: stop.Out(), Options: opts})
}

func (s *Server) handleApproveStopOrder(c echo.Context) error {
	t, user, err := humanUser(c)
	if err != nil {
		return err
	}
	id, err := uuid.Parse(c.Param("order"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad order id")
	}
	var a schema.CleanupApproval
	if err := s.cleanupBody(c, &a); err != nil {
		return err
	}
	stop, err := s.orders.ApproveStop(c.Request().Context(), t.OrgID, user, id, a)
	if err != nil {
		s.audit(c, "stop_order_approve_failed", "stop_order", id, "user_id", user, "err", err.Error())
		return orderError(err)
	}
	s.audit(c, "stop_order_approve", "stop_order", id, "node_id", stop.NodeID, "user_id", user, "pid", stop.Wire.PID)
	return c.JSON(http.StatusOK, stop.Out())
}

func (s *Server) handleGetStopOrder(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	id, err := uuid.Parse(c.Param("order"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad order id")
	}
	stop, err := s.orders.GetStop(c.Request().Context(), t.OrgID, id)
	if err != nil {
		return orderError(err)
	}
	return c.JSON(http.StatusOK, stop.Out())
}

func (s *Server) handleStopReport(c echo.Context) error {
	org, node, err := samplerNode(c)
	if err != nil {
		return err
	}
	id, err := uuid.Parse(c.Param("order"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad order id")
	}
	var r schema.StopReport
	if err := s.cleanupBody(c, &r); err != nil {
		return err
	}
	if _, err := s.orders.ReportStop(c.Request().Context(), org, node, id, r); err != nil {
		return orderError(err)
	}
	switch r.Code {
	case schema.BadSignature, schema.UnknownKey, schema.WrongHost:
		s.log.Warn("audit", "action", "stop_order_refused", "resource", "stop_order", "id", id,
			"org_id", org, "node_id", node, "code", r.Code, "reason", r.Reason)
	default:
		s.audit(c, "stop_order_report", "stop_order", id, "node_id", node, "state", r.State, "code", r.Code)
	}
	return c.NoContent(http.StatusNoContent)
}
