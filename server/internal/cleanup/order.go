package cleanup

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"
	bolt "go.etcd.io/bbolt"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/config"
	"github.com/towertail/towertail/server/internal/scan"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

var (
	// ErrNoRP: the server has no cleanup.rp_id, so it has no passkeys.
	ErrNoRP = errors.New("cleanup: passkeys are not set up on this server (cleanup.rp_id)")
	// ErrChallenge: the registration challenge is unknown, used or expired.
	ErrChallenge = errors.New("cleanup: the passkey challenge is not valid")
	// ErrOrigin: the origin of the client data is not allowed.
	ErrOrigin = errors.New("cleanup: the passkey origin is not allowed")
	// ErrMachine: the machine id is not the machine id of the node.
	ErrMachine = errors.New("cleanup: the machine id does not match the host")
	// ErrTries: too many wrong pairing codes in the org.
	ErrTries = errors.New("cleanup: too many wrong codes; wait 10 minutes")
	// ErrExpired: the order or the pairing expired.
	ErrExpired = errors.New("cleanup: expired")
	// ErrCleanupOff: the node switch, the host policy or its enabled key
	// does not let the host run orders.
	ErrCleanupOff = errors.New("cleanup: cleanup is off for this host")
	// ErrTooLarge: the order bytes are over the maximum of the host.
	ErrTooLarge = errors.New("cleanup: the order is larger than the maximum of the host")
	// ErrNoKeys: the user has no approver passkey that the host pinned.
	ErrNoKeys = errors.New("cleanup: you have no approver passkey that this host trusts")
	// ErrOrderFinal: the order does not wait for this change.
	ErrOrderFinal = errors.New("cleanup: the order is not open for this change")
	// ErrSameApprover: the approver signed the order already.
	ErrSameApprover = errors.New("cleanup: this passkey approved the order already")
)

func badInput(msg string) error { return fmt.Errorf("%w: %s", ErrBadInput, msg) }

// OrderTTL is the life of an order, from issue to expiry.
const OrderTTL = digest.MaxOrderTTL

// ReportWait is the time after the expiry of an approved order that the
// server waits for the report of the host.
const ReportWait = time.Hour

// MaxOrderItems is the limit of the items of an order.
const MaxOrderItems = 500

// OrderState is the state of an order.
type OrderState string

const (
	OrderAwaiting OrderState = "awaiting_signature"
	OrderApproved OrderState = "approved"
	OrderDone     OrderState = "done"
	OrderRefused  OrderState = "refused"
	OrderExpired  OrderState = "expired"
	// OrderFailed is a state of a stop only: a signal gave an error.
	OrderFailed OrderState = "failed"
)

// Final is true for a state that does not change.
func (s OrderState) Final() bool {
	return s == OrderDone || s == OrderRefused || s == OrderExpired || s == OrderFailed
}

// StoredApproval is one approval of an order.
type StoredApproval struct {
	ApproverID  uuid.UUID              `json:"approver_id"`
	UserID      uuid.UUID              `json:"user_id"`
	Name        string                 `json:"name"`
	Fingerprint string                 `json:"fingerprint"`
	TS          time.Time              `json:"ts"`
	Assertion   schema.CleanupApproval `json:"assertion"`
}

// Order is a cleanup order. Wire is the object that the approvers sign.
type Order struct {
	ID         uuid.UUID             `json:"id"`
	OrgID      uuid.UUID             `json:"org_id"`
	NodeID     uuid.UUID             `json:"node_id"`
	PlanID     uuid.UUID             `json:"plan_id"`
	Wire       schema.CleanupOrder   `json:"wire"`
	Items      []Item                `json:"items"`
	Hash       [32]byte              `json:"hash"`
	State      OrderState            `json:"state"`
	Reason     string                `json:"reason,omitempty"`
	CreatedBy  uuid.UUID             `json:"created_by"`
	Required   int                   `json:"required"`
	Approvals  []StoredApproval      `json:"approvals"`
	Report     *schema.CleanupReport `json:"report,omitempty"`
	CreatedTS  time.Time             `json:"created_ts"`
	ExpiresTS  time.Time             `json:"expires_ts"`
	UpdatedTS  time.Time             `json:"updated_ts"`
	TotalBytes int64                 `json:"total_bytes"`
}

