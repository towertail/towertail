package api

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/coder/websocket"
	"github.com/go-playground/validator/v10"
	"github.com/google/uuid"
	"github.com/labstack/echo/v4"
	"github.com/labstack/echo/v4/middleware"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"golang.org/x/time/rate"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/config"
	"github.com/towertail/towertail/server/internal/actions"
	"github.com/towertail/towertail/server/internal/agents"
	"github.com/towertail/towertail/server/internal/alerter"
	"github.com/towertail/towertail/server/internal/assistant"
	"github.com/towertail/towertail/server/internal/auth"
	"github.com/towertail/towertail/server/internal/cleanup"
	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/internal/hub"
	"github.com/towertail/towertail/server/internal/mcp"
	"github.com/towertail/towertail/server/internal/query"
	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/internal/version"
	"github.com/towertail/towertail/server/notify"
	"github.com/towertail/towertail/server/runtime"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// LeaseIndex tells if a live view lease covers a host.
type LeaseIndex interface {
	Covered(orgID, nodeID uuid.UUID) bool
}

// agentOvers gives the open session limits of a node. The alerter is the
// source. The live frames use it, so they show the limits of the sample.
type agentOvers interface {
	AgentOver(orgID, nodeID uuid.UUID) []wire.AgentOver
}

// samplePublisher sends a new sample to the live clients.
type samplePublisher interface {
	PublishSample(orgID, nodeID uuid.UUID, s wire.Sample, raw json.RawMessage)
}

// Server assembles the Echo instance and wires every dependency.
type Server struct {
	echo          *echo.Echo
	cfg           *config.Config
	log           *slog.Logger
	runtime       *runtime.Runtime
	store         store.ConfigStore
	ch            *clickhouse.Client
	alerts        actions.AlertReader
	actions       *actions.Service
	issuer        *auth.TokenIssuer
	hub           *hub.Hub
	alerter       *alerter.Engine
	overs         agentOvers
	samples       samplePublisher
	scans         *scan.Manager
	cleanup       *cleanup.Manager
	orders        *cleanup.Orders
	userEmails    UserEmails
	dailyScans    dailyScans
	agents        *agents.Registry
	details       *agents.DetailManager
	limits        Limits
	channels      Channels
	channelLimits ChannelLimits
	leases        LeaseIndex
	roles         Roles
	ranks         *rankCache
	netRates      *netRates
	query         *query.Service
	apiKeyRates   *keyLimiters
	mcp           *mcp.Server
	assistant     *assistant.Service
	// calls takes the record of each AI call. Nil records nothing.
	calls mcp.CallLog
	// aiCalls reads the AI call log. Nil gives 503 on the AI activity routes.
	aiCalls aiCallReader
	// ssePing is the keep-alive interval of a stream. Zero means 15 s.
	ssePing time.Duration
	// streamCompression is the permessage-deflate mode of /v1/stream.
	streamCompression websocket.CompressionMode
}

// Deps is the dependency bundle supplied by main.
type Deps struct {
	Config  *config.Config
	Log     *slog.Logger
	Runtime *runtime.Runtime
	Store   store.ConfigStore
	CH      *clickhouse.Client
	// Journal stores the lines of the alert log. Nil keeps no log.
	Journal notify.Journal
	Issuer  *auth.TokenIssuer
	Hub     *hub.Hub
	Alerter *alerter.Engine
	Scans   *scan.Manager
	// Cleanup keeps the disk cleanup plans. Nil turns off the cleanup
	// routes (503) and the cleanup tools.
	Cleanup *cleanup.Manager
	// CleanupOrders carries the signed cleanup orders. Nil turns off the
	// order, approver and pairing routes (503). No MCP or assistant tool
	// gets it.
	CleanupOrders *cleanup.Orders
	// UserEmails gives the email of a user for the trust prompt of a host.
	// Nil sends no email.
	UserEmails UserEmails
	// DailyScans starts the daily disk scans. Nil turns off the daily
	// scan routes (503).
	DailyScans *scan.Scheduler
	// Agents keeps the sampler version and the last agent list of each
	// node. Nil makes a registry with no storage reader.
	Agents *agents.Registry
	// Details runs the agent detail jobs. Nil makes a manager with no
	// trace writer.
	Details *agents.DetailManager
	// OrgInfo gives the org name and the plan to the MCP server. Nil gives
	// the self-hosted facts.
	OrgInfo mcp.OrgInfo
	// Limits gives the plan limits. Nil means no limits.
	Limits Limits
	// Channels checks and tests alert channels. Nil turns off the
	// channel routes.
	Channels Channels
	// ChannelLimits gives the channel kinds of the plan. Nil permits all.
	ChannelLimits ChannelLimits
	// Leases gives the live view leases. Nil turns off the lease interval.
	Leases LeaseIndex
	// Roles gives the role of a user in an org. Nil gives the owner role
	// to every user token.
	Roles Roles
	// AssistantStore keeps chats, proposals and usage. Nil turns off the assistant.
	AssistantStore assistant.Store
	// AssistantPlans gives the plan of an org. Nil uses limits.default.
	AssistantPlans AssistantPlans
	// Calls takes the record of each AI call (MCP, assistant). Nil records
	// nothing.
	Calls mcp.CallLog
	// Middleware runs after the core middleware.
	Middleware []echo.MiddlewareFunc
	// Routes add routes after the core routes.
	Routes []func(*Server)
}

