package cleanup

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"math/big"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"
	bolt "go.etcd.io/bbolt"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// TrustTag is the first value of the pairing challenge form.
const TrustTag = "towertail-cleanup-trust-v1"

const (
	// PairingTTL is the life of a pairing.
	PairingTTL = 10 * time.Minute
	// MaxCodeTries is the number of wrong codes in an org that stops the
	// open pairings of the org for CodeLock.
	MaxCodeTries = 5
	CodeLock     = 10 * time.Minute
	codeLen      = 6
	// codeChars has no 0, O, 1 and I.
	codeChars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
)

// States of a pairing.
const (
	PairingWaiting = schema.TrustWaiting
	PairingReady   = schema.TrustReady
	PairingUsed    = "used"
	PairingExpired = schema.TrustExpired
)

// Pairing is a trust pairing that `towertail-sampler cleanup trust`
// opened. An admin completes it with an approver passkey; then the
// sampler gets the key once and a person compares the fingerprint.
type Pairing struct {
	ID         uuid.UUID  `json:"id"`
	Code       string     `json:"code"`
	OrgID      uuid.UUID  `json:"org_id"`
	NodeID     uuid.UUID  `json:"node_id"`
	MachineID  string     `json:"machine_id"`
	Name       string     `json:"name"`
	State      string     `json:"state"`
	ApproverID *uuid.UUID `json:"approver_id,omitempty"`
	CreatedTS  time.Time  `json:"created_ts"`
	ExpiresTS  time.Time  `json:"expires_ts"`
}

// TrustChallenge is the WebAuthn challenge of a pairing: SHA-256 of the
// netstrings TrustTag, pairing id and node id (lowercase UUID text).
// Clients compute it themselves and never sign a challenge of the server.
func TrustChallenge(pairingID, nodeID uuid.UUID) [32]byte {
	var e digest.Encoder
	e.String(TrustTag)
	e.String(pairingID.String())
	e.String(nodeID.String())
	return e.Sum()
}

// state gives the state of the pairing at now.
func (p Pairing) state(now time.Time) string {
	if (p.State == PairingWaiting || p.State == PairingReady) && !now.Before(p.ExpiresTS) {
		return PairingExpired
	}
	return p.State
}

// Wire gives the pairing as the apps see it.
func (p Pairing) Wire(hostName string, now time.Time) wire.CleanupPairing {
	return wire.CleanupPairing{
		ID: p.ID, Code: p.Code, NodeID: p.NodeID, HostName: hostName, Name: p.Name, MachineID: p.MachineID,
		State: p.state(now), ExpiresTS: p.ExpiresTS.UTC().Truncate(time.Second),
	}
}

// codeTries counts the wrong codes of each org.
type codeTries struct {
	mu sync.Mutex
	m  map[uuid.UUID]tries
}

type tries struct {
	n     int
	until time.Time
}

func (c *codeTries) locked(orgID uuid.UUID, now time.Time) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return now.Before(c.m[orgID].until)
}

// wrong counts a wrong code and tells if the org is locked now.
func (c *codeTries) wrong(orgID uuid.UUID, now time.Time) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.m == nil {
		c.m = map[uuid.UUID]tries{}
	}
	t := c.m[orgID]
	t.n++
	if t.n >= MaxCodeTries {
		c.m[orgID] = tries{until: now.Add(CodeLock)}
		return true
	}
	c.m[orgID] = t
	return false
}

func newCode() string {
	b := make([]byte, codeLen)
	for i := range b {
		n, _ := rand.Int(rand.Reader, big.NewInt(int64(len(codeChars))))
		b[i] = codeChars[n.Int64()]
	}
	return string(b)
}

