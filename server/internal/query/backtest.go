package query

import (
	"cmp"
	"context"
	"math"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/alerter"
	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/store"
)

const (
	// MaxSuggestRange is the longest range of SuggestThresholds.
	MaxSuggestRange = 30 * 24 * time.Hour
	// MaxSuggestHosts is the most hosts that one backtest replays.
	MaxSuggestHosts = 50
	// minSuggestLimit is the lowest limit of a generated candidate.
	minSuggestLimit = 0.01
	// MaxAgentMinutes is the most session minutes that one backtest reads.
	MaxAgentMinutes = 500_000
	// agentGap is the time with no row that ends a session in the replay.
	agentGap = 2 * time.Minute
)

// SuggestRequest asks what other limits of cpu, mem or disk would have
// done. A zero NodeID means the hosts that use the org limits. A zero To
// means now. Candidates are extra pairs to test, in the units of the
// rules (ratios). A nil SustainSeconds keeps the sustain time of the rule.
// With Agent set, the request is for that limit of the AI session rule and
// Metric is not used. A pair then counts only at the level of the rule:
// its warn value for a warn rule and its critical value for a critical
// rule. A percent limit takes percents of one core.
type SuggestRequest struct {
	OrgID, NodeID  uuid.UUID
	Metric         store.ThresholdMetric
	Agent          store.AgentLimitKind
	From, To       time.Time
	Candidates     []store.ThresholdPair
	SustainSeconds *int
}

// Candidate is a pair of limits and the replay of it. Count adds up the
// hosts. Current marks the limits that apply now.
type Candidate struct {
	Pair           store.ThresholdPair
	SustainSeconds int
	Count          alerter.ReplayCount
	HostsAlerting  int
	Current        bool
}

// Suggestion is the answer of SuggestThresholds. The data is the 1 minute
// rollup, so the counts are approximate: a short peak inside a minute does
// not show. ActualAlerts and ActualSends are what really happened with the
// limits of that time. Percentiles are of the values of all hosts, as
// ratios.
type Suggestion struct {
	From, To                  time.Time
	Clamped, Truncated        bool
	Approximate               bool
	Resolution                time.Duration
	Metric                    store.ThresholdMetric
	Agent                     store.AgentLimitKind
	Hosts                     int
	ActualAlerts, ActualSends int
	Percentiles               map[string]float64
	Candidates                []Candidate
}

type suggestHost struct {
	id  uuid.UUID
	eff store.EffectiveRules
}

