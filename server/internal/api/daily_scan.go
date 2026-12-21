package api

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"time"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// dailyScans is the part of scan.Scheduler that the server uses.
type dailyScans interface {
	Seen(ctx context.Context, orgID uuid.UUID, node store.Node)
	State(ctx context.Context, orgID uuid.UUID, node store.Node, points []scan.MountUse) (scan.DailyState, error)
}

// dailyHintRange is the range of the disk points for the suggestion.
const dailyHintRange = 7 * 24 * time.Hour

var errScansOff = errors.New("disk scans are off for this node")

func (s *Server) handleGetDailyScan(c echo.Context) error {
	node, err := s.dailyNode(c)
	if err != nil {
		return err
	}
	return s.replyDailyState(c, node)
}

func (s *Server) handlePutDailyScan(c echo.Context) error {
	node, err := s.dailyNode(c)
	if err != nil {
		return err
	}
	body, err := io.ReadAll(c.Request().Body)
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	// On must tell a missing key from null, so it stays raw.
	var in struct {
		On      json.RawMessage `json:"on"`
		HourUTC *int            `json:"hour_utc"`
	}
	if err := json.Unmarshal(body, &in); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	var on *bool
	if in.On != nil && string(in.On) != "null" {
		if err := json.Unmarshal(in.On, &on); err != nil {
			return echo.NewHTTPError(http.StatusBadRequest, "on must be true, false or null")
		}
	}
	if h := in.HourUTC; h != nil && (*h < 0 || *h > 23) {
		return echo.NewHTTPError(http.StatusBadRequest, "hour_utc must be from 0 to 23")
	}
	t, _ := authctx.TokenFrom(c)
	ctx := c.Request().Context()
	turnOn := on != nil && *on
	if turnOn && !s.scans.DiskCareAllowed(ctx, t.OrgID) {
		return &codedError{Status: http.StatusPaymentRequired, Code: "plan_limit", Message: "daily scans need a paid plan"}
	}
	if turnOn && refuses(s.samplerAllows(t.OrgID, node.ID), schema.AllowDiskScan) {
		return errSamplerScanOff(node.DisplayName)
	}
	node, err = s.store.EditNode(ctx, t.OrgID, node.ID, func(n *store.Node) error {
		if turnOn && !n.AllowDiskScan {
			return errScansOff
		}
		d := store.DailyScan{}
		if n.DailyScan != nil {
			d = *n.DailyScan
		}
		if in.On != nil {
			d.On = on
		}
		if in.HourUTC != nil {
			d.HourUTC = in.HourUTC
		}
		n.DailyScan = &d
		return nil
	})
	if errors.Is(err, errScansOff) {
		return echo.NewHTTPError(http.StatusConflict, err.Error())
	}
	if err != nil {
		return err
	}
	s.audit(c, "daily_scan_set", "node", node.ID, "on", on, "hour_utc", node.DailyScan.Hour())
	s.broadcastNode(t.OrgID, node)
	return s.replyDailyState(c, node)
}

func (s *Server) handleDailyScanHint(c echo.Context) error {
	node, err := s.dailyNode(c)
	if err != nil {
		return err
	}
	var in wire.DailyScanHintAction
	if err := c.Bind(&in); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	if in.Action != "later" && in.Action != "never" {
		return echo.NewHTTPError(http.StatusBadRequest, "action must be later or never")
	}
	t, _ := authctx.TokenFrom(c)
	until := time.Now().UTC().Add(scan.HintLater)
	node, err = s.store.EditNode(c.Request().Context(), t.OrgID, node.ID, func(n *store.Node) error {
		d := store.DailyScan{}
		if n.DailyScan != nil {
			d = *n.DailyScan
		}
		if in.Action == "never" {
			d.HintNever = true
		} else {
			d.HintUntil = &until
		}
		n.DailyScan = &d
		return nil
	})
	if err != nil {
		return err
	}
	s.audit(c, "daily_scan_hint", "node", node.ID, "action", in.Action)
	s.broadcastNode(t.OrgID, node)
	return c.NoContent(http.StatusNoContent)
}

// dailyNode loads the node of the path. 503 when daily scans are off.
func (s *Server) dailyNode(c echo.Context) (store.Node, error) {
	if s.dailyScans == nil || s.scans == nil {
		return store.Node{}, echo.NewHTTPError(http.StatusServiceUnavailable, "disk scans are off on this server")
	}
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return store.Node{}, echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	t, _ := authctx.TokenFrom(c)
	return s.store.GetNode(c.Request().Context(), t.OrgID, id)
}

func (s *Server) replyDailyState(c echo.Context, node store.Node) error {
	t, _ := authctx.TokenFrom(c)
	ctx := c.Request().Context()
	st, err := s.dailyScans.State(ctx, t.OrgID, node, s.dailyPoints(ctx, t.OrgID, node.ID))
	if err != nil {
		return err
	}
	return c.JSON(http.StatusOK, st.Wire())
}

// dailyPoints gives the disk points of the last 7 days. With no history,
// it gives none and the state has no suggestion.
func (s *Server) dailyPoints(ctx context.Context, orgID, nodeID uuid.UUID) []scan.MountUse {
	now := time.Now().UTC()
	res, err := s.query.Disks(ctx, orgID, nodeID, now.Add(-dailyHintRange), now)
	if err != nil {
		if !errors.Is(err, query.ErrNoHistory) {
			s.log.Warn("api: daily scan: disk points", "node", nodeID, "err", err)
		}
		return nil
	}
	out := make([]scan.MountUse, 0, len(res.Points))
	for _, p := range res.Points {
		out = append(out, scan.MountUse{Mount: p.Mount, At: p.TS, Used: p.Used, Total: p.Total})
	}
	return out
}
