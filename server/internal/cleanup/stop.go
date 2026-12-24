package cleanup

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"
	bolt "go.etcd.io/bbolt"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// ErrStopOff: the host does not accept stops from the web.
var ErrStopOff = errors.New("cleanup: web stops are off for this host")

// StopReportWait is the time after the expiry of an approved stop that
// the server waits for the report of the host.
const StopReportWait = time.Minute

// StopOrder is a signed stop. Wire is the object that the admin signs.
// Its states are those of a cleanup order, and failed.
type StopOrder struct {
	ID         uuid.UUID          `json:"id"`
	OrgID      uuid.UUID          `json:"org_id"`
	NodeID     uuid.UUID          `json:"node_id"`
	Wire       schema.StopOrder   `json:"wire"`
	State      OrderState         `json:"state"`
	Reason     string             `json:"reason,omitempty"`
	CreatedBy  uuid.UUID          `json:"created_by"`
	ApprovedBy *uuid.UUID         `json:"approved_by,omitempty"`
	Report     *schema.StopReport `json:"report,omitempty"`
	CreatedTS  time.Time          `json:"created_ts"`
	UpdatedTS  time.Time          `json:"updated_ts"`
}

// Out gives the stop as the apps see it.
func (s StopOrder) Out() wire.StopOrder {
	return wire.StopOrder{
		ID: s.ID, NodeID: s.NodeID, State: string(s.State), Reason: s.Reason, Order: s.Wire,
		ApprovedBy: s.ApprovedBy, Report: s.Report, CreatedTS: s.CreatedTS, UpdatedTS: s.UpdatedTS,
	}
}

func (s StopOrder) expires() time.Time { return time.Unix(s.Wire.ExpiresTS, 0).UTC() }

// stopPolicy gives the policy of the node when the host accepts stops.
func (o *Orders) stopPolicy(ctx context.Context, orgID, nodeID uuid.UUID) (StoredPolicy, error) {
	pol, ok, err := o.Policy(ctx, orgID, nodeID)
	if err == nil && (!ok || !pol.Report.StopEnabled) {
		err = ErrStopOff
	}
	return pol, err
}

// CreateStop makes a stop of one process and gives the assertion options,
// as Create does. Errors: ErrPlan, ErrNoRP, ErrBadInput, ErrStopOff,
// ErrNoKeys, store.ErrNotFound.
func (o *Orders) CreateStop(ctx context.Context, orgID, by, nodeID uuid.UUID, pid int32, startTS string, tree bool) (StopOrder, wire.PasskeyRequestOptions, error) {
	var none StopOrder
	var opts wire.PasskeyRequestOptions
	if err := o.ready(ctx, orgID); err != nil {
		return none, opts, err
	}
	node, err := o.nodes.GetNode(ctx, orgID, nodeID)
	if err != nil {
		return none, opts, err
	}
	start, err := time.Parse(time.RFC3339Nano, startTS)
	if err != nil || start.UnixMilli() <= 0 || pid <= 1 {
		return none, opts, badInput("give a pid above 1 and an RFC 3339 start_ts")
	}
	pol, err := o.stopPolicy(ctx, orgID, nodeID)
	if err != nil {
		return none, opts, err
	}
	if node.MachineID == "" {
		return none, opts, fmt.Errorf("%w: the host has no machine id; it must push with the sampler", ErrStopOff)
	}
	keys, err := o.pinnedKeys(ctx, orgID, by, pol)
	if err != nil {
		return none, opts, err
	}
	if len(keys) == 0 {
		return none, opts, ErrNoKeys
	}
	nonce := make([]byte, 16)
	if _, err := rand.Read(nonce); err != nil {
		return none, opts, err
	}
	now := o.now()
	id := uuid.New()
	s := StopOrder{
		ID: id, OrgID: orgID, NodeID: nodeID, State: OrderAwaiting, CreatedBy: by, CreatedTS: now, UpdatedTS: now,
		Wire: schema.StopOrder{
			V: schema.StopOrderVersion, ID: id.String(), NodeID: nodeID.String(), MachineID: node.MachineID,
			PID: pid, StartTS: schema.FormatTS(start), Tree: tree,
			IssuedTS: now.Unix(), ExpiresTS: now.Add(digest.MaxStopTTL).Unix(), Nonce: b64url(nonce),
		},
	}
	if err := o.store.db.Update(func(tx *bolt.Tx) error { return putJSON(tx.Bucket(bucketStops), id, s) }); err != nil {
		return none, opts, err
	}
	o.publishStop(s)
	return s, o.requestOptions(digest.StopHash(s.Wire), keys), nil
}

// GetStop gives the stop, or store.ErrNotFound (also for a stop of
// another org).
func (o *Orders) GetStop(ctx context.Context, orgID, id uuid.UUID) (StopOrder, error) {
	if o.gate != nil && !o.gate.DiskCareAllowed(ctx, orgID) {
		return StopOrder{}, ErrPlan
	}
	var s StopOrder
	err := o.store.db.View(func(tx *bolt.Tx) error { return getJSON(tx.Bucket(bucketStops), id, &s) })
	if err != nil || s.OrgID != orgID {
		return StopOrder{}, errors.Join(err, store.ErrNotFound)
	}
	return s, nil
}

