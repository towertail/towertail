package api

import (
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"
	"github.com/towertail/sampler/pkg/schema"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/cleanup"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// maxCleanupBody is the limit of a body of the cleanup order routes,
// after gunzip.
const maxCleanupBody = 1 << 20

// UserEmails gives the email of a user. The trust prompt of the host
// shows it next to the key name.
type UserEmails interface {
	UserEmail(ctx context.Context, orgID, userID uuid.UUID) (string, error)
}

// needOrders gives 503 when the server has no cleanup orders.
func (s *Server) needOrders(next echo.HandlerFunc) echo.HandlerFunc {
	return func(c echo.Context) error {
		if s.orders == nil {
			return &codedError{Status: http.StatusServiceUnavailable, Code: "unavailable", Message: "Cleanup orders are not available on this server."}
		}
		return next(c)
	}
}

// humanUser gives the token and the user of a session token. Only a
// session of a user can hold approver passkeys; a token with no user
// (the bootstrap admin token) gets 403.
func humanUser(c echo.Context) (store.Token, uuid.UUID, error) {
	t, _ := authctx.TokenFrom(c)
	if t.UserID == nil || (t.Kind != store.TokenKindUser && t.Kind != store.TokenKindAdmin) {
		return t, uuid.Nil, &codedError{Status: http.StatusForbidden, Code: "forbidden", Message: "A user session is needed for passkeys."}
	}
	return t, *t.UserID, nil
}

func (s *Server) userEmail(ctx context.Context, orgID, userID uuid.UUID) string {
	if s.userEmails == nil {
		return ""
	}
	email, err := s.userEmails.UserEmail(ctx, orgID, userID)
	if err != nil {
		return ""
	}
	return email
}

func (s *Server) handleListApprovers(c echo.Context) error {
	t, user, err := humanUser(c)
	if err != nil {
		return err
	}
	list, err := s.orders.Approvers(c.Request().Context(), t.OrgID, user)
	if err != nil {
		return orderError(err)
	}
	out := wire.ApproverList{Approvers: make([]wire.ApproverOut, 0, len(list))}
	for _, a := range list {
		out.Approvers = append(out.Approvers, a.Wire())
	}
	return c.JSON(http.StatusOK, out)
}

func (s *Server) handleApproverOptions(c echo.Context) error {
	t, user, err := humanUser(c)
	if err != nil {
		return err
	}
	ctx := c.Request().Context()
	opts, err := s.orders.RegistrationOptions(ctx, t.OrgID, user, s.userEmail(ctx, t.OrgID, user))
	if err != nil {
		return orderError(err)
	}
	return c.JSON(http.StatusOK, opts)
}

func (s *Server) handleRegisterApprover(c echo.Context) error {
	t, user, err := humanUser(c)
	if err != nil {
		return err
	}
	var req wire.ApproverRegistration
	if err := s.cleanupBody(c, &req); err != nil {
		return err
	}
	ctx := c.Request().Context()
	a, err := s.orders.Register(ctx, t.OrgID, user, s.userEmail(ctx, t.OrgID, user), req)
	if err != nil {
		return orderError(err)
	}
	s.audit(c, "cleanup_approver_register", "cleanup_approver", a.ID, "user_id", user, "fingerprint", a.Fingerprint)
	return c.JSON(http.StatusCreated, a.Wire())
}

func (s *Server) handleDeleteApprover(c echo.Context) error {
	t, user, err := humanUser(c)
	if err != nil {
		return err
	}
	id, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	if err := s.orders.DeleteApprover(c.Request().Context(), t.OrgID, user, id); err != nil {
		return orderError(err)
	}
	s.audit(c, "cleanup_approver_delete", "cleanup_approver", id, "user_id", user)
	return c.NoContent(http.StatusNoContent)
}

func (s *Server) pairingOut(ctx context.Context, p cleanup.Pairing) wire.CleanupPairing {
	host := ""
	if n, err := s.store.GetNode(ctx, p.OrgID, p.NodeID); err == nil {
		host = n.DisplayName
	}
	return p.Wire(host, s.orders.Now())
}

func (s *Server) handleGetPairing(c echo.Context) error {
	t, _, err := humanUser(c)
	if err != nil {
		return err
	}
	ctx := c.Request().Context()
	p, err := s.orders.PairingByCode(ctx, t.OrgID, c.Param("code"))
	if err != nil {
		return orderError(err)
	}
	return c.JSON(http.StatusOK, s.pairingOut(ctx, p))
}

func (s *Server) handlePairingOptions(c echo.Context) error {
	t, user, err := humanUser(c)
	if err != nil {
		return err
	}
	opts, err := s.orders.PairingOptions(c.Request().Context(), t.OrgID, user, c.Param("code"))
	if err != nil {
		return orderError(err)
	}
	return c.JSON(http.StatusOK, opts)
}

func (s *Server) handleCompletePairing(c echo.Context) error {
	t, user, err := humanUser(c)
	if err != nil {
		return err
	}
	var a schema.CleanupApproval
	if err := s.cleanupBody(c, &a); err != nil {
		return err
	}
	ctx := c.Request().Context()
	p, ap, err := s.orders.CompletePairing(ctx, t.OrgID, user, c.Param("code"), a)
	if err != nil {
		return orderError(err)
	}
	s.audit(c, "cleanup_pairing_complete", "cleanup_pairing", p.ID, "node_id", p.NodeID, "fingerprint", ap.Fingerprint)
	return c.JSON(http.StatusOK, wire.CleanupPairingReply{Pairing: s.pairingOut(ctx, p), Approver: ap.Wire()})
}

func (s *Server) handleCreateCleanupOrder(c echo.Context) error {
	t, user, err := humanUser(c)
	if err != nil {
		return err
	}
	planID, err := uuid.Parse(c.Param("plan"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad plan id")
	}
	var req wire.CleanupOrderRequest
	if err := s.cleanupBody(c, &req); err != nil {
		return err
	}
	ord, opts, err := s.orders.Create(c.Request().Context(), t.OrgID, user, planID, req.ItemIDs)
	if err != nil {
		return orderError(err)
	}
	s.audit(c, "cleanup_order_create", "cleanup_order", ord.ID, "plan_id", planID, "node_id", ord.NodeID, "items", len(ord.Items), "bytes", ord.TotalBytes)
	return c.JSON(http.StatusCreated, wire.CleanupOrderReply{Order: ord.Out(), Options: opts})
}

func (s *Server) handleApproveCleanupOrder(c echo.Context) error {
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
	ord, err := s.orders.Approve(c.Request().Context(), t.OrgID, user, id, a)
	if err != nil {
		s.audit(c, "cleanup_order_approve_failed", "cleanup_order", id, "user_id", user, "err", err.Error())
		return orderError(err)
	}
	s.audit(c, "cleanup_order_approve", "cleanup_order", ord.ID, "node_id", ord.NodeID, "user_id", user, "state", ord.State)
	return c.JSON(http.StatusOK, ord.Out())
}

func (s *Server) handleGetCleanupOrder(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	id, err := uuid.Parse(c.Param("order"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad order id")
	}
	ord, err := s.orders.Get(c.Request().Context(), t.OrgID, id)
	if err != nil {
		return orderError(err)
	}
	return c.JSON(http.StatusOK, ord.Out())
}

func (s *Server) handleCleanupPolicy(c echo.Context) error {
	t, _ := authctx.TokenFrom(c)
	nodeID, err := uuid.Parse(c.Param("id"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad id")
	}
	ctx := c.Request().Context()
	node, err := s.store.GetNode(ctx, t.OrgID, nodeID)
	if err != nil {
		return err
	}
	p, ok, err := s.orders.Policy(ctx, t.OrgID, nodeID)
	if err != nil {
		return err
	}
	out := wire.CleanupPolicy{Reported: ok, AllowCleanup: node.AllowCleanup}
	if ok {
		out.Policy, out.UpdatedTS = &p.Report, &p.UpdatedTS
	}
	return c.JSON(http.StatusOK, out)
}

// samplerNode gives the org and the node of a sampler token.
func samplerNode(c echo.Context) (uuid.UUID, uuid.UUID, error) {
	t, _ := authctx.TokenFrom(c)
	if t.Kind != store.TokenKindSampler || t.NodeID == nil {
		return uuid.Nil, uuid.Nil, echo.NewHTTPError(http.StatusForbidden, "sampler token required")
	}
	return t.OrgID, *t.NodeID, nil
}

func (s *Server) handleSamplerTrustStart(c echo.Context) error {
	org, node, err := samplerNode(c)
	if err != nil {
		return err
	}
	var req schema.CleanupTrustStart
	if err := s.cleanupBody(c, &req); err != nil {
		return err
	}
	p, err := s.orders.StartPairing(c.Request().Context(), org, node, req)
	if err != nil {
		return orderError(err)
	}
	s.audit(c, "cleanup_pairing_start", "cleanup_pairing", p.ID, "node_id", node)
	return c.JSON(http.StatusCreated, schema.CleanupTrustStartResponse{
		PairingID: p.ID.String(), Code: p.Code, ExpiresTS: p.ExpiresTS.UTC().Format(time.RFC3339),
	})
}

func (s *Server) handleSamplerTrustPoll(c echo.Context) error {
	org, node, err := samplerNode(c)
	if err != nil {
		return err
	}
	id, err := uuid.Parse(c.Param("pairing"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad pairing id")
	}
	poll, err := s.orders.PollPairing(c.Request().Context(), org, node, id)
	if err != nil {
		return orderError(err)
	}
	if poll.State == schema.TrustReady {
		s.audit(c, "cleanup_pairing_key_sent", "cleanup_pairing", id, "node_id", node)
	}
	return c.JSON(http.StatusOK, poll)
}

func (s *Server) handlePutCleanupPolicy(c echo.Context) error {
	org, node, err := samplerNode(c)
	if err != nil {
		return err
	}
	var r schema.CleanupPolicyReport
	if err := s.cleanupBody(c, &r); err != nil {
		return err
	}
	if err := s.orders.PutPolicy(c.Request().Context(), org, node, r); err != nil {
		return orderError(err)
	}
	return c.NoContent(http.StatusNoContent)
}

func (s *Server) handleCleanupReport(c echo.Context) error {
	org, node, err := samplerNode(c)
	if err != nil {
		return err
	}
	id, err := uuid.Parse(c.Param("order"))
	if err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad order id")
	}
	var r schema.CleanupReport
	if err := s.cleanupBody(c, &r); err != nil {
		return err
	}
	ord, err := s.orders.Report(c.Request().Context(), org, node, id, r)
	if err != nil {
		return orderError(err)
	}
	switch r.Code {
	case schema.BadSignature, schema.UnknownKey, schema.WrongHost:
		s.log.Warn("audit", "action", "cleanup_order_refused", "resource", "cleanup_order", "id", ord.ID,
			"org_id", org, "node_id", node, "code", r.Code, "reason", r.Reason)
	default:
		s.audit(c, "cleanup_order_report", "cleanup_order", ord.ID, "node_id", node, "state", r.State, "code", r.Code, "freed_bytes", r.FreedBytes)
	}
	return c.NoContent(http.StatusNoContent)
}

// cleanupBody reads a JSON body of at most maxCleanupBody bytes, also
// with gzip (the sampler sends its reports with gzip).
func (s *Server) cleanupBody(c echo.Context, v any) error {
	var r io.Reader = http.MaxBytesReader(c.Response().Writer, c.Request().Body, maxCleanupBody)
	if strings.EqualFold(c.Request().Header.Get(echo.HeaderContentEncoding), "gzip") {
		zr, err := gzip.NewReader(r)
		if err != nil {
			return echo.NewHTTPError(http.StatusBadRequest, "bad gzip")
		}
		defer zr.Close()
		r = io.LimitReader(zr, maxCleanupBody+1)
	}
	body, err := io.ReadAll(r)
	if err != nil {
		return bodyError(err)
	}
	if len(body) > maxCleanupBody {
		return echo.NewHTTPError(http.StatusRequestEntityTooLarge, "body too large")
	}
	if len(body) == 0 {
		body = []byte("{}")
	}
	if err := json.Unmarshal(body, v); err != nil {
		return echo.NewHTTPError(http.StatusBadRequest, "bad JSON body")
	}
	return nil
}

// orderError maps the errors of the cleanup orders to HTTP errors.
func orderError(err error) error {
	msg := strings.TrimPrefix(err.Error(), "cleanup: ")
	switch {
	case errors.Is(err, cleanup.ErrNoRP):
		return &codedError{Status: http.StatusServiceUnavailable, Code: "unavailable", Message: "Passkeys are not set up on this server (cleanup.rp_id)."}
	case errors.Is(err, digest.ErrUnknownKey):
		return &codedError{Status: http.StatusBadRequest, Code: "unknown_key", Message: "This passkey is not yours, or the host does not trust it."}
	case errors.Is(err, digest.ErrKeyType):
		return &codedError{Status: http.StatusBadRequest, Code: "bad_request", Message: "The passkey must be an ES256 (P-256) key."}
	case errors.Is(err, cleanup.ErrChallenge), errors.Is(err, cleanup.ErrOrigin), errors.Is(err, digest.ErrClientData),
		errors.Is(err, digest.ErrChallenge), errors.Is(err, digest.ErrOrigin), errors.Is(err, digest.ErrRPID),
		errors.Is(err, digest.ErrNoUserVerify), errors.Is(err, digest.ErrBadSignature):
		return &codedError{Status: http.StatusBadRequest, Code: "bad_request", Message: "The passkey check failed."}
	case errors.Is(err, cleanup.ErrExpired):
		return &codedError{Status: http.StatusConflict, Code: "expired", Message: msg}
	case errors.Is(err, cleanup.ErrOrderFinal), errors.Is(err, cleanup.ErrSameApprover):
		return &codedError{Status: http.StatusConflict, Code: "conflict", Message: msg}
	case errors.Is(err, cleanup.ErrStopOff):
		return &codedError{Status: http.StatusConflict, Code: "stop_off", Message: msg}
	case errors.Is(err, cleanup.ErrCleanupOff):
		return &codedError{Status: http.StatusConflict, Code: "cleanup_off", Message: msg}
	case errors.Is(err, cleanup.ErrTooLarge):
		return &codedError{Status: http.StatusConflict, Code: "too_large", Message: msg}
	case errors.Is(err, cleanup.ErrNoKeys):
		return &codedError{Status: http.StatusConflict, Code: "no_keys", Message: msg}
	case errors.Is(err, cleanup.ErrMachine):
		return &codedError{Status: http.StatusConflict, Code: "wrong_host", Message: msg}
	case errors.Is(err, cleanup.ErrTries):
		return &codedError{Status: http.StatusTooManyRequests, Code: "too_many_tries", Message: msg}
	case errors.Is(err, cleanup.ErrPlan):
		return &codedError{Status: http.StatusPaymentRequired, Code: "plan_limit", Message: "cleanup orders and web stops need a paid plan"}
	}
	return cleanupError(err)
}