// Out gives the order as the apps see it.
func (o Order) Out() wire.CleanupOrder {
	out := wire.CleanupOrder{
		ID: o.ID, NodeID: o.NodeID, PlanID: o.PlanID, State: string(o.State), Reason: o.Reason,
		Items: make([]wire.CleanupPlanItem, 0, len(o.Items)), TotalBytes: o.TotalBytes, Hash: hex.EncodeToString(o.Hash[:]),
		Nonce: o.Wire.Nonce, IssuedTS: time.Unix(o.Wire.IssuedTS, 0).UTC(), ExpiresTS: time.Unix(o.Wire.ExpiresTS, 0).UTC(),
		CreatedBy: o.CreatedBy, Required: o.Required, Approvals: make([]wire.CleanupApprovalOut, 0, len(o.Approvals)),
		Report: o.Report, Order: o.Wire,
	}
	for _, it := range o.Items {
		out.Items = append(out.Items, wire.CleanupPlanItem{
			ID: it.ID, RecID: it.RecID, Label: it.Label, Group: it.Group, Kind: it.Kind, Regen: it.Regen, Action: it.Action,
			Path: it.Path, Glob: it.Glob, Bytes: it.Bytes, FP: it.FP, Params: it.Params,
		})
	}
	for _, a := range o.Approvals {
		out.Approvals = append(out.Approvals, wire.CleanupApprovalOut{UserID: a.UserID, Name: a.Name, Fingerprint: a.Fingerprint, TS: a.TS.UTC().Truncate(time.Second)})
	}
	return out
}

// NodeReader gives a node.
type NodeReader interface {
	GetNode(ctx context.Context, orgID, id uuid.UUID) (store.Node, error)
}

// OrderNotifier tells the apps about a changed order or stop.
type OrderNotifier interface {
	PublishCleanupOrder(orgID uuid.UUID, o wire.CleanupOrder)
	PublishStopOrder(orgID uuid.UUID, o wire.StopOrder)
}

// Orders makes, checks and carries the signed cleanup orders and stops.
// It cannot sign: each order needs a passkey assertion of an admin, and the host
// checks it again. No MCP tool or assistant tool reaches Orders.
type Orders struct {
	store  *Store
	plans  *Manager
	nodes  NodeReader
	queue  scan.Enqueuer
	gate   Gate
	notify OrderNotifier
	ch     *Challenges
	tries  *codeTries
	cfg    config.CleanupConfig
	log    *slog.Logger
	now    func() time.Time
}

// NewOrders makes Orders. A nil gate permits all orgs. A nil notifier
// sends no frames. now can be nil, then Orders uses time.Now. No origins
// give https://<rp_id>.
func NewOrders(st *Store, plans *Manager, nodes NodeReader, q scan.Enqueuer, g Gate, n OrderNotifier, cfg config.CleanupConfig, log *slog.Logger, now func() time.Time) *Orders {
	if now == nil {
		now = time.Now
	}
	if log == nil {
		log = slog.Default()
	}
	cfg.Origins = slices.Clone(cfg.Origins)
	if cfg.RPID != "" && len(cfg.Origins) == 0 {
		cfg.Origins = []string{"https://" + cfg.RPID}
	}
	return &Orders{
		store: st, plans: plans, nodes: nodes, queue: q, gate: g, notify: n, ch: &Challenges{}, tries: &codeTries{},
		cfg: cfg, log: log, now: func() time.Time { return now().UTC() },
	}
}

// Now gives the time of the clock of Orders.
func (o *Orders) Now() time.Time { return o.now() }

// ready checks the plan of the org and the RP ID.
func (o *Orders) ready(ctx context.Context, orgID uuid.UUID) error {
	if o.gate != nil && !o.gate.DiskCareAllowed(ctx, orgID) {
		return ErrPlan
	}
	if o.cfg.RPID == "" {
		return ErrNoRP
	}
	return nil
}

