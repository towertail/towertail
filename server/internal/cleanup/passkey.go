package cleanup

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"slices"
	"sync"
	"time"

	"github.com/google/uuid"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/wire"
)

// ChallengeTTL is the life of a registration challenge.
const ChallengeTTL = 5 * time.Minute

// passkeyTimeout is the WebAuthn timeout of the options, in milliseconds.
const passkeyTimeout = 120000

// approverHandleTag makes the WebAuthn user handle of approver passkeys.
// It is not the handle of a sign-in passkey, so a new approver passkey
// never replaces a sign-in passkey on the authenticator.
const approverHandleTag = "towertail-cleanup-approver-v1"

// Challenges holds one-use registration challenges in memory.
type Challenges struct {
	mu sync.Mutex
	m  map[string]challenge
}

type challenge struct {
	b       []byte
	expires time.Time
}

func challengeKey(purpose string, userID uuid.UUID) string { return purpose + "/" + userID.String() }

// New makes a random challenge for the purpose and the user. It replaces
// the open challenge of the same purpose and user.
func (c *Challenges) New(purpose string, userID uuid.UUID, now time.Time, ttl time.Duration) []byte {
	b := make([]byte, 32)
	_, _ = rand.Read(b)
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.m == nil {
		c.m = map[string]challenge{}
	}
	for k, v := range c.m {
		if now.After(v.expires) {
			delete(c.m, k)
		}
	}
	c.m[challengeKey(purpose, userID)] = challenge{b: b, expires: now.Add(ttl)}
	return b
}

// Take removes the challenge of the purpose and the user, and tells if it
// was b and not expired.
func (c *Challenges) Take(purpose string, userID uuid.UUID, b []byte, now time.Time) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	k := challengeKey(purpose, userID)
	v, ok := c.m[k]
	delete(c.m, k)
	return ok && now.Before(v.expires) && bytes.Equal(v.b, b)
}

// approverHandle is the WebAuthn user handle of the approver passkeys of a user.
func approverHandle(userID uuid.UUID) []byte {
	sum := sha256.Sum256(append([]byte(approverHandleTag), userID[:]...))
	return sum[:16]
}

// RegistrationOptions gives the options of a new approver passkey of the
// user. Errors: ErrNoRP, ErrPlan.
func (o *Orders) RegistrationOptions(ctx context.Context, orgID, userID uuid.UUID, email string) (wire.PasskeyCreationOptions, error) {
	if err := o.ready(ctx, orgID); err != nil {
		return wire.PasskeyCreationOptions{}, err
	}
	keys, err := o.store.ListApprovers(ctx, orgID, userID)
	if err != nil {
		return wire.PasskeyCreationOptions{}, err
	}
	exclude := make([]string, 0, len(keys))
	for _, k := range keys {
		exclude = append(exclude, b64url(k.CredentialID))
	}
	name := "cleanup approver"
	if email != "" && PlainText(email) {
		name = email + " (cleanup approver)"
	}
	ch := o.ch.New("register", userID, o.now(), ChallengeTTL)
	return wire.PasskeyCreationOptions{
		Challenge: b64url(ch), RPID: o.cfg.RPID, RPName: "Towertail cleanup",
		UserID: b64url(approverHandle(userID)), UserName: name, UserDisplayName: name,
		ExcludeCredentials: exclude, PubKeyAlg: -7, UserVerification: "required", ResidentKey: "required",
		Timeout: passkeyTimeout,
	}, nil
}

// createData is the part of the clientDataJSON of a registration that
// the server reads.
type createData struct {
	Type        string `json:"type"`
	Challenge   string `json:"challenge"`
	Origin      string `json:"origin"`
	CrossOrigin bool   `json:"crossOrigin"`
}

// Register checks a new approver passkey and keeps it. It does not check
// attestation: the pin on the host, after a person compares the
// fingerprint, is the trust step. Errors: ErrNoRP, ErrPlan, ErrBadInput,
// ErrChallenge, ErrOrigin, cleanup.ErrClientData, cleanup.ErrKeyType.
func (o *Orders) Register(ctx context.Context, orgID, userID uuid.UUID, email string, in wire.ApproverRegistration) (Approver, error) {
	if err := o.ready(ctx, orgID); err != nil {
		return Approver{}, err
	}
	name, err := cleanName(in.Name)
	if err != nil {
		return Approver{}, err
	}
	credID, err1 := unb64url(in.CredentialID)
	spki, err2 := unb64url(in.PublicKey)
	cdJSON, err3 := unb64url(in.ClientDataJSON)
	if err1 != nil || err2 != nil || err3 != nil {
		return Approver{}, badInput("a value is not base64url with no padding")
	}
	if len(credID) < 16 || len(credID) > 1023 {
		return Approver{}, badInput("the credential id must have 16 to 1023 bytes")
	}
	var cd createData
	if err := json.Unmarshal(cdJSON, &cd); err != nil || cd.Type != "webauthn.create" {
		return Approver{}, digest.ErrClientData
	}
	ch, err := unb64url(cd.Challenge)
	if err != nil || !o.ch.Take("register", userID, ch, o.now()) {
		return Approver{}, ErrChallenge
	}
	if cd.CrossOrigin || !slices.Contains(o.cfg.Origins, cd.Origin) {
		return Approver{}, ErrOrigin
	}
	key, err := digest.ParseKey(name, credID, spki, o.cfg.RPID, o.cfg.Origins)
	if err != nil {
		return Approver{}, err
	}
	if !PlainText(email) {
		email = ""
	}
	a := Approver{
		ID: uuid.New(), OrgID: orgID, UserID: userID, Name: name, UserEmail: email,
		CredentialID: credID, PublicKey: spki, Fingerprint: key.Fingerprint, RPID: o.cfg.RPID, CreatedTS: o.now(),
	}
	if err := o.store.PutApprover(ctx, a); err != nil {
		return Approver{}, err
	}
	return a, nil
}

// Approvers gives the approver passkeys of the user.
func (o *Orders) Approvers(ctx context.Context, orgID, userID uuid.UUID) ([]Approver, error) {
	return o.store.ListApprovers(ctx, orgID, userID)
}

// DeleteApprover removes an approver passkey of the user. A host that
// pinned the key keeps it until `cleanup untrust`.
func (o *Orders) DeleteApprover(ctx context.Context, orgID, userID, id uuid.UUID) error {
	return o.store.DeleteApprover(ctx, orgID, userID, id)
}

// approverOf gives the approver of the user with the credential id of the
// assertion. Errors: cleanup.ErrUnknownKey, cleanup.ErrClientData.
func (o *Orders) approverOf(ctx context.Context, orgID, userID uuid.UUID, credentialID string) (Approver, error) {
	credID, err := unb64url(credentialID)
	if err != nil {
		return Approver{}, fmt.Errorf("%w: credential id", digest.ErrClientData)
	}
	a, err := o.store.ApproverByCredential(ctx, orgID, credID)
	if err != nil || a.UserID != userID {
		return Approver{}, digest.ErrUnknownKey
	}
	return a, nil
}
