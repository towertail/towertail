package cleanup

import (
	"bytes"
	"context"
	"encoding/base64"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	bolt "go.etcd.io/bbolt"

	digest "github.com/towertail/sampler/pkg/cleanup"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// MaxNameLen is the limit of an approver or pairing name, in bytes.
const MaxNameLen = 64

// Approver is a passkey that can approve cleanup orders. Approver keys
// are not sign-in passkeys: they have their own WebAuthn user handle, and
// no sign-in flow uses them.
type Approver struct {
	ID     uuid.UUID `json:"id"`
	OrgID  uuid.UUID `json:"org_id"`
	UserID uuid.UUID `json:"user_id"`
	Name   string    `json:"name"`
	// UserEmail is shown in the trust prompt of the host. It is plain text.
	UserEmail    string     `json:"user_email,omitempty"`
	CredentialID []byte     `json:"credential_id"`
	PublicKey    []byte     `json:"public_key"`
	Fingerprint  string     `json:"fingerprint"`
	RPID         string     `json:"rp_id"`
	CreatedTS    time.Time  `json:"created_ts"`
	LastUsedTS   *time.Time `json:"last_used_ts,omitempty"`
}

// Key gives the key that verifies the assertions of the approver.
func (a Approver) Key(origins []string) (digest.Key, error) {
	return digest.ParseKey(a.Name, a.CredentialID, a.PublicKey, a.RPID, origins)
}

// Wire gives the approver as the apps see it.
func (a Approver) Wire() wire.ApproverOut {
	return wire.ApproverOut{
		ID: a.ID, Name: a.Name, CredentialID: b64url(a.CredentialID), PublicKey: base64.StdEncoding.EncodeToString(a.PublicKey),
		Fingerprint: a.Fingerprint, RPID: a.RPID, CreatedTS: a.CreatedTS.UTC().Truncate(time.Second), LastUsedTS: a.LastUsedTS,
	}
}

// PutApprover keeps the approver. A credential id that another approver of
// the org has gives ErrBadInput.
func (s *Store) PutApprover(_ context.Context, a Approver) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketApprovers)
		list, err := all[Approver](b)
		if err != nil {
			return err
		}
		for _, o := range list {
			if o.ID != a.ID && o.OrgID == a.OrgID && bytes.Equal(o.CredentialID, a.CredentialID) {
				return badInput("the passkey is registered already")
			}
		}
		return putJSON(b, a.ID, a)
	})
}

// ListApprovers gives the approvers of the user, the oldest first.
func (s *Store) ListApprovers(_ context.Context, orgID, userID uuid.UUID) ([]Approver, error) {
	out := []Approver{}
	err := s.db.View(func(tx *bolt.Tx) error {
		list, err := all[Approver](tx.Bucket(bucketApprovers))
		for _, a := range list {
			if a.OrgID == orgID && a.UserID == userID {
				out = append(out, a)
			}
		}
		return err
	})
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedTS.Before(out[j].CreatedTS) })
	return out, err
}

// ApproverByCredential gives the approver of the org with the credential
// id, or store.ErrNotFound.
func (s *Store) ApproverByCredential(_ context.Context, orgID uuid.UUID, credID []byte) (Approver, error) {
	var out Approver
	err := s.db.View(func(tx *bolt.Tx) error {
		list, err := all[Approver](tx.Bucket(bucketApprovers))
		if err != nil {
			return err
		}
		for _, a := range list {
			if a.OrgID == orgID && bytes.Equal(a.CredentialID, credID) {
				out = a
				return nil
			}
		}
		return store.ErrNotFound
	})
	return out, err
}

// DeleteApprover removes an approver of the user, or gives store.ErrNotFound.
func (s *Store) DeleteApprover(_ context.Context, orgID, userID, id uuid.UUID) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketApprovers)
		var a Approver
		if err := getJSON(b, id, &a); err != nil {
			return err
		}
		if a.OrgID != orgID || a.UserID != userID {
			return store.ErrNotFound
		}
		return b.Delete(id[:])
	})
}

// touchApprover sets the last use of the approver.
func (s *Store) touchApprover(id uuid.UUID, now time.Time) error {
	return s.db.Update(func(tx *bolt.Tx) error {
		b := tx.Bucket(bucketApprovers)
		var a Approver
		if err := getJSON(b, id, &a); err != nil {
			return err
		}
		a.LastUsedTS = &now
		return putJSON(b, id, a)
	})
}

// PlainText tells if s is valid UTF-8 with no control characters: no C0,
// DEL, C1 and no bidi controls. The sampler refuses such text in its trust
// prompt, so the server refuses it first.
func PlainText(s string) bool {
	if !utf8.ValidString(s) {
		return false
	}
	return strings.IndexFunc(s, func(r rune) bool {
		switch {
		case r < 0x20, r == 0x7f, r >= 0x80 && r <= 0x9f:
			return true
		case r == 0x200e, r == 0x200f, r >= 0x202a && r <= 0x202e, r >= 0x2066 && r <= 0x2069:
			return true
		}
		return false
	}) < 0
}

// cleanName trims the name and checks it: not empty, MaxNameLen bytes
// at most, and plain text.
func cleanName(name string) (string, error) {
	name = strings.TrimSpace(name)
	switch {
	case name == "":
		return "", badInput("the name is empty")
	case len(name) > MaxNameLen:
		return "", badInput("the name is longer than 64 bytes")
	case !PlainText(name):
		return "", badInput("the name has control characters")
	}
	return name, nil
}

func b64url(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

func unb64url(s string) ([]byte, error) { return base64.RawURLEncoding.Strict().DecodeString(s) }