// PutPolicy keeps the policy report of the sampler of the node.
func (o *Orders) PutPolicy(ctx context.Context, orgID, nodeID uuid.UUID, r schema.CleanupPolicyReport) error {
	if err := validPolicy(r); err != nil {
		return err
	}
	return o.store.PutPolicy(ctx, StoredPolicy{OrgID: orgID, NodeID: nodeID, Report: r, UpdatedTS: o.now()})
}

// Policy gives the policy report of the node of the org.
func (o *Orders) Policy(ctx context.Context, orgID, nodeID uuid.UUID) (StoredPolicy, bool, error) {
	p, ok, err := o.store.Policy(ctx, nodeID)
	if err != nil || !ok || p.OrgID != orgID {
		return StoredPolicy{}, false, err
	}
	return p, true, nil
}

// pinnedKeys gives the approvers of the user that the host pinned.
func (o *Orders) pinnedKeys(ctx context.Context, orgID, userID uuid.UUID, pol StoredPolicy) ([]Approver, error) {
	keys, err := o.store.ListApprovers(ctx, orgID, userID)
	if err != nil {
		return nil, err
	}
	return slices.DeleteFunc(keys, func(a Approver) bool { return !pinned(pol, a) }), nil
}

func pinned(pol StoredPolicy, a Approver) bool {
	return slices.ContainsFunc(pol.Report.Approvers, func(i schema.CleanupApproverInfo) bool { return i.Fingerprint == a.Fingerprint })
}

// Create makes an order for items of a pending plan and gives the
// assertion options: the challenge is OrderHash of the order, and only
// the approver passkeys of the user that the host pinned are allowed.
// Errors: ErrPlan, ErrNoRP, ErrFinal, ErrBadInput, ErrCleanupOff,
// ErrTooLarge, ErrNoKeys, store.ErrNotFound.
func (o *Orders) Create(ctx context.Context, orgID, by, planID uuid.UUID, itemIDs []string) (Order, wire.PasskeyRequestOptions, error) {
	var opts wire.PasskeyRequestOptions
	if err := o.ready(ctx, orgID); err != nil {
		return Order{}, opts, err
	}
	plan, err := o.plans.store.Get(ctx, orgID, planID)
	if err != nil {
		return Order{}, opts, err
	}
	if plan.State != StatePending {
		return Order{}, opts, ErrFinal
	}
	if len(itemIDs) == 0 || len(itemIDs) > MaxOrderItems {
		return Order{}, opts, badInput("name 1 to 500 item ids")
	}
	node, err := o.nodes.GetNode(ctx, orgID, plan.NodeID)
	if err != nil {
		return Order{}, opts, err
	}
	if !node.AllowCleanup {
		return Order{}, opts, fmt.Errorf("%w: turn on Allow cleanup for the host", ErrCleanupOff)
	}
	if node.MachineID == "" {
		return Order{}, opts, fmt.Errorf("%w: the host has no machine id; it must push with the sampler", ErrCleanupOff)
	}
	pol, ok, err := o.Policy(ctx, orgID, plan.NodeID)
	if err != nil {
		return Order{}, opts, err
	}
	if why := usable(pol, ok); why != "" {
		return Order{}, opts, fmt.Errorf("%w: %s", ErrCleanupOff, why)
	}
	items := make([]Item, 0, len(itemIDs))
	var total int64
	for _, id := range itemIDs {
		i := slices.IndexFunc(plan.Items, func(it Item) bool { return it.ID == id })
		switch {
		case i < 0:
			return Order{}, opts, badInput(fmt.Sprintf("item %q is not in the plan", id))
		case slices.ContainsFunc(items, func(it Item) bool { return it.ID == id }):
			return Order{}, opts, badInput(fmt.Sprintf("item %q is named twice", id))
		}
		it := plan.Items[i]
		if why := blocked(pol, ok, it); why != "" {
			return Order{}, opts, badInput(fmt.Sprintf("item %q: %s", id, why))
		}
		it.Blocked = ""
		items = append(items, it)
		total += it.Bytes
	}
	if limit := pol.Report.MaxBytesPerOrder; limit > 0 && total > limit {
		return Order{}, opts, ErrTooLarge
	}
	keys, err := o.pinnedKeys(ctx, orgID, by, pol)
	if err != nil {
		return Order{}, opts, err
	}
	if len(keys) == 0 {
		return Order{}, opts, ErrNoKeys
	}
	nonce := make([]byte, 16)
	if _, err := rand.Read(nonce); err != nil {
		return Order{}, opts, err
	}
	now := o.now()
	id := uuid.New()
	w := schema.CleanupOrder{
		V: schema.CleanupOrderVersion, ID: id.String(), PlanID: plan.ID.String(), NodeID: plan.NodeID.String(),
		MachineID: node.MachineID, IssuedTS: now.Unix(), ExpiresTS: now.Add(OrderTTL).Unix(),
		Nonce: b64url(nonce), PlanDigest: plan.Digest, Items: make([]schema.CleanupItem, 0, len(items)),
	}
	for _, it := range items {
		w.Items = append(w.Items, it.schema())
	}
	ord := Order{
		ID: id, OrgID: orgID, NodeID: plan.NodeID, PlanID: plan.ID, Wire: w, Items: items, Hash: digest.OrderHash(w),
		State: OrderAwaiting, CreatedBy: by, Required: max(1, pol.Report.MinApprovers), Approvals: []StoredApproval{},
		CreatedTS: now, ExpiresTS: time.Unix(w.ExpiresTS, 0).UTC(), UpdatedTS: now, TotalBytes: total,
	}
	if err := o.store.db.Update(func(tx *bolt.Tx) error { return putJSON(tx.Bucket(bucketOrders), ord.ID, ord) }); err != nil {
		return Order{}, opts, err
	}
	o.publish(ord)
	return ord, o.requestOptions(ord.Hash, keys), nil
}

