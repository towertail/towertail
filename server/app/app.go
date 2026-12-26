// Package app builds and runs the Towertail server. Other modules (the
// managed cloud) use it to add their own store, routes, notifiers and
// components.
package app

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
	bolt "go.etcd.io/bbolt"

	"github.com/towertail/towertail/server/config"
	"github.com/towertail/towertail/server/internal/agents"
	"github.com/towertail/towertail/server/internal/aicalls"
	"github.com/towertail/towertail/server/internal/alerter"
	"github.com/towertail/towertail/server/internal/api"
	"github.com/towertail/towertail/server/internal/assistant"
	"github.com/towertail/towertail/server/internal/auth"
	"github.com/towertail/towertail/server/internal/channels"
	"github.com/towertail/towertail/server/internal/cleanup"
	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/internal/hub"
	"github.com/towertail/towertail/server/internal/mcp"
	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/notify"
	"github.com/towertail/towertail/server/runtime"
	"github.com/towertail/towertail/server/store"
)

// scanSweepInterval is the time between two checks for disk scans that
// expired or have no progress.
const scanSweepInterval = 30 * time.Second

// reachabilitySweepInterval is the time between two checks for nodes
// with no recent sample.
const reachabilitySweepInterval = 10 * time.Second

// detailSweepInterval is the time between two checks for agent detail jobs
// with no result.
const detailSweepInterval = 5 * time.Second

// cleanupSweepInterval is the time between two sweeps of the cleanup plans.
const cleanupSweepInterval = 10 * time.Minute

// orderSweepInterval is the time between two sweeps of the cleanup orders.
const orderSweepInterval = time.Minute

// agentSweepInterval is the time between two sweeps of the agent registry.
const agentSweepInterval = 10 * time.Minute

// agentMaxAge is how long the registry keeps a node with no sample.
const agentMaxAge = time.Hour

// App is one server: config, runtime, store, ClickHouse, hub, alerter
// and API.
type App struct {
	cfg     *config.Config
	log     *slog.Logger
	rt      *runtime.Runtime
	store   store.ConfigStore
	ch      *clickhouse.Client
	hub     *hub.Hub
	alerter *alerter.Engine
	calls   *aicalls.Log // nil when ClickHouse is off
	scans   *scan.Manager
	cleanup *cleanup.Manager
	orders  *cleanup.Orders
	agents  *agents.Registry
	details *agents.DetailManager
	api     *api.Server
	// eager are the components that Run starts.
	eager []string
	// closers run at the end of Run, for what New opened.
	closers []func() error
}

