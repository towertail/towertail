package alerter

import (
	"cmp"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

const (
	metricAgentSession = "agent_session"
	metricAgentTotal   = "agent_total"
)

// The limits of the agent rule, by their JSON key.
const (
	limitSessionCPU  = "sessionCpu"
	limitSessionHost = "sessionHost"
	limitSessionMem  = "sessionMem"
	limitTotalCPU    = "totalCpu"
)

// agentHost is the size of the host. The host limits are ratios of it.
type agentHost struct {
	Cores    int
	MemTotal int64
}

func (h agentHost) cpuRatio(pct float64) (float64, bool) {
	if h.Cores <= 0 {
		return 0, false
	}
	return pct / (float64(h.Cores) * 100), true
}

func (h agentHost) memRatio(rss int64) (float64, bool) {
	if h.MemTotal <= 0 {
		return 0, false
	}
	return float64(rss) / float64(h.MemTotal), true
}

// sessionLimit reads one limit of a session. value is false when the host
// size that the limit needs is not known.
type sessionLimit struct {
	name  string
	limit func(store.AgentRule) store.AgentLimit
	value func(it *wire.AgentItem, h agentHost) (float64, bool)
}

var sessionLimits = []sessionLimit{
	{limitSessionCPU, func(r store.AgentRule) store.AgentLimit { return r.SessionCPU },
		func(it *wire.AgentItem, _ agentHost) (float64, bool) { return it.CPUPct, true }},
	{limitSessionHost, func(r store.AgentRule) store.AgentLimit { return r.SessionHost },
		func(it *wire.AgentItem, h agentHost) (float64, bool) { return h.cpuRatio(it.CPUPct) }},
	{limitSessionMem, func(r store.AgentRule) store.AgentLimit { return r.SessionMem },
		func(it *wire.AgentItem, h agentHost) (float64, bool) { return h.memRatio(it.RSS) }},
}

// agentKey is the identity of one session limit across samples. A reused
// PID with a new start time is a new key. The total limit has no session.
type agentKey struct {
	pid   int32
	start int64
	limit string
}

var totalKey = agentKey{limit: limitTotalCPU}

// metric is the state key: "agent_session/<pid>/<start_unix>/<limit>" or
// "agent_total".
func (k agentKey) metric() string {
	if k.limit == limitTotalCPU {
		return metricAgentTotal
	}
	return fmt.Sprintf("%s/%d/%d/%s", metricAgentSession, k.pid, k.start, k.limit)
}

func newAgentKey(it *wire.AgentItem, limit string) agentKey {
	k := agentKey{pid: it.PID, limit: limit}
	if t, err := time.Parse(time.RFC3339, it.StartTS); err == nil {
		k.start = t.Unix()
	}
	return k
}

type agentEntry struct {
	highWindow
	item    wire.AgentItem
	level   Tint
	value   float64
	limit   float64
	sustain time.Duration
	// present is false when the latest sample did not list the session.
	present bool
}

// agentChange is one session limit that is newly over (from ok), changes its
// level, or is no longer over (to ok).
type agentChange struct {
	key        string
	item       *wire.AgentItem
	limit      string
	from, to   Tint
	value      float64
	limitValue float64
	since      time.Time
	at         time.Time
}

// agentTracker follows the AI sessions of one node, with the window rules of
// the long processes. Each session limit has its own window.
type agentTracker struct {
	entries  map[agentKey]*agentEntry
	reported map[agentKey]agentChange
}

func newAgentTracker() *agentTracker {
	return &agentTracker{entries: map[agentKey]*agentEntry{}, reported: map[agentKey]agentChange{}}
}

func (t *agentTracker) empty() bool { return len(t.entries) == 0 && len(t.reported) == 0 }

// restore makes the total limit open again after a restart. The window
// starts full, so the alert closes when the total is low.
func (t *agentTracker) restore(level Tint, since time.Time) {
	t.entries[totalKey] = &agentEntry{
		highWindow: highWindow{points: []procPoint{{t: since, high: true}}, lastAt: since, highSince: since, flagged: true},
		level:      level,
	}
	t.reported[totalKey] = agentChange{key: totalKey.metric(), item: &wire.AgentItem{}, limit: limitTotalCPU, from: TintOK, to: level, since: since, at: since}
}

// observe feeds one sample and gives the changes. A nil list is a sample
// with no sessions. A session that is not in the list ends its alerts.
func (t *agentTracker) observe(list *wire.AgentList, host agentHost, rule store.AgentRule, at time.Time) []agentChange {
	if !rule.Enabled {
		clear(t.entries)
		return t.diff(at)
	}
	for _, e := range t.entries {
		if at.Before(e.lastAt) {
			clear(t.entries)
			break
		}
	}
	seen := map[agentKey]bool{}
	if list != nil {
		for _, it := range sessionsOf(list) {
			for _, s := range sessionLimits {
				l := s.limit(rule)
				v, ok := s.value(&it, host)
				t.feed(seen, newAgentKey(&it, s.name), it, l, v, ok && v >= l.Value, at)
			}
		}
		v, ok := host.cpuRatio(list.CPUPct)
		total := wire.AgentItem{CPUPct: list.CPUPct, RSS: list.RSS, Procs: list.Procs}
		t.feed(seen, totalKey, total, rule.TotalCPU, v, ok && v >= rule.TotalCPU.Value, at)
	}
	for k, e := range t.entries {
		if !seen[k] {
			e.present = false
			e.record(false, at, e.sustain)
		}
	}
	for k, e := range t.entries {
		if !slices.ContainsFunc(e.points, func(p procPoint) bool { return p.high }) {
			delete(t.entries, k)
		}
	}
	return t.diff(at)
}

func (t *agentTracker) feed(seen map[agentKey]bool, k agentKey, it wire.AgentItem, l store.AgentLimit, v float64, high bool, at time.Time) {
	seen[k] = true
	e, ok := t.entries[k]
	if !ok {
		if !high {
			return
		}
		e = &agentEntry{highWindow: highWindow{lastAt: at}}
		t.entries[k] = e
	}
	e.item, e.level, e.value, e.limit, e.present = it, l.Level, v, l.Value, true
	e.sustain = time.Duration(l.SustainSeconds) * time.Second
	e.record(high, at, e.sustain)
}

// sessionsOf gives the listed sessions, then the idle sessions that the
// sampler lists with short rows. An idle row has no drivers and no top.
func sessionsOf(list *wire.AgentList) []wire.AgentItem {
	out := slices.Clone(list.Items)
	for _, i := range list.Idle.Items {
		it := wire.AgentItem{
			PID: i.PID, StartTS: i.StartTS, Kind: i.Kind, Headless: i.Headless,
			ParentPID: i.ParentPID, Session: i.Session, CPUPct: i.CPUPct, RSS: i.RSS,
		}
		if i.Driver != "" {
			it.Drivers = []wire.AgentDriver{{Kind: i.Driver, Primary: true}}
		}
		out = append(out, it)
	}
	return out
}

// diff compares the flagged set with the reported set and updates the
// reported set.
func (t *agentTracker) diff(at time.Time) []agentChange {
	var out []agentChange
	now := map[agentKey]bool{}
	for k, e := range t.entries {
		if !e.flagged || !e.present || e.highSince.IsZero() {
			continue
		}
		now[k] = true
		item := e.item
		c := agentChange{
			key: k.metric(), item: &item, limit: k.limit, from: TintOK, to: e.level,
			value: e.value, limitValue: e.limit, since: e.highSince, at: at,
		}
		if old, ok := t.reported[k]; !ok {
			out = append(out, c)
		} else if old.to != e.level {
			c.from = old.to
			out = append(out, c)
		}
		t.reported[k] = c
	}
	for k, c := range t.reported {
		if now[k] {
			continue
		}
		delete(t.reported, k)
		c.from, c.to, c.at = c.to, TintOK, at
		out = append(out, c)
	}
	slices.SortFunc(out, func(a, b agentChange) int {
		return cmp.Or(cmp.Compare(a.item.PID, b.item.PID), cmp.Compare(a.limit, b.limit))
	})
	return out
}

// payload is the data that the alert list reads. The primary driver keeps
// only the kind and the context that the sampler filtered.
func (c agentChange) payload() map[string]any {
	it := c.item
	p := map[string]any{
		"cpu_pct":     it.CPUPct,
		"rss":         it.RSS,
		"procs":       it.Procs,
		"limit":       c.limit,
		"limit_value": c.limitValue,
		"high_since":  c.since,
		"pid":         it.PID,
	}
	if c.limit == limitTotalCPU {
		return p
	}
	p["start_ts"], p["kind"] = it.StartTS, it.Kind
	if it.ParentPID != 0 {
		p["parent_pid"] = it.ParentPID
	}
	if s := it.Session; s != nil {
		for k, v := range map[string]string{"session_id": s.ID, "title": s.Title, "model": s.Model} {
			if v != "" {
				p[k] = v
			}
		}
	}
	if d := primaryDriver(it); d != nil {
		pd := map[string]any{"kind": d.Kind}
		if len(d.Ctx) > 0 {
			pd["ctx"] = d.Ctx
		}
		p["primary"] = pd
	}
	for k, v := range map[string]string{"cwd": it.Cwd, "repo": it.Repo} {
		if v != "" {
			p[k] = v
		}
	}
	if it.Top != nil {
		p["top"] = map[string]any{"pid": it.Top.PID, "name": it.Top.Name, "cpu_pct": it.Top.CPUPct}
	}
	return p
}

// detail is the alert text, for example
// `AI session "Fix login" (claude, pid 812) uses 150% CPU for 5m. Top process: node (pid 900) at 120% CPU.`.
func (c agentChange) detail() string {
	who := "AI sessions"
	if c.limit != limitTotalCPU {
		who = sessionLabel(c.item)
	}
	if c.to == TintOK {
		if c.limit == limitTotalCPU {
			return who + " are back under the limit."
		}
		return who + " is back under the limit."
	}
	d := shortDuration(c.at.Sub(c.since))
	var s string
	switch c.limit {
	case limitSessionCPU:
		s = fmt.Sprintf("%s uses %.0f%% CPU for %s.", who, c.value, d)
	case limitSessionHost:
		s = fmt.Sprintf("%s uses %.0f%% of the host CPU for %s.", who, c.value*100, d)
	case limitSessionMem:
		s = fmt.Sprintf("%s uses %.0f%% of the host memory for %s.", who, c.value*100, d)
	default:
		s = fmt.Sprintf("%s use %.0f%% of the host CPU for %s.", who, c.value*100, d)
	}
	if t := c.item.Top; t != nil && c.limit != limitTotalCPU {
		s += fmt.Sprintf(" Top process: %s (pid %d) at %.0f%% CPU.", t.Name, t.PID, t.CPUPct)
	}
	return s
}

// primaryDriver is the primary driver of the session, or nil.
func primaryDriver(it *wire.AgentItem) *wire.AgentDriver {
	for i := range it.Drivers {
		if it.Drivers[i].Primary {
			return &it.Drivers[i]
		}
	}
	return nil
}

// sessionLabel names a session for people: its title or its kind, the kind, the
// pid and the primary driver.
func sessionLabel(it *wire.AgentItem) string {
	var parts []string
	if it.Session != nil && it.Session.Title != "" {
		parts = append(parts, it.Kind)
	}
	parts = append(parts, "pid "+strconv.Itoa(int(it.PID)))
	if d := primaryDriver(it); d != nil && d.Kind != "" {
		parts = append(parts, "via "+d.Kind)
	}
	name := it.Kind
	if it.Session != nil && it.Session.Title != "" {
		name = strconv.Quote(it.Session.Title)
	}
	return fmt.Sprintf("AI session %s (%s)", name, strings.Join(parts, ", "))
}
