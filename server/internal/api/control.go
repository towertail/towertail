package api

import (
	"errors"
	"net/http"

	"github.com/labstack/echo/v4"

	"github.com/towertail/towertail/server/authctx"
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

// handleKillProcess refuses the stop of an old app. A stop needs a
// signature: see the stop order routes.
func (s *Server) handleKillProcess(echo.Context) error {
	return &codedError{Status: http.StatusGone, Code: "app_too_old", Message: "Update the Towertail app to stop processes. On the web, load the page again."}
}