// New builds the App. Unless WithStore is given, it opens the Postgres
// store when cloud.managed is true, else the Bolt store.
func New(cfg config.Config, opts ...Option) (a *App, err error) {
	b := &builder{}
	for _, o := range opts {
		o(b)
	}
	a = &App{cfg: &cfg, log: b.log}
	if a.log == nil {
		a.log = cfg.Log.NewLogger()
	}
	defer func() {
		if err != nil {
			a.close()
		}
	}()
	ctx := context.Background()

	a.store = b.store
	if a.store == nil {
		st, err := OpenStore(ctx, cfg)
		if err != nil {
			return nil, err
		}
		a.store = st
		a.closers = append(a.closers, st.Close)
	}

	issuer := auth.NewIssuer(a.store)
	if tok := cfg.Auth.BootstrapToken; tok != "" {
		if err := a.installBootstrapToken(ctx, issuer, tok); err != nil {
			a.log.Warn("bootstrap token install failed", "err", err)
		}
	}

	a.rt = runtime.New(a.log)
	if !cfg.ClickHouse.Disabled {
		a.ch = clickhouse.New(cfg.ClickHouse, a.log)
		a.rt.Register(a.ch)
		a.eager = append(a.eager, a.ch.Name())
	} else {
		a.log.Warn("clickhouse disabled via config — ingest not persisted, history unavailable")
	}
	for _, c := range b.components {
		a.rt.Register(c)
		a.eager = append(a.eager, c.Name())
	}

	a.hub = hub.New(a.log, hub.Options{
		LegacySamples:    cfg.Stream.LegacySamples,
		MaxLeasesPerUser: cfg.Stream.MaxLeasesPerUser,
	})
	gate, _ := b.limits.(ChannelLimits)
	plans, _ := b.limits.(AssistantPlans)
	journal := chEvents{ch: a.ch}
	routerOpts := []channels.RouterOption{channels.WithSendCounter(journal)}
	if b.alertLinks != nil {
		routerOpts = append(routerOpts, channels.WithLinks(b.alertLinks))
	}
	router := channels.NewRouter(a.store, cfg.Notify, b.mailer, gate, a.log, routerOpts...)
	notifiers := append([]notify.Notifier{router}, b.notifiers...)
	for _, n := range notifiers {
		if u, ok := n.(notify.JournalUser); ok {
			u.UseJournal(journal)
		}
	}
	a.alerter = alerter.New(a.log, nil, a.hub, journal, a.store, notifiers...)
	// A nil *aicalls.Log in the interface would not be nil.
	var calls mcp.CallLog
	if a.ch != nil {
		a.calls = aicalls.NewLog(chCalls{ch: a.ch}, a.log)
		calls = a.calls
	}
	scanDB, err := a.scanDB()
	if err != nil {
		return nil, err
	}
	scanStore, err := scan.NewStore(scanDB)
	if err != nil {
		return nil, fmt.Errorf("open scan store: %w", err)
	}
	// A nil *clickhouse.Client in the interface would not be nil.
	var versions agents.VersionReader
	if a.ch != nil {
		versions = a.ch
	}
	a.agents = agents.NewRegistry(versions, time.Now)
	care, _ := b.limits.(DiskCareLimits)
	a.scans = scan.NewManager(scanStore, a.store, a.hub, care, a.agents, a.log, nil)
	daily := scan.NewScheduler(a.scans, a.store, a.agents, a.log, nil)
	planStore, err := cleanup.NewStore(scanDB)
	if err != nil {
		return nil, fmt.Errorf("open cleanup plan store: %w", err)
	}
	// The scan manager is the plan gate: it permits all orgs with no gate.
	a.cleanup = cleanup.NewManager(planStore, a.scans, a.scans, a.hub, a.log, nil)
	a.cleanup.UsePolicies(planStore)
	a.orders = cleanup.NewOrders(planStore, a.cleanup, a.store, a.store, a.scans, a.hub, cfg.Cleanup, a.log, nil)
	// A Roles source that knows the emails gives them to the trust prompt.
	emails, _ := b.roles.(api.UserEmails)

	aiStore := assistantStore(a.store)
	if aiStore != nil && cfg.Assistant.Enabled() {
		sweeper := assistant.NewSweeper(aiStore, plans, cfg.Assistant, a.log)
		a.rt.Register(sweeper)
		a.eager = append(a.eager, sweeper.Name())
	}

	routes := make([]func(*api.Server), 0, len(b.routes))
	for _, f := range b.routes {
		routes = append(routes, func(s *api.Server) { f(s) })
	}
	var orgInfo mcp.OrgInfo
	if b.orgInfo != nil {
		orgInfo = orgInfoAdapter{b.orgInfo}
	}
	// A nil *clickhouse.Client in the interface would not be nil.
	var traces agents.TraceWriter
	if a.ch != nil {
		traces = a.ch
	}
	a.details = agents.NewDetailManager(a.store, a.hub, traces, a.log, time.Now)
	a.alerter.SetDetailRequester(a.details)
	a.api = api.New(api.Deps{
		Config:         a.cfg,
		Log:            a.log,
		Runtime:        a.rt,
		Store:          a.store,
		CH:             a.ch,
		Journal:        journal,
		Issuer:         issuer,
		Hub:            a.hub,
		Alerter:        a.alerter,
		Scans:          a.scans,
		Cleanup:        a.cleanup,
		CleanupOrders:  a.orders,
		UserEmails:     emails,
		DailyScans:     daily,
		Agents:         a.agents,
		Details:        a.details,
		OrgInfo:        orgInfo,
		Limits:         b.limits,
		ChannelLimits:  gate,
		Leases:         a.hub,
		Roles:          b.roles,
		Channels:       router,
		AssistantStore: aiStore,
		AssistantPlans: plans,
		Calls:          calls,
		Middleware:     b.middleware,
		Routes:         routes,
	})
	return a, nil
}