// Get gives the order, or store.ErrNotFound (also for an order of another org).
func (o *Orders) Get(ctx context.Context, orgID, id uuid.UUID) (Order, error) {
	if o.gate != nil && !o.gate.DiskCareAllowed(ctx, orgID) {
		return Order{}, ErrPlan
	}
	var ord Order
	err := o.store.db.View(func(tx *bolt.Tx) error { return getJSON(tx.Bucket(bucketOrders), id, &ord) })
	if err == nil && ord.OrgID != orgID {
		return Order{}, store.ErrNotFound
	}
	return ord, err
}

// Approve checks an assertion of the user over the order hash. When the
// order has Required approvers, it sets the order approved and the plan
// ordered, and puts one disk_cleanup message on the queue of the node.
// The server check is an early stop only: the host checks again. Errors:
// ErrPlan, ErrNoRP, ErrExpired, ErrOrderFinal, ErrSameApprover,
// cleanup.ErrUnknownKey and the errors of cleanup.VerifyAssertion.
func (o *Orders) Approve(ctx context.Context, orgID, userID, orderID uuid.UUID, a schema.CleanupApproval) (Order, error) {
	if err := o.ready(ctx, orgID); err != nil {
		return Order{}, err
	}
	ord, err := o.Get(ctx, orgID, orderID)
	if err != nil {
		return Order{}, err
	}
	now := o.now()
	switch {
	case ord.State != OrderAwaiting:
		return Order{}, ErrOrderFinal
	case !now.Before(ord.ExpiresTS):
		return Order{}, ErrExpired
	}
	ap, err := o.approverOf(ctx, orgID, userID, a.CredentialID)
	if err != nil {
		return Order{}, err
	}
	pol, ok, err := o.Policy(ctx, orgID, ord.NodeID)
	if err != nil {
		return Order{}, err
	}
	if !ok || !pinned(pol, ap) {
		return Order{}, digest.ErrUnknownKey
	}
	key, err := ap.Key(o.cfg.Origins)
	if err != nil {
		return Order{}, err
	}
	if err := digest.VerifyAssertion(key, ord.Hash[:], a); err != nil {
		return Order{}, err
	}
	var plan Plan
	queue := false
	err = o.store.db.Update(func(tx *bolt.Tx) error {
		ob, pb := tx.Bucket(bucketOrders), tx.Bucket(bucketPlans)
		if err := getJSON(ob, orderID, &ord); err != nil {
			return err
		}
		switch {
		case ord.State != OrderAwaiting:
			return ErrOrderFinal
		case slices.ContainsFunc(ord.Approvals, func(s StoredApproval) bool { return s.Fingerprint == ap.Fingerprint }):
			return ErrSameApprover
		}
		ord.Approvals = append(ord.Approvals, StoredApproval{ApproverID: ap.ID, UserID: userID, Name: ap.Name, Fingerprint: ap.Fingerprint, TS: now, Assertion: a})
		ord.UpdatedTS = now
		if len(ord.Approvals) >= ord.Required {
			var err error
			if plan, err = getPlan(pb, orgID, ord.PlanID); err != nil {
				return err
			}
			if plan.State != StatePending {
				return ErrFinal
			}
			plan.State, plan.OrderID, plan.UpdatedTS = StateOrdered, &ord.ID, now
			if err := putPlan(pb, plan); err != nil {
				return err
			}
			ord.State, queue = OrderApproved, true
		}
		return putJSON(ob, ord.ID, ord)
	})
	if err != nil {
		return Order{}, err
	}
	_ = o.store.touchApprover(ap.ID, now)
	if queue {
		if err := o.enqueue(ctx, ord); err != nil {
			o.log.Error("cleanup: queue order", "order", ord.ID, "err", err)
			ord, _ = o.close(ord, OrderExpired, "the server could not queue the order", nil)
			return ord, err
		}
		o.plans.publish(plan)
	}
	o.publish(ord)
	return ord, nil
}

