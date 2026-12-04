package alerter

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/notify"
	"github.com/towertail/towertail/server/store"
)

// loadRetry is the wait between two Load attempts, for example while
// ClickHouse starts.
const loadRetry = 5 * time.Second

// Run loads the state, then sweeps for unreachable nodes each interval
// until ctx is done.
func (e *Engine) Run(ctx context.Context, every time.Duration) {
	for {
		err := e.Load(ctx)
		if err == nil {
			break
		}
		e.log.Warn("alerter: load state", "err", err)
		select {
		case <-ctx.Done():
			return
		case <-time.After(loadRetry):
		}
	}
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			e.Sweep(ctx)
		}
	}
}

// Sweep sets nodes with no request for 3 intervals plus a grace to
// unreachable. It also alerts on nodes that sent no sample since their
// registration, and reminds of the alerts whose snooze ended.
func (e *Engine) Sweep(ctx context.Context) {
	now := e.clock.Now()
	e.wakeSnoozed(ctx, now)
	var stale []nodeKey
	e.stateMu.Lock()
	for nk, s := range e.seen {
		if !s.due(now) {
			continue
		}
		if st := e.states[stateKey{org: nk.org, node: nk.node, metric: metricReachability}]; st != nil && st.tint == TintCritical {
			continue
		}
		stale = append(stale, nk)
	}
	e.stateMu.Unlock()

	for _, nk := range stale {
		node, err := e.config.GetNode(ctx, nk.org, nk.node)
		if errors.Is(err, store.ErrNotFound) {
			e.stateMu.Lock()
			delete(e.seen, nk)
			e.stateMu.Unlock()
			continue
		}
		if err != nil {
			e.log.Warn("alerter: sweep get node", "node_id", nk.node, "err", err)
			continue
		}
		if !node.Enabled {
			continue
		}

		k := stateKey{org: nk.org, node: nk.node, metric: metricReachability}
		e.stateMu.Lock()
		s := e.seen[nk]
		if s == nil || !s.due(now) {
			// A sample came while the node was read.
			e.stateMu.Unlock()
			continue
		}
		st := e.states[k]
		if st == nil {
			st = newMetricState(TintOK, s.at)
			e.states[k] = st
		}
		if st.tint == TintCritical {
			e.stateMu.Unlock()
			continue
		}
		c := st.set(k, TintCritical, now.Sub(s.at).Seconds(), now)
		c.reason = notify.ReasonStoppedReporting
		c.since = s.at
		var cleared []procChange
		if t := e.procs[nk]; t != nil {
			cleared = t.drop(now)
			delete(e.procs, nk)
		}
		gap, interval, order, prevOrder := now.Sub(s.at), s.interval, s.order, s.prevOrder
		e.stateMu.Unlock()
		e.log.Info("alerter: stopped reporting", "org_id", nk.org, "node_id", nk.node,
			"gap_s", gap.Seconds(), "interval", interval, "order", order, "prev_order", prevOrder)
		cfg := e.settings(ctx, nk.org)
		e.emit(ctx, cfg, &node, c)
		// The reachability alert covers the processes, so their clear
		// events send no notification.
		for _, pc := range cleared {
			e.emit(ctx, cfg, &node, procEvent(nk, pc, now, true))
		}
	}
	e.sweepExpected(ctx, now)
	e.sweepFlaps(ctx, now)
}

// sweepExpected alerts on nodes with no first sample after
// neverReportedAfter.
func (e *Engine) sweepExpected(ctx context.Context, now time.Time) {
	var due []nodeKey
	e.stateMu.Lock()
	for nk, at := range e.expected {
		if now.Sub(at) > neverReportedAfter {
			due = append(due, nk)
		}
	}
	e.stateMu.Unlock()

	for _, nk := range due {
		node, err := e.config.GetNode(ctx, nk.org, nk.node)
		if errors.Is(err, store.ErrNotFound) {
			e.stateMu.Lock()
			delete(e.expected, nk)
			e.stateMu.Unlock()
			continue
		}
		if err != nil {
			e.log.Warn("alerter: sweep get node", "node_id", nk.node, "err", err)
			continue
		}
		if !node.Enabled {
			continue
		}

		k := stateKey{org: nk.org, node: nk.node, metric: metricReachability}
		e.stateMu.Lock()
		at, ok := e.expected[nk]
		if !ok {
			// A sample came while the node was read.
			e.stateMu.Unlock()
			continue
		}
		delete(e.expected, nk)
		e.seen[nk] = newNodeSeen(at)
		st := e.states[k]
		if st == nil {
			st = newMetricState(TintOK, at)
			e.states[k] = st
		}
		if st.tint == TintCritical {
			// Load restored the alert, so a restart sends no duplicate.
			e.stateMu.Unlock()
			continue
		}
		c := st.set(k, TintCritical, now.Sub(at).Seconds(), now)
		c.reason = notify.ReasonNeverReported
		c.since = at
		e.stateMu.Unlock()
		e.emit(ctx, e.settings(ctx, nk.org), &node, c)
	}
}

// sweepFlaps sends the summary of each flap that ended. It sends the
// stopped reporting notification of a flapping host that is down for too
// long. The summary has no event.
func (e *Engine) sweepFlaps(ctx context.Context, now time.Time) {
	ends, downs := e.flaps.due(now)
	for _, f := range ends {
		node, err := e.config.GetNode(ctx, f.node.org, f.node.node)
		if err != nil {
			e.log.Warn("alerter: sweep get node", "node_id", f.node.node, "err", err)
			continue
		}
		if !node.Enabled || !e.flagsAllow(e.settings(ctx, f.node.org), &node, metricReachability, TintCritical, now) {
			continue
		}
		k := stateKey{org: f.node.org, node: f.node.node, metric: metricReachability}
		a := e.alertOf(change{
			key: k, from: TintCritical, to: TintOK, value: f.down.Seconds(), at: f.until,
			since: f.since, reason: notify.ReasonFlapEnded, count: f.blips,
		}, &node)
		a.EventID, a.AlertID = uuid.New(), f.alertID
		e.notify(a)
	}
	for _, nk := range downs {
		node, err := e.config.GetNode(ctx, nk.org, nk.node)
		if err != nil {
			e.log.Warn("alerter: sweep get node", "node_id", nk.node, "err", err)
			continue
		}
		k := stateKey{org: nk.org, node: nk.node, metric: metricReachability}
		e.stateMu.Lock()
		o := e.open[k]
		e.stateMu.Unlock()
		if o == nil || o.ackedBy != nil || o.snoozedUntil.After(now) || !node.Enabled {
			continue
		}
		if !e.flagsAllow(e.settings(ctx, nk.org), &node, metricReachability, TintCritical, now) {
			continue
		}
		since := o.last.since
		if since.IsZero() {
			since = o.start
		}
		a := e.alertOf(change{
			key: k, from: TintOK, to: TintCritical, value: now.Sub(since).Seconds(), at: now,
			since: since, reason: notify.ReasonStoppedReporting,
		}, &node)
		a.EventID, a.AlertID = uuid.New(), o.id
		e.notify(a)
	}
}