// assistantStore gives the assistant store of a Postgres store. Any other
// store (Bolt) gives nil, so the assistant is off.
func assistantStore(st store.ConfigStore) assistant.Store {
	p, ok := st.(interface{ Pool() *pgxpool.Pool })
	if !ok {
		return nil
	}
	return assistant.NewPostgresStore(p.Pool())
}

// OpenStore opens the Postgres store when cloud.managed is true, else the
// Bolt store. The caller closes it.
func OpenStore(ctx context.Context, cfg config.Config) (store.ConfigStore, error) {
	if cfg.Cloud.Managed {
		ps, err := store.OpenPostgres(ctx, cfg.Postgres)
		if err != nil {
			return nil, fmt.Errorf("open postgres: %w", err)
		}
		return ps, nil
	}
	bs, err := store.OpenBolt(cfg.Storage.Path)
	if err != nil {
		return nil, fmt.Errorf("open bolt: %w", err)
	}
	return bs, nil
}

// Handler is the HTTP handler of the API, for tests.
func (a *App) Handler() http.Handler { return a.api.Handler() }

// Run serves HTTP until ctx is done. Then it stops the components and
// closes what New opened.
func (a *App) Run(ctx context.Context) error {
	defer a.close()
	// Start the components on boot, so ClickHouse migrations apply and
	// /readyz flips to 200 without a wait for the first ingest.
	for _, name := range a.eager {
		go func() {
			if err := a.rt.Require(context.Background(), name); err != nil {
				a.log.Error("component eager start failed", "name", name, "err", err)
			}
		}()
	}
	go a.alerter.Run(ctx, reachabilitySweepInterval)
	go a.sweep(ctx, "scan: sweep", scanSweepInterval, a.scans.Sweep)
	go a.sweep(ctx, "cleanup: sweep", cleanupSweepInterval, a.cleanup.Sweep)
	go a.sweep(ctx, "cleanup: order sweep", orderSweepInterval, a.orders.Sweep)
	go a.sweep(ctx, "agents: detail sweep", detailSweepInterval, func(context.Context) error { a.details.Sweep(); return nil })
	go a.sweep(ctx, "agents: sweep", agentSweepInterval, func(context.Context) error { a.agents.Sweep(agentMaxAge); return nil })
	callsCtx, stopCalls := context.WithCancel(ctx)
	defer stopCalls()
	callsDone := make(chan struct{})
	if a.calls != nil {
		go func() {
			a.calls.Run(callsCtx)
			close(callsDone)
		}()
	} else {
		close(callsDone)
	}

	err := a.api.Start(ctx)
	// The call log writes its last rows before ClickHouse stops.
	stopCalls()
	<-callsDone
	if stopErr := a.rt.StopAll(context.Background()); stopErr != nil {
		a.log.Warn("stop components", "err", stopErr)
	}
	return err
}

// sweep calls fn at each tick until ctx is done. Name starts the log line
// of an error.
func (a *App) sweep(ctx context.Context, name string, every time.Duration, fn func(context.Context) error) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if err := fn(ctx); err != nil {
				a.log.Warn(name, "err", err)
			}
		}
	}
}

func (a *App) close() {
	for _, c := range a.closers {
		_ = c()
	}
	a.closers = nil
}

// scanDB is the Bolt file for disk scans: the file of the Bolt store, or
// a separate file when the store is not Bolt.
func (a *App) scanDB() (*bolt.DB, error) {
	if bs, ok := a.store.(interface{ DB() *bolt.DB }); ok {
		return bs.DB(), nil
	}
	db, err := store.OpenBoltFile(a.cfg.Storage.Path, "scans.db")
	if err != nil {
		return nil, fmt.Errorf("open scan db: %w", err)
	}
	a.closers = append(a.closers, db.Close)
	return db, nil
}