func (o *Orders) enqueue(ctx context.Context, ord Order) error {
	approvals := make([]schema.CleanupApproval, 0, len(ord.Approvals))
	for _, a := range ord.Approvals {
		approvals = append(approvals, a.Assertion)
	}
	payload, err := json.Marshal(schema.DiskCleanupPayload{Order: ord.Wire, Approvals: approvals})
	if err != nil {
		return err
	}
	return o.queue.EnqueueControl(ctx, store.ControlMessage{NodeID: ord.NodeID, Kind: store.ControlKindDiskCleanup, Payload: payload})
}

// close sets a final state on the order and the plan state that goes
// with it. A plan that is ordered by this order goes back to pending,
// unless planState is set.
func (o *Orders) close(ord Order, st OrderState, reason string, planState *State) (Order, error) {
	now := o.now()
	var plan Plan
	planChanged := false
	err := o.store.db.Update(func(tx *bolt.Tx) error {
		ob, pb := tx.Bucket(bucketOrders), tx.Bucket(bucketPlans)
		if err := getJSON(ob, ord.ID, &ord); err != nil {
			return err
		}
		ord.State, ord.Reason, ord.UpdatedTS = st, reason, now
		p, err := getPlan(pb, ord.OrgID, ord.PlanID)
		if err == nil && p.State == StateOrdered && p.OrderID != nil && *p.OrderID == ord.ID {
			p.State, p.UpdatedTS = StatePending, now
			if planState != nil {
				p.State = *planState
			}
			if err := putPlan(pb, p); err != nil {
				return err
			}
			plan, planChanged = p, true
		}
		return putJSON(ob, ord.ID, ord)
	})
	if err != nil {
		return ord, err
	}
	if planChanged {
		o.plans.publish(plan)
	}
	o.publish(ord)
	return ord, nil
}

