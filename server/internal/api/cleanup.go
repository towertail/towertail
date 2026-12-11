package api

import (
	"errors"
	"net/http"
	"strings"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/cleanup"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// needCleanup gives 503 when the server has no cleanup plans.
func (s *Server) needCleanup(next echo.HandlerFunc) echo.HandlerFunc {
	return func(c echo.Context) error {
		if s.cleanup == nil {
			return &codedError{Status: http.StatusServiceUnavailable, Code: "cleanup_unavailable", Message: "Cleanup plans are not available on this server."}
		}
		return next(c)
	}
}

// cleanupNode gives the org and the node of the path. An unknown node gives 404.
func (s *Server) cleanupNode(c echo.Context) (store.Token, uuid.UUID, error) {
	t, _ := authctx.TokenFrom(c)
	nodeID, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return t, uuid.Nil, echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	if _, err := s.store.GetNode(c.Request().Context(), t.OrgID, nodeID); err != nil {
		return t, uuid.Nil, err
	}
	return t, nodeID, nil
}

func (s *Server) handleListCleanupPlans(c echo.Context) error {
	t, nodeID, err := s.cleanupNode(c)
	if err != nil {
		return err
	}
	plans, err := s.cleanup.List(c.Request().Context(), t.OrgID, nodeID)
	if err != nil {
		return cleanupError(err)
	}
	out := wire.CleanupPlanList{Plans: make([]wire.CleanupPlan, 0, len(plans))}
	for _, p := range plans {
		out.Plans = append(out.Plans, p.Wire())
	}
	return c.JSON(http.StatusOK, out)
}

func (s *Server) handleCleanupDraft(c echo.Context) error {
	t, nodeID, err := s.cleanupNode(c)
	if err != nil {
		return err
	}
	var req wire.CleanupDraftRequest
	if err := c.Bind(&req); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	p, err := s.cleanup.Draft(c.Request().Context(), t.OrgID, nodeID, req.JobID, selection(req))
	if err != nil {
		return cleanupError(err)
	}
	return c.JSON(http.StatusOK, p.Wire())
}

func (s *Server) handleRequestCleanupPlan(c echo.Context) error {
	t, nodeID, err := s.cleanupNode(c)
	if err != nil {
		return err
	}
	var req wire.CleanupPlanRequest
	if err := c.Bind(&req); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	by := userOf(t)
	p, same, err := s.cleanup.Request(c.Request().Context(), t.OrgID, nodeID, cleanup.Request{
		JobID: req.JobID, Selection: selection(req.CleanupDraftRequest), Digest: req.Digest,
		Source: cleanup.SourceUser, By: &by, Client: store.NormalizeClient(req.Client), Note: req.Note,
	})
	if err != nil {
		return cleanupError(err)
	}
	s.audit(c, "cleanup_plan_request", "cleanup_plan", p.ID, "node_id", nodeID, "items", len(p.Items), "bytes", p.TotalBytes, "same", same)
	code := http.StatusCreated
	if same {
		code = http.StatusOK
	}
	return c.JSON(code, wire.CleanupPlanReply{Plan: p.Wire(), Same: same})
}

func (s *Server) handleGetCleanupPlan(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	id, err := uuid.Parse(c.Param("plan"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad plan id")
	}
	p, err := s.cleanup.Get(c.Request().Context(), t.OrgID, id)
	if err != nil {
		return cleanupError(err)
	}
	return c.JSON(http.StatusOK, p.Wire())
}

func (s *Server) handleDismissCleanupPlan(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	id, err := uuid.Parse(c.Param("plan"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad plan id")
	}
	p, err := s.cleanup.Dismiss(c.Request().Context(), t.OrgID, id, userOf(t))
	if err != nil {
		return cleanupError(err)
	}
	s.audit(c, "cleanup_plan_dismiss", "cleanup_plan", p.ID, "node_id", p.NodeID)
	return c.JSON(http.StatusOK, p.Wire())
}

func selection(r wire.CleanupDraftRequest) cleanup.Selection {
	return cleanup.Selection{RecIDs: r.RecIDs, ItemIDs: r.ItemIDs, Review: r.Review}
}

// userOf gives the user of the token, else the token.
func userOf(t store.Token) uuid.UUID {
	if t.UserID != nil {
		return *t.UserID
	}
	return t.ID
}

// cleanupError maps the errors of the cleanup package to HTTP errors.
func cleanupError(err error) error {
	if err == nil {
		return nil
	}
	msg := strings.TrimPrefix(err.Error(), "cleanup: ")
	switch {
	case errors.Is(err, cleanup.ErrPlan):
		return &codedError{Status: http.StatusPaymentRequired, Code: "plan_limit", Message: "cleanup plans need a paid plan"}
	case errors.Is(err, cleanup.ErrNoScan):
		return &codedError{Status: http.StatusConflict, Code: "no_scan", Message: "the host has no finished full disk scan"}
	case errors.Is(err, cleanup.ErrDigest):
		return &codedError{Status: http.StatusConflict, Code: "digest_mismatch", Message: "The scan changed. Make the plan again."}
	case errors.Is(err, cleanup.ErrFinal):
		return &codedError{Status: http.StatusConflict, Code: "conflict", Message: msg}
	case errors.Is(err, cleanup.ErrTooMany):
		return &codedError{Status: http.StatusConflict, Code: "too_many_plans", Message: msg}
	case errors.Is(err, cleanup.ErrNoItems):
		return &codedError{Status: http.StatusBadRequest, Code: "no_items", Message: msg}
	case errors.Is(err, cleanup.ErrBadInput):
		return &codedError{Status: http.StatusBadRequest, Code: "bad_request", Message: msg}
	}
	return scanError(err)
}