// New wires the handlers and middleware onto a fresh Echo instance.
func New(d Deps) *Server {
	e := echo.New()
	e.HideBanner = true
	e.HidePort = true
	e.Validator = newValidator()
	e.HTTPErrorHandler = httpErrorHandler(d.Log)
	e.IPExtractor = ipExtractor(d.Config.HTTP.TrustedProxyHeader)

	e.Use(middleware.RequestID())
	e.Use(middleware.Recover())
	e.Use(slogMiddleware(d.Log))
	// Skip gzip on the WebSocket upgrade path: the middleware wraps the
	// ResponseWriter with a gzip.Writer which writes headers after the
	// raw-TCP hijack completes, corrupting the client's view of the
	// stream. Mac clients don't send `Accept-Encoding: gzip` on /v1/stream,
	// but echo's middleware doesn't check that before wrapping.
	// Also skip the disk scan result: it is gzip bytes already. The same holds
	// for the request body of the agent detail result (the response is empty).
	e.Use(middleware.GzipWithConfig(middleware.GzipConfig{
		Skipper: func(c echo.Context) bool {
			p := c.Request().URL.Path
			return strings.HasPrefix(p, "/v1/stream") ||
				(c.Request().Method == http.MethodPost && strings.HasPrefix(p, "/v1/assistant/chats/") && strings.HasSuffix(p, "/messages")) ||
				(strings.HasPrefix(p, "/v1/disk-scans/") && strings.HasSuffix(p, "/result")) ||
				(strings.HasPrefix(p, "/v1/agents/") && strings.HasSuffix(p, "/detail"))
		},
	}))
	origins := d.Config.HTTP.CORSAllowOrigins
	if len(origins) == 0 {
		origins = []string{"*"}
	}
	e.Use(middleware.CORSWithConfig(middleware.CORSConfig{
		// Browser clients of other sites call these paths. They use
		// publicCORS on their routes.
		Skipper: func(c echo.Context) bool {
			p := c.Request().URL.Path
			return p == "/mcp" || strings.HasPrefix(p, "/mcp/") || strings.HasPrefix(p, "/.well-known/") || strings.HasPrefix(p, "/oauth/")
		},
		AllowOrigins:     origins,
		AllowMethods:     []string{http.MethodGet, http.MethodPost, http.MethodPut, http.MethodDelete, http.MethodOptions},
		AllowHeaders:     []string{echo.HeaderAuthorization, echo.HeaderContentType, echo.HeaderContentEncoding, echo.HeaderXRequestedWith},
		AllowCredentials: d.Config.HTTP.CORSAllowCredentials,
	}))
	// Skip rate limiting on /v1/ingest here — samplers pushing metrics
	// need a much higher budget, so the ingest route applies its own
	// limiter inside registerRoutes.
	rps := d.Config.HTTP.RateLimitRPS
	if rps <= 0 {
		rps = 100
	}
	e.Use(middleware.RateLimiterWithConfig(middleware.RateLimiterConfig{
		Store: middleware.NewRateLimiterMemoryStore(rate.Limit(rps)),
		Skipper: func(c echo.Context) bool {
			return strings.HasPrefix(c.Request().URL.Path, "/v1/ingest")
		},
	}))

	e.Use(d.Middleware...)

	var reader query.Reader
	if d.CH != nil {
		reader = d.CH
	}
	var peaks query.Peaks
	if d.Alerter != nil {
		peaks = d.Alerter
	}
	details := d.Details
	if details == nil {
		// A nil *hub.Hub in the interface would not be nil.
		var notify agents.Notifier
		if d.Hub != nil {
			notify = d.Hub
		}
		details = agents.NewDetailManager(d.Store, notify, nil, d.Log, nil)
	}
	var alerts actions.AlertReader
	if d.CH != nil {
		alerts = d.CH
	}
	s := &Server{
		alerts:        alerts,
		echo:          e,
		cfg:           d.Config,
		log:           d.Log,
		runtime:       d.Runtime,
		store:         d.Store,
		ch:            d.CH,
		issuer:        d.Issuer,
		hub:           d.Hub,
		alerter:       d.Alerter,
		scans:         d.Scans,
		cleanup:       d.Cleanup,
		orders:        d.CleanupOrders,
		userEmails:    d.UserEmails,
		agents:        d.Agents,
		details:       details,
		limits:        d.Limits,
		channels:      d.Channels,
		channelLimits: d.ChannelLimits,
		leases:        d.Leases,
		roles:         d.Roles,
		ranks:         newRankCache(),
		netRates:      newNetRates(),
		query:         query.NewService(reader, d.Store, d.Limits, peaks, query.WithConfig(d.Store), query.WithChannels(d.Store), query.WithTraces(details)),
		apiKeyRates:   newKeyLimiters(d.Config.HTTP.APIKeyRateLimitRPS, d.Config.HTTP.APIKeyRateLimitBurst),
	}
	if s.agents == nil {
		s.agents = agents.NewRegistry(nil, time.Now)
	}
	// A nil *scan.Scheduler in the interface would not be nil.
	if d.DailyScans != nil {
		s.dailyScans = d.DailyScans
	}
	// A nil pointer in an interface would not be nil.
	if d.Alerter != nil {
		s.overs = d.Alerter
	}
	if d.Hub != nil {
		s.samples = d.Hub
	}
	var engine actions.Engine
	if d.Alerter != nil {
		engine = d.Alerter
	}
	var events actions.Broadcaster
	if d.Hub != nil {
		events = d.Hub
	}
	s.calls = d.Calls
	if d.CH != nil {
		s.aiCalls = d.CH
	}
	s.actions = actions.NewService(d.Store, alerts, d.Journal, engine, events, d.Log)
	assistantOn := d.Config.Assistant.Enabled() && d.AssistantStore != nil
	if d.Config.MCP.Enabled || assistantOn {
		o := mcp.Options{Version: version.Version, Log: d.Log, Settings: d.Store, OrgInfo: d.OrgInfo, AppURL: d.Config.MCP.AppURL, Actions: s.actions, Calls: d.Calls, Agents: s.agents, SamplerAllows: s.samplerAllows}
		// A nil *scan.Manager in the interface would not be nil.
		if d.Scans != nil {
			o.Scans = d.Scans
		}
		if d.Cleanup != nil {
			o.Cleanup = d.Cleanup
		}
		m := mcp.New(s.query, o)
		if d.Config.MCP.Enabled {
			s.mcp = m
		}
		if assistantOn {
			s.assistant = newAssistantService(d, s, m)
		}
	}
	if d.Config.Stream.Compression == "no_context_takeover" {
		s.streamCompression = websocket.CompressionNoContextTakeover
	}
	s.registerRoutes()
	for _, f := range d.Routes {
		f(s)
	}
	return s
}