// Report keeps the report of the sampler of the node. done sets the plan
// done. A refusal with expired or busy sets the plan pending again; other
// refusals set it done. Errors: store.ErrNotFound (also an order of
// another node), ErrOrderFinal, ErrBadInput.
func (o *Orders) Report(ctx context.Context, orgID, nodeID, orderID uuid.UUID, r schema.CleanupReport) (Order, error) {
	var ord Order
	err := o.store.db.View(func(tx *bolt.Tx) error { return getJSON(tx.Bucket(bucketOrders), orderID, &ord) })
	if err != nil {
		return Order{}, err
	}
	if ord.OrgID != orgID || ord.NodeID != nodeID {
		return Order{}, store.ErrNotFound
	}
	switch {
	case r.OrderID != orderID.String():
		return Order{}, badInput("order_id is not the order of the path")
	case r.State != schema.CleanupDone && r.State != schema.CleanupRefused:
		return Order{}, badInput("state must be done or refused")
	case len(r.Items) > len(ord.Items):
		return Order{}, badInput("the report has more items than the order")
	}
	// A late report of an order that the sweep expired is kept: the host
	// can have deleted items.
	late := ord.State == OrderExpired && ord.Report == nil && len(ord.Approvals) >= ord.Required
	if ord.State != OrderApproved && !late {
		return Order{}, ErrOrderFinal
	}
	now := o.now()
	var plan Plan
	planChanged := false
	err = o.store.db.Update(func(tx *bolt.Tx) error {
		ob, pb := tx.Bucket(bucketOrders), tx.Bucket(bucketPlans)
		if err := getJSON(ob, orderID, &ord); err != nil {
			return err
		}
		ord.Report, ord.UpdatedTS, ord.Reason = &r, now, ""
		ord.State = OrderDone
		next := StateDone
		if r.State == schema.CleanupRefused {
			ord.State = OrderRefused
			if r.Code == schema.Expired || r.Code == schema.Busy {
				next = StatePending
			}
		}
		p, err := getPlan(pb, orgID, ord.PlanID)
		if err == nil && (p.State == StateOrdered && p.OrderID != nil && *p.OrderID == ord.ID || late && p.State == StatePending) {
			p.State, p.UpdatedTS, p.OrderID = next, now, &ord.ID
			if err := putPlan(pb, p); err != nil {
				return err
			}
			plan, planChanged = p, true
		}
		return putJSON(ob, ord.ID, ord)
	})
	if err != nil {
		return Order{}, err
	}
	if planChanged {
		o.plans.publish(plan)
	}
	o.publish(ord)
	return ord, nil
}

// Sweep expires the orders that wait for a signature past their expiry,
// and the approved orders with no report ReportWait after their expiry.
// It deletes the final orders older than FinalTTL. It does the same for
// stops, with StopReportWait.
func (o *Orders) Sweep(ctx context.Context) error {
	now := o.now()
	var list []Order
	if err := o.store.db.View(func(tx *bolt.Tx) error {
		var err error
		list, err = all[Order](tx.Bucket(bucketOrders))
		return err
	}); err != nil {
		return err
	}
	errs := []error{o.sweepStops()}
	for _, ord := range list {
		var err error
		switch {
		case ord.State == OrderAwaiting && !now.Before(ord.ExpiresTS):
			_, err = o.close(ord, OrderExpired, "no one signed the order in 15 minutes", nil)
		case ord.State == OrderApproved && !now.Before(ord.ExpiresTS.Add(ReportWait)):
			_, err = o.close(ord, OrderExpired, "the host did not answer", nil)
		case ord.State.Final() && now.Sub(ord.UpdatedTS) > FinalTTL:
			err = o.store.db.Update(func(tx *bolt.Tx) error { return tx.Bucket(bucketOrders).Delete(ord.ID[:]) })
		}
		errs = append(errs, err)
	}
	return errors.Join(errs...)
}

// Run calls Sweep at each tick until ctx is done.
func (o *Orders) Run(ctx context.Context, every time.Duration) {
	t := time.NewTicker(every)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if err := o.Sweep(ctx); err != nil {
				o.log.Warn("cleanup: order sweep", "err", err)
			}
		}
	}
}

func (o *Orders) publish(ord Order) {
	if o.notify != nil {
		o.notify.PublishCleanupOrder(ord.OrgID, ord.Out())
	}
}
