package alerter

import (
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/notify"
	"github.com/towertail/towertail/server/wire"
)

const (
	// flapWindow is the time in which more than flapLimit opens mean a flap.
	flapWindow = 30 * time.Minute
	flapLimit  = 3
	// flapSettle is the time without a change after which a flapping host
	// is stable again.
	flapSettle = 30 * time.Minute
	// flapHoldMax is the down time after which a flapping host sends the
	// normal stopped reporting notification.
	flapHoldMax = 10 * time.Minute
)

type flapVerdict int

const (
	flapNone flapVerdict = iota
	// flapStart is the change that starts the flap. It sends one
	// notification.
	flapStart
	// flapHold is a change of a flapping host. It sends no notification.
	flapHold
)

type flapState struct {
	// opens are the times of the last reachability alerts.
	opens    []time.Time
	flapping bool
	// since is the start of the first outage of the flap.
	since time.Time
	// blips and down count the outages of the flap and their time.
	blips int
	down  time.Duration
	// downSince is the start of the current outage. It is zero while the
	// host is reachable.
	downSince time.Time
	// downSent is true after the notification of a long outage.
	downSent bool
	// last is the time of the last change.
	last    time.Time
	alertID uuid.UUID
}

// flapGuard finds hosts whose reachability alert opens and closes again
// and again. The state stays in memory.
type flapGuard struct {
	mu    sync.Mutex
	nodes map[nodeKey]*flapState
}

func newFlapGuard() *flapGuard {
	return &flapGuard{nodes: map[nodeKey]*flapState{}}
}

// check rates one reachability change. With flapStart it gives the number
// of opens in the window.
func (g *flapGuard) check(nk nodeKey, c change) (flapVerdict, int) {
	g.mu.Lock()
	defer g.mu.Unlock()
	s := g.nodes[nk]
	if s == nil {
		s = &flapState{}
		g.nodes[nk] = s
	}
	opening := c.to == wire.TintCritical
	if opening && c.reason != notify.ReasonStoppedReporting {
		return flapNone, 0
	}
	if opening {
		s.opens = append(s.opens, c.at)
		s.trim(c.at)
	}
	if s.flapping {
		s.last = c.at
		if opening {
			s.blips++
			s.downSince, s.downSent = c.since, false
			if s.downSince.IsZero() {
				s.downSince = c.at
			}
		} else if !s.downSince.IsZero() {
			s.down += time.Duration(c.value * float64(time.Second))
			s.downSince = time.Time{}
		}
		return flapHold, 0
	}
	if !opening || len(s.opens) <= flapLimit {
		return flapNone, 0
	}
	s.flapping, s.last, s.blips = true, c.at, 1
	s.since, s.downSince = c.since, c.since
	if s.since.IsZero() {
		s.since, s.downSince = c.at, c.at
	}
	return flapStart, len(s.opens)
}

// trim drops the opens that are older than the window.
func (s *flapState) trim(now time.Time) {
	i := 0
	for i < len(s.opens) && now.Sub(s.opens[i]) > flapWindow {
		i++
	}
	s.opens = s.opens[i:]
}

// setAlert keeps the id of the alert that started the flap.
func (g *flapGuard) setAlert(nk nodeKey, id uuid.UUID) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if s := g.nodes[nk]; s != nil {
		s.alertID = id
	}
}

// flapEnd is the summary of a flap that ended.
type flapEnd struct {
	node nodeKey
	// since is the start of the first outage, until the end of the last.
	since, until time.Time
	blips        int
	down         time.Duration
	alertID      uuid.UUID
}

// due gives the flaps that ended and the flapping hosts that are down for
// too long. It resets the state of an ended flap and sends each long down
// once.
func (g *flapGuard) due(now time.Time) (ends []flapEnd, downs []nodeKey) {
	g.mu.Lock()
	defer g.mu.Unlock()
	for nk, s := range g.nodes {
		if !s.flapping {
			s.trim(now)
			if len(s.opens) == 0 {
				delete(g.nodes, nk)
			}
			continue
		}
		switch {
		case s.downSince.IsZero() && now.Sub(s.last) >= flapSettle:
			ends = append(ends, flapEnd{node: nk, since: s.since, until: s.last, blips: s.blips, down: s.down, alertID: s.alertID})
			delete(g.nodes, nk)
		case !s.downSince.IsZero() && !s.downSent && now.Sub(s.downSince) > flapHoldMax:
			s.downSent = true
			downs = append(downs, nk)
		}
	}
	return ends, downs
}