// StartPairing opens a pairing for the node of a sampler token. It
// expires the open pairings of the node. Errors: ErrPlan, ErrNoRP,
// ErrMachine, ErrBadInput.
func (o *Orders) StartPairing(ctx context.Context, orgID, nodeID uuid.UUID, in schema.CleanupTrustStart) (Pairing, error) {
	if err := o.ready(ctx, orgID); err != nil {
		return Pairing{}, err
	}
	name, err := cleanName(in.Name)
	if err != nil {
		return Pairing{}, err
	}
	node, err := o.nodes.GetNode(ctx, orgID, nodeID)
	if err != nil {
		return Pairing{}, err
	}
	if node.MachineID == "" || in.MachineID != node.MachineID {
		return Pairing{}, ErrMachine
	}
	now := o.now()
	p := Pairing{
		ID: uuid.New(), OrgID: orgID, NodeID: nodeID, MachineID: node.MachineID, Name: name,
		State: PairingWaiting, CreatedTS: now, ExpiresTS: now.Add(PairingTTL),
	}
	err = o.store.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketPairings)
		list, err := all[Pairing](b)
		if err != nil {
			return err
		}
		used := map[string]bool{}
		for _, q := range list {
			switch {
			case q.NodeID == nodeID && q.state(now) == PairingWaiting:
				q.State = PairingExpired
				if err := putJSON(b, q.ID, q); err != nil {
					return err
				}
			case q.OrgID == orgID && q.state(now) == PairingWaiting:
				used[q.Code] = true
			case now.Sub(q.ExpiresTS) > 24*time.Hour:
				if err := b.Delete(q.ID[:]); err != nil {
					return err
				}
			}
		}
		for p.Code = newCode(); used[p.Code]; p.Code = newCode() {
		}
		return putJSON(b, p.ID, p)
	})
	return p, err
}

// PairingByCode gives the waiting pairing of the org with the code. A
// wrong code counts as a try; MaxCodeTries wrong codes expire the open
// pairings of the org and lock the codes for CodeLock. Errors:
// store.ErrNotFound, ErrTries.
func (o *Orders) PairingByCode(ctx context.Context, orgID uuid.UUID, code string) (Pairing, error) {
	if err := o.ready(ctx, orgID); err != nil {
		return Pairing{}, err
	}
	now := o.now()
	if o.tries.locked(orgID, now) {
		return Pairing{}, ErrTries
	}
	code = strings.ToUpper(strings.TrimSpace(code))
	var out Pairing
	err := o.store.db.View(func(tx *bolt.Tx) error {
		list, err := all[Pairing](tx.Bucket(bucketPairings))
		if err != nil {
			return err
		}
		for _, p := range list {
			if p.OrgID == orgID && p.Code == code && p.state(now) == PairingWaiting {
				out = p
				return nil
			}
		}
		return store.ErrNotFound
	})
	if err == store.ErrNotFound && o.tries.wrong(orgID, now) {
		if xerr := o.expirePairings(orgID, now); xerr != nil {
			return Pairing{}, xerr
		}
		return Pairing{}, ErrTries
	}
	return out, err
}

func (o *Orders) expirePairings(orgID uuid.UUID, now time.Time) error {
	return o.store.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketPairings)
		list, err := all[Pairing](b)
		if err != nil {
			return err
		}
		for _, p := range list {
			if p.OrgID == orgID && p.state(now) == PairingWaiting {
				p.State = PairingExpired
				if err := putJSON(b, p.ID, p); err != nil {
					return err
				}
			}
		}
		return nil
	})
}

// PairingOptions gives the assertion options of the pairing: the
// challenge is TrustChallenge, and only the approver passkeys of the
// user are allowed. Errors: the errors of PairingByCode, ErrNoKeys.
func (o *Orders) PairingOptions(ctx context.Context, orgID, userID uuid.UUID, code string) (wire.PasskeyRequestOptions, error) {
	p, err := o.PairingByCode(ctx, orgID, code)
	if err != nil {
		return wire.PasskeyRequestOptions{}, err
	}
	keys, err := o.store.ListApprovers(ctx, orgID, userID)
	if err != nil {
		return wire.PasskeyRequestOptions{}, err
	}
	if len(keys) == 0 {
		return wire.PasskeyRequestOptions{}, ErrNoKeys
	}
	ch := TrustChallenge(p.ID, p.NodeID)
	return o.requestOptions(ch, keys), nil
}