// SuggestThresholds replays the stored values of a metric under the
// current limits, the requested pairs and pairs from the percentiles of
// the data. It uses the engine rules (sustain, tolerance, debounce,
// cooldown and notify level), but not the notify flags. The plan clamps
// From.
func (s *Service) SuggestThresholds(ctx context.Context, r SuggestRequest) (Suggestion, error) {
	m, kind := r.Metric, string(r.Metric)
	uses := func(eff store.EffectiveRules) bool {
		return eff.Sources.Thresholds[m] == store.SourceOrg && !eff.Muted.Has(m)
	}
	switch {
	case r.Agent.Valid():
		m, kind = store.MetricAgents, "agent"
		uses = func(eff store.EffectiveRules) bool {
			return eff.Sources.Agents == store.SourceOrg && eff.Agents.Enabled && !eff.Muted.Has(m)
		}
	case r.Agent != "" || !slices.Contains(store.UsageMetrics, m):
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
	hosts, truncated, err := s.suggestHosts(ctx, r, settings.Rules(), uses)
	if err != nil {
		return Suggestion{}, err
	}
	from, to, clamped := s.clampRange(ctx, r.OrgID, r.From, to, now)
	out := Suggestion{
		From: from, To: to, Clamped: clamped, Truncated: truncated, Approximate: true, Resolution: time.Minute,
		Metric: m, Agent: r.Agent, Hosts: len(hosts), Candidates: []Candidate{},
	}
	if len(hosts) == 0 || !from.Before(to) {
		return out, nil
	}
	ids := make([]uuid.UUID, len(hosts))
	for i, h := range hosts {
		ids[i] = h.id
	}
	replay := s.replayMetric
	if r.Agent != "" {
		replay = s.replayAgents
	}
	if err := replay(ctx, r, settings, hosts, ids, &out); err != nil {
		return Suggestion{}, err
	}
	stats, err := s.AlertStats(ctx, AlertStatsRequest{OrgID: r.OrgID, From: from, To: to, Hosts: ids, Kinds: []string{kind}})
	if err != nil {
		return Suggestion{}, err
	}
	out.ActualAlerts, out.ActualSends = stats.Alerts, stats.Sends
	return out, nil
}

// replayMetric adds the percentiles and the candidates of cpu, mem or disk
// to out.
func (s *Service) replayMetric(ctx context.Context, r SuggestRequest, settings store.ServerSettings, hosts []suggestHost, ids []uuid.UUID, out *Suggestion) error {
	m := r.Metric
	series, err := s.ch.MinuteHistory(ctx, clickhouse.HistoryMultiQuery{OrgID: r.OrgID, NodeIDs: ids, Metrics: []string{string(m)}, From: out.From, To: out.To})
	if err != nil {
		return err
	}
	points, all := replayPoints(m, ids, series)
	out.Percentiles = percentiles(all)

	debounce := time.Duration(settings.NotifyDebounceSeconds) * time.Second
	cooldown := time.Duration(settings.NotifyCooldownSeconds) * time.Second
	ruleOf := func(eff store.EffectiveRules) store.AlertRule {
		rule, _ := eff.Alerts.For(string(m))
		rule.SustainSeconds = r.sustain(rule.SustainSeconds)
		return rule
	}
	ref := r.reference(settings.Rules(), hosts)
	for i, pair := range candidatePairs(ref.Thresholds.Pair(m), r.Candidates, out.Percentiles, minSuggestLimit, 1) {
		c := Candidate{Pair: pair, SustainSeconds: ruleOf(ref).SustainSeconds, Current: i == 0}
		for _, h := range hosts {
			c.add(alerter.NewReplay(ruleOf(h.eff), h.eff.Alerts.Tolerance, debounce, cooldown).Run(points[h.id], pair))
		}
		out.Candidates = append(out.Candidates, c)
	}
	return nil
}

// add adds the count of one host.
func (c *Candidate) add(n alerter.ReplayCount) {
	c.Count = c.Count.Add(n)
	if n.Alerts > 0 {
		c.HostsAlerting++
	}
}

// sustain gives the requested sustain time, or the one of the rule.
func (r SuggestRequest) sustain(rule int) int {
	if r.SustainSeconds == nil {
		return rule
	}
	return min(max(*r.SustainSeconds, 0), store.MaxSustainSeconds)
}

// reference gives the rules of the requested node, or of a host with no
// rules of its own.
func (r SuggestRequest) reference(org store.OrgRules, hosts []suggestHost) store.EffectiveRules {
	if r.NodeID != uuid.Nil {
		return hosts[0].eff
	}
	return org.For(store.HostRules{})
}

// suggestHosts gives the node, or the hosts for which uses is true. It
// gives at most MaxSuggestHosts hosts, by name.
func (s *Service) suggestHosts(ctx context.Context, r SuggestRequest, org store.OrgRules, uses func(store.EffectiveRules) bool) ([]suggestHost, bool, error) {
	if r.NodeID != uuid.Nil {
		n, err := s.node(ctx, r.OrgID, r.NodeID)
		if err != nil {
			return nil, false, err
		}
		return []suggestHost{{n.ID, org.For(n.Rules())}}, false, nil
	}
	nodes, err := s.nodes.ListNodes(ctx, r.OrgID)
	if err != nil {
		return nil, false, err
	}
	slices.SortFunc(nodes, func(a, b store.Node) int {
		return cmp.Or(strings.Compare(a.DisplayName, b.DisplayName), strings.Compare(a.ID.String(), b.ID.String()))
	})
	var out []suggestHost
	for _, n := range nodes {
		eff := org.For(n.Rules())
		if uses(eff) {
			out = append(out, suggestHost{n.ID, eff})
		}
	}
	truncated := len(out) > MaxSuggestHosts
	return out[:min(len(out), MaxSuggestHosts)], truncated, nil
}

// replayPoints converts the series to the units of the rules. The history
// metric cpu is a percent and the rule is a ratio. It also gives all the
// values, sorted.
func replayPoints(m store.ThresholdMetric, ids []uuid.UUID, series map[uuid.UUID]map[string][]clickhouse.HistoryPoint) (map[uuid.UUID][]alerter.ReplayPoint, []float64) {
	scale := 1.0
	if m == store.MetricCPU {
		scale = 100
	}
	out := make(map[uuid.UUID][]alerter.ReplayPoint, len(ids))
	var all []float64
	for _, id := range ids {
		for _, p := range series[id][string(m)] {
			out[id] = append(out[id], alerter.ReplayPoint{At: p.TS, Value: p.Value / scale})
			all = append(all, p.Value/scale)
		}
	}
	slices.Sort(all)
	return out, all
}

// percentiles gives p50, p95, p99, p99.9 and the maximum of sorted values
// (nearest rank), or nil with no values.
func percentiles(sorted []float64) map[string]float64 {
	if len(sorted) == 0 {
		return nil
	}
	at := func(p float64) float64 {
		return sorted[max(int(math.Ceil(p*float64(len(sorted))))-1, 0)]
	}
	return map[string]float64{"p50": at(0.5), "p95": at(0.95), "p99": at(0.99), "p99.9": at(0.999), "max": sorted[len(sorted)-1]}
}

// candidatePairs lists the current pair, then the requested pairs, then
// the pairs from the percentiles (p95/p99 and p99/p99.9). Each pair is
// capped to lo to hi and a pair is listed once.
func candidatePairs(current store.ThresholdPair, asked []store.ThresholdPair, pct map[string]float64, lo, hi float64) []store.ThresholdPair {
	out := []store.ThresholdPair{current}
	add := func(p store.ThresholdPair) {
		p.Warn = min(max(math.Round(p.Warn*1000)/1000, lo), hi)
		p.Critical = min(max(math.Round(p.Critical*1000)/1000, p.Warn), hi)
		if !slices.Contains(out, p) {
			out = append(out, p)
		}
	}
	for _, p := range asked {
		add(p)
	}
	if pct != nil {
		add(store.ThresholdPair{Warn: pct["p95"], Critical: pct["p99"]})
		add(store.ThresholdPair{Warn: pct["p99"], Critical: pct["p99.9"]})
	}
	return out
}
