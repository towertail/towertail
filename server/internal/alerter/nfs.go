package alerter

import (
	"fmt"
	"maps"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/store"
)

const nfsSustain = store.NFSSustainSeconds * time.Second

func nfsKey(nk nodeKey, source string) stateKey {
	return stateKey{org: nk.org, node: nk.node, metric: metricNFS + "/" + source}
}

func (e *Engine) trackNFS(nk nodeKey, source string) {
	if e.nfsSources[nk] == nil {
		e.nfsSources[nk] = map[string]bool{}
	}
	e.nfsSources[nk][source] = true
}

func (e *Engine) untrackNFS(nk nodeKey, source string) {
	delete(e.nfsSources[nk], source)
	if len(e.nfsSources[nk]) == 0 {
		delete(e.nfsSources, nk)
	}
}

// evalNFS runs under stateMu. Each source has its own state, with a fixed
// sustain time. A source that is not in checks gets the level ok, so an
// open alert closes after the sustain time, and the state is then dropped.
// A muted check closes the open alerts quietly.
func (e *Engine) evalNFS(orgID, nodeID uuid.UUID, checks []store.NFSSourceCheck, muted bool, tolerance float64, at time.Time, debounce time.Duration) []change {
	nk := nodeKey{org: orgID, node: nodeID}
	if len(checks) == 0 && len(e.nfsSources[nk]) == 0 {
		return nil
	}
	var out []change
	seen := map[string]bool{}
	for _, c := range checks {
		seen[c.Source] = true
		k := nfsKey(nk, c.Source)
		if o := e.open[k]; o != nil {
			o.peak = max(o.peak, nfsValue(c))
		}
		st := e.states[k]
		if st == nil {
			st = &metricState{}
			e.states[k] = st
			e.trackNFS(nk, c.Source)
		}
		from := st.tint
		to, changed := st.step(c.Tint, at, nfsSustain, tolerance, debounce)
		if !changed {
			continue
		}
		ch := change{key: k, from: from, to: to, value: nfsValue(c), at: at, detail: c.Text, payload: nfsPayload(c)}
		if to == TintOK {
			ch.detail = "NFS activity from " + c.Source + " is back under the limits."
		}
		out = append(out, ch)
	}
	for _, source := range slices.Sorted(maps.Keys(e.nfsSources[nk])) {
		if seen[source] {
			continue
		}
		k := nfsKey(nk, source)
		st := e.states[k]
		if st == nil || st.tint == TintOK {
			delete(e.states, k)
			e.untrackNFS(nk, source)
			continue
		}
		if muted {
			ch := st.set(k, TintOK, 0, at)
			ch.quiet, ch.reason, ch.detail = true, reasonMuted, "NFS checks are muted."
			ch.payload = map[string]any{"source": source}
			out = append(out, ch)
			delete(e.states, k)
			e.untrackNFS(nk, source)
			continue
		}
		from := st.tint
		to, changed := st.step(TintOK, at, nfsSustain, tolerance, debounce)
		if !changed {
			continue
		}
		out = append(out, change{
			key: k, from: from, to: to, at: at, payload: map[string]any{"source": source},
			detail: "No NFS activity from " + source + " in the last " + shortMinutes(nfsSustain) + ".",
		})
	}
	return out
}

func nfsValue(c store.NFSSourceCheck) float64 { return float64(max(c.MountsPerH, c.ResetsPerH)) }

func nfsPayload(c store.NFSSourceCheck) map[string]any {
	return map[string]any{"source": c.Source, "mounts_per_h": c.MountsPerH, "resets_per_h": c.ResetsPerH}
}

func shortMinutes(d time.Duration) string { return fmt.Sprintf("%d min", int(d.Minutes())) }

// evalPanics runs under stateMu. The count of panics in 7 days is the
// value. There is no sustain time, and a new state starts at ok, so a first
// sample with a panic opens the alert. A muted rule closes the alert quietly.
func (e *Engine) evalPanics(orgID, nodeID uuid.UUID, c *schema.CrashInfo, pair store.ThresholdPair, muted bool, at time.Time) (change, bool) {
	k := stateKey{org: orgID, node: nodeID, metric: metricKernelPanics}
	if muted {
		return e.muteMetric(k, at)
	}
	value := float64(c.Panics7d)
	if o := e.open[k]; o != nil {
		o.peak = max(o.peak, value)
	}
	st := e.states[k]
	if st == nil {
		st = newMetricState(TintOK, at)
		e.states[k] = st
	}
	from := st.tint
	to, changed := st.step(rawTint(value, pair), at, 0, 1, 0)
	if !changed {
		return change{}, false
	}
	ch := change{key: k, from: from, to: to, value: value, at: at, warn: pair.Warn, critical: pair.Critical}
	ch.detail, ch.payload = "No kernel panic in the last 7 days.", map[string]any{}
	if to != TintOK && len(c.Panics) > 0 {
		p := c.Panics[0]
		ch.detail = panicText(c.Panics7d, p)
		ch.payload = map[string]any{"incident": p.Incident, "kext": p.Kext, "ts": p.TS}
	} else if to != TintOK {
		ch.detail = panicCount(c.Panics7d) + " in the last 7 days."
	}
	return ch, true
}

func panicCount(n int) string {
	if n == 1 {
		return "1 kernel panic"
	}
	return fmt.Sprintf("%d kernel panics", n)
}

// panicText gives the count and the newest panic, for example
// "1 kernel panic in the last 7 days. Last: <message> (kext) at <ts>."
func panicText(n int, p schema.PanicReport) string {
	s := panicCount(n) + " in the last 7 days. Last: " + p.Message
	if p.Kext != "" {
		s += " (" + p.Kext + ")"
	}
	if p.TS != "" {
		s += " at " + p.TS
	}
	return s + "."
}
