package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"time"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/actions"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

func (s *Server) handleListNodes(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	nodes, err := s.store.ListNodes(c.Request().Context(), t.OrgID)
	if err != nil {
		return err
	}
	out := make([]nodeView, 0, len(nodes))
	for _, n := range nodes {
		out = append(out, s.nodeView(t.OrgID, n))
	}
	return c.JSON(http.StatusOK, out)
}

func (s *Server) handleCreateNode(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	var n store.Node
	if err := c.Bind(&n); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	if n.ID == uuid.Nil {
		n.ID = uuid.New()
	}
	n.DailyScan = nil
	if old, err := s.store.GetNode(c.Request().Context(), t.OrgID, n.ID); err == nil {
		n.DailyScan = old.DailyScan
	}
	if err := s.checkNodeLimit(c.Request().Context(), t.OrgID, n.ID); err != nil {
		return err
	}
	if err := s.store.PutNode(c.Request().Context(), t.OrgID, n); err != nil {
		return err
	}
	s.ranks.drop(t.OrgID)
	s.audit(c, "create", "node", n.ID, "name", n.DisplayName, "kind", n.Kind)
	s.broadcastNode(t.OrgID, n)
	return c.JSON(http.StatusCreated, s.nodeView(t.OrgID, n))
}

// checkNodeLimit replies 402 when a new node goes above the plan limit.
// An update of a node that exists always passes.
func (s *Server) checkNodeLimit(ctx context.Context, orgID, id uuid.UUID) error {
	if s.limits == nil {
		return nil
	}
	max := s.limits.MaxNodes(ctx, orgID)
	if max < 0 {
		return nil
	}
	if _, err := s.store.GetNode(ctx, orgID, id); err == nil {
		return nil
	} else if !errors.Is(err, store.ErrNotFound) {
		return err
	}
	nodes, err := s.store.ListNodes(ctx, orgID)
	if err != nil {
		return err
	}
	if len(nodes) >= max {
		return echo.NewHTTPError(http.StatusPaymentRequired, fmt.Sprintf("the plan allows %d hosts", max))
	}
	return nil
}

func (s *Server) handleGetNode(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	n, err := s.store.GetNode(c.Request().Context(), t.OrgID, id)
	if err != nil {
		return err
	}
	return c.JSON(http.StatusOK, s.nodeView(t.OrgID, n))
}