// Group gives a route group that requires a bearer token of one of the
// kinds.
func (s *Server) Group(prefix string, kinds ...store.TokenKind) *echo.Group {
	return s.echo.Group(prefix, s.bearer(kinds...))
}

// Public gives a route group with no bearer middleware.
func (s *Server) Public(prefix string) *echo.Group { return s.echo.Group(prefix) }

func (s *Server) Handler() http.Handler { return s.echo }

// Start runs the HTTP server until ctx is cancelled or ListenAndServe
// errors out.
func (s *Server) Start(ctx context.Context) error {
	srv := &http.Server{
		Addr:         s.cfg.HTTP.Addr,
		Handler:      s.echo,
		ReadTimeout:  s.cfg.HTTP.ReadTimeout,
		WriteTimeout: s.cfg.HTTP.WriteTimeout,
	}
	errCh := make(chan error, 1)
	go func() {
		s.log.Info("api: listening", "addr", s.cfg.HTTP.Addr)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
		close(errCh)
	}()
	select {
	case <-ctx.Done():
		shutdown, cancel := context.WithTimeout(context.Background(), s.cfg.HTTP.ShutdownTimeout)
		defer cancel()
		return srv.Shutdown(shutdown)
	case err := <-errCh:
		return err
	}
}

func (s *Server) registerRoutes() {
	e := s.echo
	e.GET("/healthz", s.handleHealthz)
	e.GET("/readyz", s.handleReadyz)
	e.GET("/metrics", echo.WrapHandler(promhttp.Handler()))

	v1 := e.Group("/v1")

	// Auth (public login).
	v1.POST("/auth/login", s.handleLogin)

	// The join route has no bearer token. The join token is in the body.
	v1.POST("/sampler/join", s.handleJoin, middleware.RateLimiterWithConfig(middleware.RateLimiterConfig{
		Store: middleware.NewRateLimiterMemoryStoreWithConfig(middleware.RateLimiterMemoryStoreConfig{
			Rate: rate.Every(6 * time.Second), Burst: 10, ExpiresIn: 3 * time.Minute,
		}),
		IdentifierExtractor: func(c echo.Context) (string, error) { return c.RealIP(), nil },
	}))

	// User/admin-authenticated groups. The read group needs the viewer
	// role. Each route of the write group names its own role.
	userKinds := []store.TokenKind{store.TokenKindUser, store.TokenKindAdmin}
	// API keys read the read group and nothing else. They have the viewer
	// role and a budget of requests for each key.
	readKinds := append([]store.TokenKind{store.TokenKindAPI}, userKinds...)
	read := v1.Group("", s.bearer(readKinds...), s.apiKeyLimiter(), requireRole(store.RoleViewer))
	write := v1.Group("", s.bearer(userKinds...))
	member := requireRole(store.RoleMember)
	admin := requireRole(store.RoleAdmin)

	read.GET("/nodes", s.handleListNodes)
	read.GET("/nodes/:id", s.handleGetNode)
	read.GET("/nodes/:id/history", s.handleHistory)
	read.GET("/nodes/:id/processes", s.handleProcesses)
	read.GET("/nodes/:id/processes/at", s.handleProcessesAt)
	read.GET("/nodes/:id/processes/:key", s.handleProcess)
	read.GET("/nodes/:id/disks", s.handleDisks)
	read.GET("/nodes/:id/agents", s.handleNodeAgents)
	read.GET("/history", s.handleFleetHistory)
	read.GET("/fleet/hosts", s.handleFleetHosts)
	read.GET("/fleet/processes", s.handleFleetProcesses)
	read.GET("/fleet/compare", s.handleFleetCompare)
	read.GET("/settings", s.handleGetSettings)
	read.GET("/rules", s.handleGetRules)
	read.GET("/nodes/:id/rules", s.handleGetNodeRules)
	read.GET("/alerts", s.handleListAlerts)
	read.GET("/alerts/recent", s.handleRecentAlerts)
	read.GET("/alerts/:id", s.handleGetAlert)
	read.GET("/sampler/versions", s.handleSamplerVersions)
	read.GET("/nodes/:id/disk-scans", s.handleListDiskScans)
	read.GET("/nodes/:id/disk-scans/diff", s.handleDiskScanDiff)
	read.GET("/nodes/:id/daily-scan", s.handleGetDailyScan)
	read.GET("/disk-scans/:job", s.handleGetDiskScan)
	read.GET("/disk-scans/:job/result", s.handleGetDiskScanResult)
	read.GET("/agents/details/:job", s.handleGetAgentDetail)
	// Cleanup plans delete nothing. Only a signed order deletes (below).
	read.GET("/nodes/:id/cleanup-plans", s.handleListCleanupPlans, s.needCleanup)
	read.POST("/nodes/:id/cleanup-plans/draft", s.handleCleanupDraft, s.needCleanup)
	read.GET("/cleanup-plans/:plan", s.handleGetCleanupPlan, s.needCleanup)
	read.GET("/cleanup-orders/:order", s.handleGetCleanupOrder, s.needOrders)
	read.GET("/stop-orders/:order", s.handleGetStopOrder, s.needOrders)
	read.GET("/nodes/:id/cleanup-policy", s.handleCleanupPolicy, s.needOrders)

	viewer := requireRole(store.RoleViewer)
	write.POST("/auth/logout", s.handleLogout, viewer)
	write.GET("/api-keys", s.handleListAPIKeys, viewer)
	write.POST("/api-keys", s.handleCreateAPIKey, viewer)
	write.DELETE("/api-keys/:id", s.handleRevokeAPIKey, viewer)
	// AI activity. API keys get 403, as on the key routes.
	write.GET("/ai/calls", s.handleListAICalls, viewer, s.needAICalls)
	write.GET("/ai/calls/stats", s.handleAICallStats, viewer, s.needAICalls)
	write.GET("/ai/calls/:id", s.handleGetAICall, viewer, s.needAICalls)
	write.GET("/ai/usage", s.handleAIUsage, viewer, s.needAICalls)
	write.GET("/ai/tools", s.handleAITools, viewer)

	write.POST("/alerts/bulk", s.handleBulkAlerts, member)
	write.POST("/alerts/:id/ack", s.handleAckAlert, member)
	write.POST("/alerts/:id/snooze", s.handleSnoozeAlert, member)
	write.DELETE("/alerts/:id/ack", s.handleUnackAlert, member)
	write.DELETE("/alerts/:id/snooze", s.handleUnsnoozeAlert, member)
	write.POST("/nodes/:id/snooze", s.handleSnoozeNode, member)
	write.DELETE("/nodes/:id/snooze", s.handleUnsnoozeNode, member)
	write.PUT("/mutes", s.handlePutMute, member)
	write.POST("/nodes/:id/disk-scans", s.handleRequestDiskScan, member)
	write.POST("/disk-scans/:job/cancel", s.handleCancelDiskScan, member)
	write.POST("/nodes/:id/daily-scan/hint", s.handleDailyScanHint, member)
	write.POST("/nodes/:id/agents/detail", s.handleRequestAgentDetail, member)
	write.POST("/nodes/:id/cleanup-plans", s.handleRequestCleanupPlan, member, s.needCleanup)
	write.POST("/cleanup-plans/:plan/dismiss", s.handleDismissCleanupPlan, member, s.needCleanup)

	write.POST("/nodes", s.handleCreateNode, admin)
	write.PUT("/nodes/:id", s.handleUpdateNode, admin)
	write.PUT("/nodes/:id/daily-scan", s.handlePutDailyScan, admin)
	write.DELETE("/nodes/:id", s.handleDeleteNode, admin)
	write.POST("/alerts/:id/ignore", s.handleIgnoreAlert, admin)
	write.DELETE("/alerts/:id/ignore", s.handleUnignoreAlert, admin)
	write.POST("/nodes/:id/kill-process", s.handleKillProcess, admin)
	write.PUT("/settings", s.handlePutSettings, admin)
	write.PUT("/nodes/:id/rules", s.handlePutNodeRules, admin)
	write.POST("/rules/import", s.handleImportRules, admin)
	// Signed cleanup orders: user sessions only, never an API key or an
	// OAuth (MCP) token. Each approve needs a passkey assertion.
	write.GET("/cleanup/approvers", s.handleListApprovers, viewer, s.needOrders)
	write.POST("/cleanup/approvers/options", s.handleApproverOptions, admin, s.needOrders)
	write.POST("/cleanup/approvers", s.handleRegisterApprover, admin, s.needOrders)
	write.DELETE("/cleanup/approvers/:id", s.handleDeleteApprover, admin, s.needOrders)
	write.GET("/cleanup/pairings/:code", s.handleGetPairing, admin, s.needOrders)
	write.POST("/cleanup/pairings/:code/options", s.handlePairingOptions, admin, s.needOrders)
	write.POST("/cleanup/pairings/:code", s.handleCompletePairing, admin, s.needOrders)
	write.POST("/cleanup-plans/:plan/orders", s.handleCreateCleanupOrder, admin, s.needOrders)
	write.POST("/cleanup-orders/:order/approve", s.handleApproveCleanupOrder, admin, s.needOrders)
	write.POST("/nodes/:id/stop-orders", s.handleCreateStopOrder, admin, s.needOrders)
	write.POST("/stop-orders/:order/approve", s.handleApproveStopOrder, admin, s.needOrders)
	write.GET("/rules/backups", s.handleListRulesBackups, admin)
	write.POST("/rules/backups/:id/restore", s.handleRestoreRulesBackup, admin)
	if s.channels != nil {
		write.GET("/channels", s.handleListChannels, admin)
		write.POST("/channels", s.handleCreateChannel, admin)
		write.GET("/channels/:id", s.handleGetChannel, admin)
		write.PUT("/channels/:id", s.handleUpdateChannel, admin)
		write.DELETE("/channels/:id", s.handleDeleteChannel, admin)
		write.POST("/channels/:id/test", s.handleTestChannel, admin)
	}
	write.POST("/sampler/enroll", s.handleSamplerEnroll, admin)
	write.POST("/sampler/join-tokens", s.handleCreateJoinToken, admin)
	write.GET("/sampler/tokens", s.handleListSamplerTokens, admin)
	write.DELETE("/sampler/tokens/:id", s.handleRevokeSamplerToken, admin)

	// The assistant routes take user tokens only. Without an assistant they
	// give 503, and usage tells that the assistant is off.
	needAI := s.needAssistant
	write.POST("/assistant/chats", s.handleCreateChat, viewer, needAI)
	write.GET("/assistant/chats", s.handleListChats, viewer, needAI)
	write.GET("/assistant/chats/:id", s.handleGetChat, viewer, needAI)
	write.DELETE("/assistant/chats/:id", s.handleDeleteChat, viewer, needAI)
	write.POST("/assistant/chats/:id/messages", s.handleAsk, viewer, needAI)
	write.POST("/assistant/proposals/:id/apply", s.handleApplyProposal, viewer, needAI)
	write.POST("/assistant/proposals/:id/undo", s.handleUndoProposal, viewer, needAI)
	write.GET("/assistant/usage", s.handleAssistantUsage, viewer)

	// Sampler-authenticated group. Ingest gets its own (higher) budget
	// since a fleet of samplers pushing 1/s can easily exceed the
	// generic per-IP limit.
	ingestRPS := s.cfg.HTTP.IngestRateLimitRPS
	if ingestRPS <= 0 {
		ingestRPS = 1000
	}
	samplerGroup := v1.Group("",
		s.bearer(store.TokenKindSampler),
		middleware.RateLimiterWithConfig(middleware.RateLimiterConfig{
			Store: middleware.NewRateLimiterMemoryStore(rate.Limit(ingestRPS)),
		}),
	)
	samplerGroup.POST("/ingest/samples", s.handleIngest)
	samplerGroup.GET("/control/next", s.handleControlNext)
	samplerGroup.POST("/disk-scans/:job/progress", s.handleDiskScanProgress)
	samplerGroup.PUT("/disk-scans/:job/result", s.handlePutDiskScanResult)
	samplerGroup.PUT("/agents/:job/detail", s.handleAgentDetailResult)
	samplerGroup.POST("/sampler/cleanup-trust", s.handleSamplerTrustStart, s.needOrders)
	samplerGroup.GET("/sampler/cleanup-trust/:pairing", s.handleSamplerTrustPoll, s.needOrders)
	samplerGroup.PUT("/sampler/cleanup-policy", s.handlePutCleanupPolicy, s.needOrders)
	samplerGroup.PUT("/cleanup-orders/:order/report", s.handleCleanupReport, s.needOrders)
	samplerGroup.PUT("/stop-orders/:order/report", s.handleStopReport, s.needOrders)

	// MCP: the stateless handler gives 405 for GET and DELETE, so only
	// POST is routed. /mcp/v1 serves the frozen tool set. The OPTIONS
	// routes answer the CORS preflight.
	if s.mcp != nil {
		kinds := append([]store.TokenKind{store.TokenKindAPI, store.TokenKindOAuth}, userKinds...)
		preflight := func(c echo.Context) error { return c.NoContent(http.StatusNoContent) }
		for _, r := range []struct {
			path string
			set  mcp.ToolSet
		}{{"/mcp", mcp.ToolSetLatest}, {"/mcp/v1", mcp.ToolSetV1}} {
			e.POST(r.path, echo.WrapHandler(s.mcp.Handler(r.set)),
				publicCORS(), s.mcpChallenge(), s.bearer(kinds...), requireRole(store.RoleViewer),
				s.mcpAudience(), s.mcpAPIKeyGate(), s.apiKeyLimiter(), tokenToRequest)
			e.OPTIONS(r.path, preflight, publicCORS())
		}
		if s.cfg.MCP.OAuth() {
			for _, p := range []string{"", "/mcp", "/mcp/v1"} {
				e.GET(protectedResourcePath+p, s.handleProtectedResource, publicCORS())
				e.OPTIONS(protectedResourcePath+p, preflight, publicCORS())
			}
		}
	}

	// Stream group: user tokens only, attached directly (no nested group
	// so the WS upgrade can use the original ResponseWriter cleanly).
	v1.GET("/stream", s.handleStream, s.bearer(userKinds...), requireRole(store.RoleViewer))
}