// installBootstrapToken stores the operator token from the config as an
// admin token, once.
func (a *App) installBootstrapToken(ctx context.Context, issuer *auth.TokenIssuer, raw string) error {
	if _, err := issuer.Verify(ctx, raw); err == nil {
		return nil
	}
	if raw == "" {
		return errors.New("empty bootstrap token")
	}
	err := a.store.PutToken(ctx, store.Token{
		ID:    uuid.New(),
		OrgID: store.ZeroOrg,
		Kind:  store.TokenKindAdmin,
		Label: "bootstrap",
		Hash:  store.HashToken(raw),
	})
	if err == nil {
		a.log.Info("bootstrap token installed")
	}
	return err
}

var errCHNotReady = errors.New("clickhouse not ready")

// chCalls gives the AI call log the table of ClickHouse. It drops rows when
// ClickHouse is off or not ready.
type chCalls struct{ ch *clickhouse.Client }

func (s chCalls) WriteAICalls(ctx context.Context, rows []clickhouse.AICall) error {
	if s.ch == nil || !s.ch.Ready() {
		return nil
	}
	return s.ch.WriteAICalls(ctx, rows)
}

// chEvents gives the alerter the events of ClickHouse. It drops events
// when ClickHouse is off or not ready.
type chEvents struct{ ch *clickhouse.Client }

func (s chEvents) WriteEvent(ctx context.Context, e clickhouse.EventRow) error {
	if s.ch == nil || !s.ch.Ready() {
		return nil
	}
	return s.ch.WriteEvent(ctx, e)
}

// RuleSends counts the email sends of one rule for the alert emails.
func (s chEvents) RuleSends(ctx context.Context, q channels.RuleSendsQuery) (int, error) {
	if s.ch == nil {
		return 0, nil
	}
	if !s.ch.Ready() {
		return 0, errCHNotReady
	}
	return s.ch.RuleSends(ctx, clickhouse.RuleSendsQuery(q))
}

func (s chEvents) LastTints(ctx context.Context, since time.Time) ([]clickhouse.TintRow, error) {
	if s.ch == nil {
		return nil, nil
	}
	if !s.ch.Ready() {
		return nil, errCHNotReady
	}
	return s.ch.LastTints(ctx, since)
}

func (s chEvents) LastSeen(ctx context.Context, since time.Time) ([]clickhouse.NodeSeen, error) {
	if s.ch == nil {
		return nil, nil
	}
	if !s.ch.Ready() {
		return nil, errCHNotReady
	}
	return s.ch.LastSeen(ctx, since)
}

func (s chEvents) OpenMarks(ctx context.Context, since time.Time) ([]clickhouse.AlertMark, error) {
	if s.ch == nil {
		return nil, nil
	}
	if !s.ch.Ready() {
		return nil, errCHNotReady
	}
	return s.ch.OpenMarks(ctx, since)
}

// Write stores lines of the alert log. It drops them when ClickHouse is
// off or not ready.
func (s chEvents) Write(ctx context.Context, lines ...notify.Line) error {
	if s.ch == nil || !s.ch.Ready() || len(lines) == 0 {
		return nil
	}
	out := make([]clickhouse.AlertLine, len(lines))
	for i, l := range lines {
		out[i] = clickhouse.AlertLine{TS: l.At, OrgID: l.OrgID, NodeID: l.NodeID, AlertID: l.AlertID, Kind: string(l.Kind), User: l.User, Until: l.Until, Text: l.Text}
	}
	return s.ch.WriteAlertLines(ctx, out)
}

func (s chEvents) Registrations(ctx context.Context, since time.Time) ([]clickhouse.NodeSeen, error) {
	if s.ch == nil {
		return nil, nil
	}
	if !s.ch.Ready() {
		return nil, errCHNotReady
	}
	return s.ch.Registrations(ctx, since)
}