func (s *Server) handleUpdateNode(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	body, err := io.ReadAll(c.Request().Body)
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	var n store.Node
	if err := json.Unmarshal(body, &n); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	// A client that does not know allowDiskScan, allowCleanup, hideProcFolders,
	// ignoredProcs, machineId, mutedSignals or the rule keys keeps the
	// stored values. Such a client also does not know customLongProc.
	var opt struct {
		AllowDiskScan      *bool           `json:"allowDiskScan"`
		AllowCleanup       *bool           `json:"allowCleanup"`
		HideProcFolders    *bool           `json:"hideProcFolders"`
		IgnoredProcs       json.RawMessage `json:"ignoredProcs"`
		MachineID          *string         `json:"machineId"`
		MutedSignals       json.RawMessage `json:"mutedSignals"`
		ThresholdOverrides json.RawMessage `json:"thresholdOverrides"`
		AlertOverrides     json.RawMessage `json:"alertOverrides"`
		RulesOrigin        json.RawMessage `json:"rulesOrigin"`
		CustomAgents       json.RawMessage `json:"customAgents"`
	}
	_ = json.Unmarshal(body, &opt)
	// The decode of the body sets the overrides from customThresholds only
	// when the body has no thresholdOverrides key.
	legacy := n.ThresholdOverrides
	// Only the daily scan routes change dailyScan.
	n.DailyScan = nil
	old, err := s.store.GetNode(c.Request().Context(), t.OrgID, id)
	if err == nil {
		n.DailyScan = old.DailyScan
	} else if !errors.Is(err, store.ErrNotFound) {
		return err
	}
	if opt.ThresholdOverrides == nil || opt.AlertOverrides == nil || opt.RulesOrigin == nil || opt.CustomAgents == nil || opt.AllowDiskScan == nil || opt.AllowCleanup == nil || opt.HideProcFolders == nil || opt.IgnoredProcs == nil || opt.MachineID == nil || opt.MutedSignals == nil {
		if err == nil {
			if opt.AllowDiskScan == nil {
				n.AllowDiskScan = old.AllowDiskScan
			}
			if opt.AllowCleanup == nil {
				n.AllowCleanup = old.AllowCleanup
			}
			if opt.HideProcFolders == nil {
				n.HideProcFolders = old.HideProcFolders
			}
			if opt.IgnoredProcs == nil {
				n.IgnoredProcs = old.IgnoredProcs
				n.CustomLongProc = old.CustomLongProc
			}
			if opt.MachineID == nil {
				n.MachineID = old.MachineID
			}
			if opt.MutedSignals == nil {
				n.MutedSignals = old.MutedSignals
			}
			if opt.ThresholdOverrides == nil {
				n.ThresholdOverrides = old.ThresholdOverrides
				if legacy != nil {
					m := *legacy
					if old.ThresholdOverrides != nil {
						m = old.ThresholdOverrides.Merge(*legacy)
					}
					n.ThresholdOverrides = &m
				}
			}
			if opt.AlertOverrides == nil {
				n.AlertOverrides = old.AlertOverrides
			}
			if opt.RulesOrigin == nil {
				n.RulesOrigin = old.RulesOrigin
			}
			if opt.CustomAgents == nil {
				n.CustomAgents = old.CustomAgents
			}
		}
	}
	if opt.RulesOrigin != nil && n.RulesOrigin != nil {
		o := actions.NewActor(t, n.RulesOrigin.Client, n.RulesOrigin.Device).Origin(time.Now().UTC())
		n.RulesOrigin = &o
	}
	n.SetRules(n.Rules())
	if err := n.Rules().Validate(); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}
	n.ID = id
	if err := s.checkNodeLimit(c.Request().Context(), t.OrgID, id); err != nil {
		return err
	}
	if err := s.store.PutNode(c.Request().Context(), t.OrgID, n); err != nil {
		return err
	}
	s.ranks.drop(t.OrgID)
	s.audit(c, "update", "node", n.ID, "name", n.DisplayName, "allow_cleanup", n.AllowCleanup)
	s.broadcastNode(t.OrgID, n)
	return c.JSON(http.StatusOK, s.nodeView(t.OrgID, n))
}

func (s *Server) handleDeleteNode(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	if err := s.store.DeleteNode(c.Request().Context(), t.OrgID, id); err != nil {
		return err
	}
	s.ranks.drop(t.OrgID)
	s.audit(c, "delete", "node", id)
	return c.NoContent(http.StatusNoContent)
}

func (s *Server) broadcastNode(orgID uuid.UUID, n store.Node) {
	if s.hub == nil {
		return
	}
	raw, err := json.Marshal(n)
	if err != nil {
		return
	}
	s.hub.BroadcastOrg(orgID, wire.WSMessage{Type: "node_updated", Node: raw})
}

func (s *Server) handleSnoozeNode(c echo.Context) error {
	until, err := parseFuture(c.QueryParam("until"), time.Now())
	if err != nil {
		return err
	}
	return s.snoozeNode(c, &until)
}

func (s *Server) handleUnsnoozeNode(c echo.Context) error { return s.snoozeNode(c, nil) }

// snoozeNode sets or clears the snooze of the host in the path.
func (s *Server) snoozeNode(c echo.Context, until *time.Time) error {
	t, _ := authctx.TokenFrom(c)
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	n, err := s.actions.SnoozeHost(c.Request().Context(), actions.NewActor(t, "", ""), id, until)
	if err != nil {
		return actionError(err)
	}
	s.audit(c, "snooze", "node", id, "until", until)
	return c.JSON(http.StatusOK, s.nodeView(t.OrgID, n))
}