// tokenToRequest puts the verified token and its role on the request
// context, where the plain http handler of the MCP server reads them.
func tokenToRequest(next echo.HandlerFunc) echo.HandlerFunc {
	return func(c echo.Context) error {
		req := c.Request()
		ctx := req.Context()
		if t, ok := authctx.TokenFrom(c); ok {
			ctx = authctx.WithToken(ctx, t)
		}
		if r, ok := authctx.RoleFrom(c); ok {
			ctx = authctx.WithRole(ctx, r)
		}
		c.SetRequest(req.WithContext(ctx))
		return next(c)
	}
}

type echoValidator struct{ v *validator.Validate }

func newValidator() *echoValidator {
	return &echoValidator{v: validator.New()}
}

func (ev *echoValidator) Validate(i any) error { return ev.v.Struct(i) }

func slogMiddleware(log *slog.Logger) echo.MiddlewareFunc {
	return func(next echo.HandlerFunc) echo.HandlerFunc {
		return func(c echo.Context) error {
			start := time.Now()
			err := next(c)
			dur := time.Since(start)
			req := c.Request()
			status := c.Response().Status
			if err != nil {
				var herr *echo.HTTPError
				if errors.As(err, &herr) {
					status = herr.Code
				} else {
					status = http.StatusInternalServerError
				}
			}
			level := slog.LevelInfo
			switch {
			case status >= 500:
				level = slog.LevelWarn
			case strings.HasPrefix(req.URL.Path, "/v1/ingest/"):
				// Samplers send each few seconds. Keep them out of the info log.
				level = slog.LevelDebug
			}
			log.Log(req.Context(), level, "api: request",
				"method", req.Method,
				"path", req.URL.Path,
				"status", status,
				"ip", c.RealIP(),
				"dur_ms", dur.Milliseconds(),
				"request_id", c.Response().Header().Get(echo.HeaderXRequestID),
			)
			return err
		}
	}
}

