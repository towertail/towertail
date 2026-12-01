package query

import (
	"context"
	"math"
	"slices"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/alerter"
	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// suggestAgents replays one limit of the AI session rule. A session is one
// series, and the counts of all sessions add up. The replay reads the
// minute rollup, so a session below the sampler item limits has no row.
func (s *Service) suggestAgents(ctx context.Context, r SuggestRequest) (Suggestion, error) {
	k := r.Agent
	if !k.Valid() {
		return Suggestion{}, ErrBadMetric
	}
	now := s.now().UTC()
	to := r.To
	if to.IsZero() {
		to = now
	}
	if !r.From.Before(to) || to.Sub(r.From) > MaxSuggestRange {
		return Suggestion{}, ErrBadRange
	}
	if s.ch == nil {
		return Suggestion{}, ErrNoHistory
	}
	settings, err := s.settings(ctx, r.OrgID)
	if err != nil {
		return Suggestion{}, err
	}
	org := settings.Rules()
	hosts, truncated, err := s.suggestHosts(ctx, r, org, func(eff store.EffectiveRules) bool {
		return eff.Sources.Agents == store.SourceOrg && eff.Agents.Enabled && !eff.Muted.Has(store.MetricAgents)
	})
	if err != nil {
		return Suggestion{}, err
	}
	from, to, clamped := s.clampRange(ctx, r.OrgID, r.From, to, now)
	out := Suggestion{
		From: from, To: to, Clamped: clamped, Truncated: truncated, Approximate: true, Resolution: time.Minute,
		Metric: store.MetricAgents, Agent: k, Hosts: len(hosts), Candidates: []Candidate{},
	}
	if len(hosts) == 0 || !from.Before(to) {
		return out, nil
	}
	series, all, cut, err := s.agentSeries(ctx, r.OrgID, k, hosts, from, to)
	if err != nil {
		return Suggestion{}, err
	}
	out.Truncated = out.Truncated || cut
	out.Percentiles = percentiles(all)

	cooldown := time.Duration(settings.NotifyCooldownSeconds) * time.Second
	limitOf := func(eff store.EffectiveRules) store.AgentLimit {
		l := *eff.Agents.Limit(k)
		if r.SustainSeconds != nil {
			l.SustainSeconds = min(max(*r.SustainSeconds, 0), store.MaxSustainSeconds)
		}
		return l
	}
	ref := org.For(store.HostRules{})
	if r.NodeID != uuid.Nil {
		ref = hosts[0].eff
	}
	refLimit := limitOf(ref)
	// The rule has one level, so a pair counts at that level only.
	used := func(p store.ThresholdPair) float64 {
		if refLimit.Level == wire.TintCritical {
			return p.Critical
		}
		return p.Warn
	}
	lo, hi := k.Range()
	var seen []float64
	for _, pair := range candidatePairs(store.ThresholdPair{Warn: refLimit.Value, Critical: refLimit.Value}, r.Candidates, out.Percentiles, lo, hi) {
		v := used(pair)
		if slices.Contains(seen, v) {
			continue
		}
		c := Candidate{Pair: store.ThresholdPair{Warn: v, Critical: v}, SustainSeconds: refLimit.SustainSeconds, Current: len(seen) == 0}
		seen = append(seen, v)
		for _, h := range hosts {
			l := limitOf(h.eff)
			rule := store.AlertRule{SustainSeconds: l.SustainSeconds, Notify: h.eff.Agents.Notify}
			replay := alerter.NewReplay(rule, store.LongProcTolerance, 0, cooldown)
			var n alerter.ReplayCount
			for _, pts := range series[h.id] {
				d := replay.Run(pts, levelPair(l.Level, v))
				n.Alerts += d.Alerts
				n.Critical += d.Critical
				n.Notifications += d.Notifications
				n.WarnTime += d.WarnTime
				n.CriticalTime += d.CriticalTime
			}
			c.Count.Alerts += n.Alerts
			c.Count.Critical += n.Critical
			c.Count.Notifications += n.Notifications
			c.Count.WarnTime += n.WarnTime
			c.Count.CriticalTime += n.CriticalTime
			if n.Alerts > 0 {
				c.HostsAlerting++
			}
		}
		out.Candidates = append(out.Candidates, c)
	}
	ids := make([]uuid.UUID, len(hosts))
	for i, h := range hosts {
		ids[i] = h.id
	}
	stats, err := s.AlertStats(ctx, AlertStatsRequest{OrgID: r.OrgID, From: from, To: to, Hosts: ids, Kinds: []string{"agent"}})
	if err != nil {
		return Suggestion{}, err
	}
	out.ActualAlerts, out.ActualSends = stats.Alerts, stats.Sends
	return out, nil
}

// levelPair gives the pair that has the value at one level only.
func levelPair(level wire.Tint, v float64) store.ThresholdPair {
	if level == wire.TintCritical {
		return store.ThresholdPair{Warn: math.Inf(1), Critical: v}
	}
	return store.ThresholdPair{Warn: v, Critical: math.Inf(1)}
}

// agentSeries gives the replay series of each host, in the unit of the
// limit, and all the values sorted. The total limit has one series for each
// host. A session limit has one for each session. A session ends where its
// rows have a gap, so a value of 0 follows its last row. cut is true when
// the row limit stopped the read.
func (s *Service) agentSeries(ctx context.Context, org uuid.UUID, k store.AgentLimitKind, hosts []suggestHost, from, to time.Time) (map[uuid.UUID][][]alerter.ReplayPoint, []float64, bool, error) {
	ids := make([]uuid.UUID, len(hosts))
	for i, h := range hosts {
		ids[i] = h.id
	}
	out := map[uuid.UUID][][]alerter.ReplayPoint{}
	var all []float64
	if k == store.AgentTotalCPU {
		// The history metric is a percent of the host.
		res, err := s.ch.MinuteHistory(ctx, clickhouse.HistoryMultiQuery{OrgID: org, NodeIDs: ids, Metrics: []string{"agent_cpu"}, From: from, To: to})
		if err != nil {
			return nil, nil, false, err
		}
		for _, id := range ids {
			var pts []alerter.ReplayPoint
			for _, p := range res[id]["agent_cpu"] {
				pts = append(pts, alerter.ReplayPoint{At: p.TS, Value: p.Value / 100})
				all = append(all, p.Value/100)
			}
			if len(pts) > 0 {
				out[id] = [][]alerter.ReplayPoint{pts}
			}
		}
		slices.Sort(all)
		return out, all, false, nil
	}
	size := map[uuid.UUID]clickhouse.HostFacts{}
	if k != store.AgentSessionCPU {
		for _, id := range ids {
			if f, ok, err := s.ch.HostFacts(ctx, org, id, from); err != nil {
				return nil, nil, false, err
			} else if ok {
				size[id] = f
			}
		}
	}
	value := func(m clickhouse.AgentMinute) (float64, bool) {
		f := size[m.NodeID]
		switch {
		case k == store.AgentSessionCPU:
			return m.CPUPct, true
		case k == store.AgentSessionHostCPU && f.Cores > 0:
			return m.CPUPct / (float64(f.Cores) * 100), true
		case k == store.AgentSessionMem && f.MemTotal > 0:
			return float64(m.RSS) / float64(f.MemTotal), true
		}
		return 0, false
	}
	rows, cut, err := s.ch.AgentMinutes(ctx, org, ids, from, to, MaxAgentMinutes)
	if err != nil {
		return nil, nil, false, err
	}
	var (
		cur  []alerter.ReplayPoint
		last clickhouse.AgentMinute
	)
	flush := func() {
		if len(cur) > 0 {
			cur = append(cur, alerter.ReplayPoint{At: last.TS.Add(time.Minute)})
			out[last.NodeID] = append(out[last.NodeID], cur)
			cur = nil
		}
	}
	for _, m := range rows {
		if len(cur) > 0 && (m.NodeID != last.NodeID || m.PID != last.PID || !m.StartTS.Equal(last.StartTS) || m.TS.Sub(last.TS) > agentGap) {
			flush()
		}
		v, ok := value(m)
		if !ok {
			continue
		}
		cur = append(cur, alerter.ReplayPoint{At: m.TS, Value: v})
		all = append(all, v)
		last = m
	}
	flush()
	slices.Sort(all)
	return out, all, cut, nil
}
