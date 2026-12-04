package alerter

import (
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/notify"
)

func flapOpen(at time.Time) change {
	return change{from: TintOK, to: TintCritical, at: at, since: at.Add(-time.Minute), value: 60, reason: notify.ReasonStoppedReporting}
}

func flapClose(at time.Time, down time.Duration) change {
	return change{from: TintCritical, to: TintOK, at: at, value: down.Seconds()}
}

// cycle runs one outage of 2 min and gives the time after the close.
func (g *flapGuard) cycle(nk nodeKey, at time.Time) (flapVerdict, flapVerdict, time.Time) {
	open, _ := g.check(nk, flapOpen(at))
	end := at.Add(2 * time.Minute)
	closed, _ := g.check(nk, flapClose(end, 2*time.Minute))
	return open, closed, end
}

func TestFlapGuardStartsOnFourthOpen(t *testing.T) {
	g := newFlapGuard()
	nk := nodeKey{org: uuid.New(), node: uuid.New()}
	at := t0
	for i := range 3 {
		open, closed, end := g.cycle(nk, at)
		if open != flapNone || closed != flapNone {
			t.Fatalf("cycle %d: %v, %v", i, open, closed)
		}
		at = end.Add(3 * time.Minute)
	}
	v, n := g.check(nk, flapOpen(at))
	if v != flapStart || n != 4 {
		t.Fatalf("fourth open = %v, %d", v, n)
	}
	if v, _ := g.check(nk, flapClose(at.Add(time.Minute), time.Minute)); v != flapHold {
		t.Fatalf("close = %v, want hold", v)
	}
	if v, _ := g.check(nk, flapOpen(at.Add(5*time.Minute))); v != flapHold {
		t.Fatalf("next open = %v, want hold", v)
	}
}

func TestFlapGuardIgnoresNeverReported(t *testing.T) {
	g := newFlapGuard()
	nk := nodeKey{org: uuid.New(), node: uuid.New()}
	c := flapOpen(t0)
	c.reason = notify.ReasonNeverReported
	for range 5 {
		if v, _ := g.check(nk, c); v != flapNone {
			t.Fatalf("verdict = %v", v)
		}
	}
}

func TestFlapGuardWindowSlides(t *testing.T) {
	g := newFlapGuard()
	nk := nodeKey{org: uuid.New(), node: uuid.New()}
	at := t0
	for range 3 {
		_, _, end := g.cycle(nk, at)
		at = end.Add(time.Minute)
	}
	open, closed, _ := g.cycle(nk, at.Add(31*time.Minute))
	if open != flapNone || closed != flapNone {
		t.Fatalf("verdicts = %v, %v", open, closed)
	}
}

func TestFlapGuardDueEndsAfterSettle(t *testing.T) {
	g := newFlapGuard()
	nk := nodeKey{org: uuid.New(), node: uuid.New()}
	at := t0
	var end time.Time
	for range 4 {
		_, _, end = g.cycle(nk, at)
		at = end.Add(time.Minute)
	}
	g.setAlert(nk, uuid.Nil)
	if ends, downs := g.due(end.Add(flapSettle - time.Second)); len(ends) != 0 || len(downs) != 0 {
		t.Fatalf("early: %+v, %v", ends, downs)
	}
	ends, _ := g.due(end.Add(flapSettle))
	if len(ends) != 1 {
		t.Fatalf("ends = %+v", ends)
	}
	f := ends[0]
	if f.node != nk || f.blips != 1 || f.down != 2*time.Minute || !f.until.Equal(end) {
		t.Fatalf("end = %+v", f)
	}
	if ends, _ := g.due(end.Add(2 * flapSettle)); len(ends) != 0 {
		t.Fatalf("state not reset: %+v", ends)
	}
	if v, _ := g.check(nk, flapOpen(end.Add(time.Hour))); v != flapNone {
		t.Fatalf("open after reset = %v", v)
	}
}

func TestFlapGuardDueLongDown(t *testing.T) {
	g := newFlapGuard()
	nk := nodeKey{org: uuid.New(), node: uuid.New()}
	at := t0
	for range 3 {
		_, _, end := g.cycle(nk, at)
		at = end.Add(time.Minute)
	}
	c := flapOpen(at)
	if v, _ := g.check(nk, c); v != flapStart {
		t.Fatalf("verdict = %v", v)
	}
	if _, downs := g.due(c.since.Add(flapHoldMax)); len(downs) != 0 {
		t.Fatalf("early: %v", downs)
	}
	_, downs := g.due(c.since.Add(flapHoldMax + time.Second))
	if len(downs) != 1 || downs[0] != nk {
		t.Fatalf("downs = %v", downs)
	}
	if ends, downs := g.due(c.since.Add(flapHoldMax + time.Minute)); len(ends) != 0 || len(downs) != 0 {
		t.Fatalf("sent twice: %+v, %v", ends, downs)
	}
}