// ipExtractor gives the client IP. Without a trusted header it uses the
// socket address, so a client cannot set its own IP.
func ipExtractor(header string) echo.IPExtractor {
	direct := echo.ExtractIPDirect()
	switch {
	case header == "":
		return direct
	case strings.EqualFold(header, echo.HeaderXForwardedFor):
		return echo.ExtractIPFromXFFHeader()
	default:
		return func(r *http.Request) string {
			if ip := strings.TrimSpace(r.Header.Get(header)); net.ParseIP(ip) != nil {
				return ip
			}
			return direct(r)
		}
	}
}

// newAssistantService builds the assistant. A bad provider config leaves
// the assistant off.
func newAssistantService(d Deps, s *Server, m *mcp.Server) *assistant.Service {
	model, err := assistant.NewModel(d.Config.Assistant, os.Getenv, nil)
	if err != nil {
		d.Log.Error("assistant: model", "err", err)
		return nil
	}
	model = assistant.WithDSML(model, d.Log)
	var scans writerScans // stays nil, not a nil *scan.Manager
	if s.scans != nil {
		scans = s.scans
	}
	var plans writerCleanup // stays nil, not a nil *cleanup.Manager
	if s.cleanup != nil {
		plans = s.cleanup
	}
	w := newAssistantWriter(s.actions, m, s.query, s.query, scans, plans)
	w.allows = s.samplerAllows
	return assistant.NewService(d.Config.Assistant, model, m, w, d.AssistantStore, d.AssistantPlans, settingsSource{d.Store}, d.Log)
}