// CompletePairing checks that the user holds the approver passkey (an
// assertion over TrustChallenge) and sets the pairing ready. Errors: the
// errors of PairingByCode, cleanup.ErrUnknownKey and the errors of
// cleanup.VerifyAssertion.
func (o *Orders) CompletePairing(ctx context.Context, orgID, userID uuid.UUID, code string, a schema.CleanupApproval) (Pairing, Approver, error) {
	p, err := o.PairingByCode(ctx, orgID, code)
	if err != nil {
		return Pairing{}, Approver{}, err
	}
	ap, err := o.approverOf(ctx, orgID, userID, a.CredentialID)
	if err != nil {
		return Pairing{}, Approver{}, err
	}
	key, err := ap.Key(o.cfg.Origins)
	if err != nil {
		return Pairing{}, Approver{}, err
	}
	ch := TrustChallenge(p.ID, p.NodeID)
	if err := digest.VerifyAssertion(key, ch[:], a); err != nil {
		return Pairing{}, Approver{}, err
	}
	now := o.now()
	err = o.store.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketPairings)
		var cur Pairing
		if err := getJSON(b, p.ID, &cur); err != nil {
			return err
		}
		if cur.state(now) != PairingWaiting {
			return ErrExpired
		}
		cur.State, cur.ApproverID = PairingReady, &ap.ID
		p = cur
		return putJSON(b, cur.ID, cur)
	})
	if err != nil {
		return Pairing{}, Approver{}, err
	}
	_ = o.store.touchApprover(ap.ID, now)
	return p, ap, nil
}

// PollPairing is the sampler side. It gives the key once, when the
// pairing is ready, and then sets the pairing used. A pairing of another
// node gives store.ErrNotFound.
func (o *Orders) PollPairing(ctx context.Context, orgID, nodeID, pairingID uuid.UUID) (schema.CleanupTrustPoll, error) {
	now := o.now()
	var out schema.CleanupTrustPoll
	err := o.store.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketPairings)
		var p Pairing
		if err := getJSON(b, pairingID, &p); err != nil {
			return err
		}
		if p.OrgID != orgID || p.NodeID != nodeID {
			return store.ErrNotFound
		}
		switch p.state(now) {
		case PairingWaiting:
			out.State = schema.TrustWaiting
			return nil
		case PairingReady:
		default:
			out.State = schema.TrustExpired
			return nil
		}
		var ap Approver
		if err := getJSON(tx.Bucket(bucketApprovers), *p.ApproverID, &ap); err != nil {
			out.State = schema.TrustExpired
			return nil
		}
		out = schema.CleanupTrustPoll{State: schema.TrustReady, Key: &schema.CleanupTrustKey{
			Name: ap.Name, User: ap.UserEmail, CredentialID: b64url(ap.CredentialID),
			PublicKey: base64.StdEncoding.EncodeToString(ap.PublicKey), RPID: ap.RPID,
			Origins: append([]string(nil), o.cfg.Origins...), NodeID: p.NodeID.String(),
		}}
		p.State = PairingUsed
		return putJSON(b, p.ID, p)
	})
	return out, err
}

// requestOptions gives assertion options over the challenge for the keys.
func (o *Orders) requestOptions(ch [32]byte, keys []Approver) wire.PasskeyRequestOptions {
	allow := make([]string, 0, len(keys))
	for _, k := range keys {
		allow = append(allow, b64url(k.CredentialID))
	}
	return wire.PasskeyRequestOptions{
		Challenge: b64url(ch[:]), RPID: o.cfg.RPID, AllowCredentials: allow,
		UserVerification: "required", Timeout: passkeyTimeout,
	}
}
