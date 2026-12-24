package cleanup

import (
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/cleanup/cleanuptest"
	"github.com/towertail/sampler/pkg/schema"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/store"
)

// newStopEnv is newOrderEnv with a host that accepts stops.
func newStopEnv(t *testing.T) *orderEnv {
	t.Helper()
	e := newOrderEnv(t, nil)
	e.putStopPolicy(t, true, e.key)
	return e
}

func (e *orderEnv) putStopPolicy(t *testing.T, on bool, keys ...Approver) {
	t.Helper()
	r := schema.CleanupPolicyReport{V: 1, StopEnabled: on, OS: "linux"}
	for _, k := range keys {
		r.Approvers = append(r.Approvers, schema.CleanupApproverInfo{Name: k.Name, Fingerprint: k.Fingerprint})
	}
	if err := e.o.PutPolicy(t.Context(), testOrg, testNode, r); err != nil {
		t.Fatal(err)
	}
}

func (e *orderEnv) createStop(t *testing.T) StopOrder {
	t.Helper()
	s, _, err := e.o.CreateStop(t.Context(), testOrg, e.user, testNode, 42, "2026-05-01T09:00:00.000Z", true)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func (e *orderEnv) approveStop(t *testing.T, s StopOrder) (StopOrder, error) {
	t.Helper()
	h := digest.StopHash(s.Wire)
	return e.o.ApproveStop(t.Context(), testOrg, e.user, s.ID, e.auth.Sign(h[:]))
}

func (e *orderEnv) stopState(t *testing.T, id uuid.UUID) OrderState {
	t.Helper()
	s, err := e.o.GetStop(t.Context(), testOrg, id)
	if errors.Is(err, store.ErrNotFound) {
		return ""
	}
	if err != nil {
		t.Fatal(err)
	}
	return s.State
}

func TestStopOrderCreateRefused(t *testing.T) {
	const start = "2026-05-01T09:00:00.000Z"
	for name, c := range map[string]struct {
		setup func(t *testing.T, e *orderEnv)
		pid   int32
		start string
		want  error
	}{
		"off":           {func(t *testing.T, e *orderEnv) { e.putStopPolicy(t, false, e.key) }, 42, start, ErrStopOff},
		"no keys":       {func(t *testing.T, e *orderEnv) { e.putStopPolicy(t, true) }, 42, start, ErrNoKeys},
		"no machine id": {func(_ *testing.T, e *orderEnv) { e.nodes[testNode] = store.Node{ID: testNode} }, 42, start, ErrStopOff},
		"no node":       {func(_ *testing.T, e *orderEnv) { delete(e.nodes, testNode) }, 42, start, store.ErrNotFound},
		"pid 1":         {nil, 1, start, ErrBadInput},
		"bad start":     {nil, 42, "yesterday", ErrBadInput},
		"start of 0":    {nil, 42, "1970-01-01T00:00:00.000Z", ErrBadInput},
	} {
		e := newStopEnv(t)
		if c.setup != nil {
			c.setup(t, e)
		}
		if _, _, err := e.o.CreateStop(t.Context(), testOrg, e.user, testNode, c.pid, c.start, false); !errors.Is(err, c.want) {
			t.Errorf("%s: err = %v, want %v", name, err, c.want)
		}
	}
}

func TestStopOrderApproveRefused(t *testing.T) {
	for name, c := range map[string]struct {
		approve func(t *testing.T, e *orderEnv, s StopOrder) error
		want    error
	}{
		"other org": {func(t *testing.T, e *orderEnv, s StopOrder) error {
			_, err := e.o.ApproveStop(t.Context(), uuid.New(), e.user, s.ID, e.auth.Sign([]byte("x")))
			return err
		}, store.ErrNotFound},
		"passkey of another user": {func(t *testing.T, e *orderEnv, s StopOrder) error {
			a := cleanuptest.New(testRP, testOrigin)
			e.register(t, uuid.New(), a)
			h := digest.StopHash(s.Wire)
			_, err := e.o.ApproveStop(t.Context(), testOrg, e.user, s.ID, a.Sign(h[:]))
			return err
		}, digest.ErrUnknownKey},
		"key not pinned now": {func(t *testing.T, e *orderEnv, s StopOrder) error {
			e.putStopPolicy(t, true)
			_, err := e.approveStop(t, s)
			return err
		}, digest.ErrUnknownKey},
		"off now": {func(t *testing.T, e *orderEnv, s StopOrder) error {
			e.putStopPolicy(t, false, e.key)
			_, err := e.approveStop(t, s)
			return err
		}, ErrStopOff},
		"other challenge": {func(t *testing.T, e *orderEnv, s StopOrder) error {
			s.Wire.PID++
			_, err := e.approveStop(t, s)
			return err
		}, digest.ErrChallenge},
	} {
		e := newStopEnv(t)
		if err := c.approve(t, e, e.createStop(t)); !errors.Is(err, c.want) {
			t.Errorf("%s: err = %v, want %v", name, err, c.want)
		}
		if len(e.queue.got) != 0 {
			t.Errorf("%s: queued %d messages", name, len(e.queue.got))
		}
	}
}

func TestStopOrderExpired(t *testing.T) {
	e := newStopEnv(t)
	s := e.createStop(t)
	e.now = e.now.Add(digest.MaxStopTTL)
	if _, err := e.approveStop(t, s); !errors.Is(err, ErrExpired) || len(e.queue.got) != 0 {
		t.Fatalf("err = %v, queue %d", err, len(e.queue.got))
	}
}

func TestStopOrderApproveTwice(t *testing.T) {
	e := newStopEnv(t)
	s := e.createStop(t)
	if _, err := e.approveStop(t, s); err != nil {
		t.Fatal(err)
	}
	if _, err := e.approveStop(t, s); !errors.Is(err, ErrOrderFinal) || len(e.queue.got) != 1 {
		t.Fatalf("err = %v, queue %d", err, len(e.queue.got))
	}
	if f := e.sentO.stops; len(f) != 2 || f[0].State != "awaiting_signature" || f[1].State != "approved" {
		t.Fatalf("frames = %+v", f)
	}
}

func TestSweepStops(t *testing.T) {
	e := newStopEnv(t)
	sweep := func(after time.Duration) {
		e.now = e.now.Add(after)
		if err := e.o.Sweep(t.Context()); err != nil {
			t.Fatal(err)
		}
	}
	unsigned, approved := e.createStop(t), e.createStop(t)
	if _, err := e.approveStop(t, approved); err != nil {
		t.Fatal(err)
	}
	sweep(digest.MaxStopTTL)
	if a, b := e.stopState(t, unsigned.ID), e.stopState(t, approved.ID); a != OrderExpired || b != OrderApproved {
		t.Fatalf("at expiry: %s, %s", a, b)
	}
	sweep(StopReportWait)
	if got := e.stopState(t, approved.ID); got != OrderExpired {
		t.Fatalf("after the wait: %s", got)
	}
	// A late report of the host is kept, for an approved stop only.
	for id, want := range map[uuid.UUID]error{unsigned.ID: ErrOrderFinal, approved.ID: nil} {
		_, err := e.o.ReportStop(t.Context(), testOrg, testNode, id, schema.StopReport{V: 1, OrderID: id.String(), State: schema.StopFailed})
		if !errors.Is(err, want) {
			t.Errorf("late report: err = %v, want %v", err, want)
		}
	}
	if got := e.stopState(t, approved.ID); got != OrderFailed {
		t.Fatalf("after the report: %s", got)
	}
	sweep(FinalTTL + time.Second)
	if a, b := e.stopState(t, unsigned.ID), e.stopState(t, approved.ID); a != "" || b != "" {
		t.Fatalf("after FinalTTL: %q, %q", a, b)
	}
}