// ApproveStop checks the assertion of the user over the stop hash and
// puts one signed_stop message on the queue of the node. The host checks
// the assertion again. Errors: ErrPlan, ErrNoRP, ErrExpired,
// ErrOrderFinal, ErrStopOff, cleanup.ErrUnknownKey and the errors of
// cleanup.VerifyAssertion.
func (o *Orders) ApproveStop(ctx context.Context, orgID, userID, id uuid.UUID, a schema.CleanupApproval) (StopOrder, error) {
	var none StopOrder
	if err := o.ready(ctx, orgID); err != nil {
		return none, err
	}
	s, err := o.GetStop(ctx, orgID, id)
	if err != nil {
		return none, err
	}
	switch {
	case s.State != OrderAwaiting:
		return none, ErrOrderFinal
	case !o.now().Before(s.expires()):
		return none, ErrExpired
	}
	ap, err := o.approverOf(ctx, orgID, userID, a.CredentialID)
	if err != nil {
		return none, err
	}
	pol, err := o.stopPolicy(ctx, orgID, s.NodeID)
	if err != nil {
		return none, err
	}
	if !pinned(pol, ap) {
		return none, digest.ErrUnknownKey
	}
	key, err := ap.Key(o.cfg.Origins)
	if err != nil {
		return none, err
	}
	h := digest.StopHash(s.Wire)
	if err := digest.VerifyAssertion(key, h[:], a); err != nil {
		return none, err
	}
	s, err = o.updateStop(id, func(s *StopOrder) error {
		if s.State != OrderAwaiting {
			return ErrOrderFinal
		}
		s.State, s.ApprovedBy = OrderApproved, &userID
		return nil
	})
	if err != nil {
		return none, err
	}
	_ = o.store.touchApprover(ap.ID, o.now())
	payload, err := json.Marshal(schema.SignedStopPayload{Order: s.Wire, Approval: a})
	if err == nil {
		err = o.queue.EnqueueControl(ctx, store.ControlMessage{NodeID: s.NodeID, Kind: store.ControlKindSignedStop, Payload: payload})
	}
	if err != nil {
		o.log.Error("cleanup: queue stop", "stop", id, "err", err)
		_ = o.expireStop(id, OrderApproved, "the server could not queue the stop")
		return none, err
	}
	return s, nil
}

// ReportStop keeps the report of the sampler of the node. Errors:
// store.ErrNotFound (also a stop of another node), ErrOrderFinal,
// ErrBadInput.
func (o *Orders) ReportStop(_ context.Context, orgID, nodeID, id uuid.UUID, r schema.StopReport) (StopOrder, error) {
	states := map[string]OrderState{schema.StopDone: OrderDone, schema.StopRefused: OrderRefused, schema.StopFailed: OrderFailed}
	st, ok := states[r.State]
	switch {
	case r.OrderID != id.String():
		return StopOrder{}, badInput("order_id is not the order of the path")
	case !ok:
		return StopOrder{}, badInput("state must be done, refused or failed")
	}
	return o.updateStop(id, func(s *StopOrder) error {
		if s.OrgID != orgID || s.NodeID != nodeID {
			return store.ErrNotFound
		}
		// A late report is kept: the host can have stopped the process.
		late := s.State == OrderExpired && s.Report == nil && s.ApprovedBy != nil
		if s.State != OrderApproved && !late {
			return ErrOrderFinal
		}
		s.State, s.Reason, s.Report = st, "", &r
		return nil
	})
}

// updateStop changes a stop in one transaction and publishes it. If fn
// gives an error, the stop does not change.
func (o *Orders) updateStop(id uuid.UUID, fn func(*StopOrder) error) (StopOrder, error) {
	var s StopOrder
	err := o.store.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketStops)
		if err := getJSON(b, id, &s); err != nil {
			return err
		}
		if err := fn(&s); err != nil {
			return err
		}
		s.UpdatedTS = o.now()
		return putJSON(b, id, s)
	})
	if err != nil {
		return StopOrder{}, err
	}
	o.publishStop(s)
	return s, nil
}

// expireStop expires a stop that is still in the state from.
func (o *Orders) expireStop(id uuid.UUID, from OrderState, reason string) error {
	_, err := o.updateStop(id, func(s *StopOrder) error {
		if s.State != from {
			return ErrOrderFinal
		}
		s.State, s.Reason = OrderExpired, reason
		return nil
	})
	if errors.Is(err, ErrOrderFinal) {
		return nil
	}
	return err
}

// sweepStops is Sweep for the stops.
func (o *Orders) sweepStops() error {
	now := o.now()
	var list []StopOrder
	if err := o.store.db.View(func(tx *bolt.Tx) error {
		var err error
		list, err = all[StopOrder](tx.Bucket(bucketStops))
		return err
	}); err != nil {
		return err
	}
	var errs []error
	for _, s := range list {
		var err error
		switch {
		case s.State == OrderAwaiting && !now.Before(s.expires()):
			err = o.expireStop(s.ID, OrderAwaiting, "no one signed the stop in 2 minutes")
		case s.State == OrderApproved && !now.Before(s.expires().Add(StopReportWait)):
			err = o.expireStop(s.ID, OrderApproved, "the host did not answer")
		case s.State.Final() && now.Sub(s.UpdatedTS) > FinalTTL:
			err = o.store.db.Update(func(tx *bolt.Tx) error { return tx.Bucket(bucketStops).Delete(s.ID[:]) })
		}
		errs = append(errs, err)
	}
	return errors.Join(errs...)
}

func (o *Orders) publishStop(s StopOrder) {
	if o.notify != nil {
		o.notify.PublishStopOrder(s.OrgID, s.Out())
	}
}
