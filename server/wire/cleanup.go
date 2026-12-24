package wire

import (
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"
)

// CleanupPlan is a disk cleanup plan as the apps see it (docs/wire.md
// §3.5). A plan deletes nothing. A draft has the state draft and no id,
// created_ts or expires_ts.
type CleanupPlan struct {
	ID     uuid.UUID `json:"id,omitzero"`
	NodeID uuid.UUID `json:"node_id"`
	JobID  uuid.UUID `json:"job_id"`
	// State is draft, pending, ordered, done, dismissed or expired.
	State string `json:"state"`
	// Source is user, ai or rules. Empty for a draft.
	Source      string            `json:"source,omitempty"`
	RequestedBy *uuid.UUID        `json:"requested_by,omitempty"`
	Client      string            `json:"client,omitempty"`
	Note        string            `json:"note,omitempty"`
	Digest      string            `json:"digest"`
	TotalBytes  int64             `json:"total_bytes"`
	Items       []CleanupPlanItem `json:"items"`
	Skipped     []CleanupPlanSkip `json:"skipped"`
	// ScanFinishedTS is the finish time of the scan job.
	ScanFinishedTS time.Time  `json:"scan_finished_ts"`
	CreatedTS      time.Time  `json:"created_ts,omitzero"`
	ExpiresTS      time.Time  `json:"expires_ts,omitzero"`
	UpdatedTS      time.Time  `json:"updated_ts,omitzero"`
	DismissedBy    *uuid.UUID `json:"dismissed_by,omitempty"`
	OrderID        *uuid.UUID `json:"order_id,omitempty"`
}

// CleanupPlanItem is one row of a plan. The digest covers id, action,
// path, glob, bytes, fp and params. Blocked is a reason; a blocked item
// cannot go into an order.
type CleanupPlanItem struct {
	ID      string             `json:"id"`
	RecID   string             `json:"rec_id"`
	Label   string             `json:"label"`
	Group   string             `json:"group"`
	Kind    string             `json:"kind,omitempty"`
	Regen   string             `json:"regen,omitempty"`
	Action  string             `json:"action"`
	Path    string             `json:"path"`
	Glob    string             `json:"glob,omitempty"`
	Bytes   int64              `json:"bytes"`
	FP      schema.Fingerprint `json:"fp"`
	Params  map[string]int64   `json:"params,omitempty"`
	Blocked string             `json:"blocked,omitempty"`
}

// CleanupPlanSkip is a rec that the plan leaves out. Reason is elevated
// (needs root: copy the command), no_items (older sampler or a tool rec
// with no size), review (a review rec that was not chosen),
// not_selected or bad_item.
type CleanupPlanSkip struct {
	RecID  string `json:"rec_id"`
	Label  string `json:"label"`
	Path   string `json:"path"`
	Bytes  int64  `json:"bytes"`
	Reason string `json:"reason"`
}

// CleanupDraftRequest is the body of POST /v1/nodes/{id}/cleanup-plans/draft.
// No job_id takes the newest finished full scan.
type CleanupDraftRequest struct {
	JobID   *uuid.UUID `json:"job_id,omitempty"`
	RecIDs  []string   `json:"rec_ids,omitempty"`
	ItemIDs []string   `json:"item_ids,omitempty"`
	Review  bool       `json:"review,omitempty"`
}

// CleanupPlanRequest is the body of POST /v1/nodes/{id}/cleanup-plans. A
// digest that is not empty must match the digest of a new build, else 409.
type CleanupPlanRequest struct {
	CleanupDraftRequest
	Digest string `json:"digest,omitempty"`
	Note   string `json:"note,omitempty"`
	// Client is web, mac or windows. Other values give api.
	Client string `json:"client,omitempty"`
}

// CleanupPlanReply is the reply of POST /v1/nodes/{id}/cleanup-plans.
// Same is true when a pending plan with the same digest was there already.
type CleanupPlanReply struct {
	Plan CleanupPlan `json:"plan"`
	Same bool        `json:"same"`
}

// CleanupPlanList is the body of GET /v1/nodes/{id}/cleanup-plans.
type CleanupPlanList struct {
	Plans []CleanupPlan `json:"plans"`
}

// CleanupOrder is a signed cleanup order as the apps see it (docs/wire.md
// §3.6). Order is the exact object that the approvers sign: a client
// computes OrderHash of it, and signs only when that hash is the
// challenge of the options and the items are the items on the screen.
type CleanupOrder struct {
	ID     uuid.UUID `json:"id"`
	NodeID uuid.UUID `json:"node_id"`
	PlanID uuid.UUID `json:"plan_id"`
	// State is awaiting_signature, approved, done, refused or expired.
	State string `json:"state"`
	// Reason tells why the server set the state, for example "the host
	// did not answer".
	Reason     string            `json:"reason,omitempty"`
	Items      []CleanupPlanItem `json:"items"`
	TotalBytes int64             `json:"total_bytes"`
	// Hash is the lowercase hex of OrderHash(order).
	Hash      string    `json:"hash"`
	Nonce     string    `json:"nonce"`
	IssuedTS  time.Time `json:"issued_ts"`
	ExpiresTS time.Time `json:"expires_ts"`
	CreatedBy uuid.UUID `json:"created_by"`
	// Required is the number of approvers that the order needs.
	Required  int                   `json:"required"`
	Approvals []CleanupApprovalOut  `json:"approvals"`
	Report    *schema.CleanupReport `json:"report,omitempty"`
	Order     schema.CleanupOrder   `json:"order"`
}

// CleanupApprovalOut is one approval of an order.
type CleanupApprovalOut struct {
	UserID      uuid.UUID `json:"user_id"`
	Name        string    `json:"name"`
	Fingerprint string    `json:"fingerprint"`
	TS          time.Time `json:"ts"`
}

// CleanupOrderRequest is the body of POST /v1/cleanup-plans/{plan}/orders.
type CleanupOrderRequest struct {
	ItemIDs []string `json:"item_ids"`
}

// CleanupOrderReply is the reply of POST /v1/cleanup-plans/{plan}/orders.
// Options.Challenge is the base64url of OrderHash(order.order).
type CleanupOrderReply struct {
	Order   CleanupOrder          `json:"order"`
	Options PasskeyRequestOptions `json:"options"`
}

// PasskeyCreationOptions are the options of navigator.credentials.create
// for an approver passkey. Byte values are base64url with no padding.
// The algorithm is ES256 (-7) only. User verification and a resident key
// are required.
type PasskeyCreationOptions struct {
	Challenge          string   `json:"challenge"`
	RPID               string   `json:"rp_id"`
	RPName             string   `json:"rp_name"`
	UserID             string   `json:"user_id"`
	UserName           string   `json:"user_name"`
	UserDisplayName    string   `json:"user_display_name"`
	ExcludeCredentials []string `json:"exclude_credentials"`
	PubKeyAlg          int      `json:"pub_key_alg"`
	UserVerification   string   `json:"user_verification"`
	ResidentKey        string   `json:"resident_key"`
	// Timeout is in milliseconds.
	Timeout int `json:"timeout"`
}

// PasskeyRequestOptions are the options of navigator.credentials.get.
// AllowCredentials holds approver passkeys only, never sign-in passkeys.
type PasskeyRequestOptions struct {
	Challenge        string   `json:"challenge"`
	RPID             string   `json:"rp_id"`
	AllowCredentials []string `json:"allow_credentials"`
	UserVerification string   `json:"user_verification"`
	// Timeout is in milliseconds.
	Timeout int `json:"timeout"`
}

// ApproverRegistration is the body of POST /v1/cleanup/approvers. Byte
// values are base64url with no padding. PublicKey is the SPKI DER of
// response.getPublicKey().
type ApproverRegistration struct {
	Name           string `json:"name"`
	CredentialID   string `json:"credential_id"`
	PublicKey      string `json:"public_key"`
	ClientDataJSON string `json:"client_data_json"`
}

// ApproverOut is an approver passkey of the user.
type ApproverOut struct {
	ID           uuid.UUID `json:"id"`
	Name         string    `json:"name"`
	CredentialID string    `json:"credential_id"`
	// PublicKey is the base64 (standard) of the SPKI DER.
	PublicKey   string     `json:"public_key"`
	Fingerprint string     `json:"fingerprint"`
	RPID        string     `json:"rp_id"`
	CreatedTS   time.Time  `json:"created_ts"`
	LastUsedTS  *time.Time `json:"last_used_ts,omitempty"`
}

// ApproverList is the body of GET /v1/cleanup/approvers.
type ApproverList struct {
	Approvers []ApproverOut `json:"approvers"`
}

// CleanupPairing is a trust pairing that `towertail-sampler cleanup trust`
// opened. The client computes the challenge of the pairing itself:
// SHA-256 of the netstrings "towertail-cleanup-trust-v1", id, node_id.
type CleanupPairing struct {
	ID     uuid.UUID `json:"id"`
	Code   string    `json:"code"`
	NodeID uuid.UUID `json:"node_id"`
	// HostName is the display name of the node.
	HostName string `json:"host_name"`
	// Name is the name that the sampler sent.
	Name      string `json:"name"`
	MachineID string `json:"machine_id"`
	// State is waiting, ready, used or expired.
	State     string    `json:"state"`
	ExpiresTS time.Time `json:"expires_ts"`
}

// CleanupPairingReply is the reply of POST /v1/cleanup/pairings/{code}.
// The person compares Approver.Fingerprint with the terminal of the host.
type CleanupPairingReply struct {
	Pairing  CleanupPairing `json:"pairing"`
	Approver ApproverOut    `json:"approver"`
}

// CleanupPolicy is the body of GET /v1/nodes/{id}/cleanup-policy.
// Reported is false when the sampler of the node sent no policy.
type CleanupPolicy struct {
	Reported     bool                        `json:"reported"`
	AllowCleanup bool                        `json:"allow_cleanup"`
	Policy       *schema.CleanupPolicyReport `json:"policy,omitempty"`
	UpdatedTS    *time.Time                  `json:"updated_ts,omitempty"`
}

// StopOrder is a signed stop as the apps see it. Order is the exact
// object that the admin signs: a client computes StopHash of it, and
// signs only when that hash is the challenge of the options.
type StopOrder struct {
	ID     uuid.UUID `json:"id"`
	NodeID uuid.UUID `json:"node_id"`
	// State is awaiting_signature, approved, done, refused, failed or
	// expired.
	State string `json:"state"`
	// Reason tells why the server set the state.
	Reason     string             `json:"reason,omitempty"`
	Order      schema.StopOrder   `json:"order"`
	ApprovedBy *uuid.UUID         `json:"approved_by,omitempty"`
	Report     *schema.StopReport `json:"report,omitempty"`
	CreatedTS  time.Time          `json:"created_ts"`
	UpdatedTS  time.Time          `json:"updated_ts"`
}

// StopOrderRequest is the body of POST /v1/nodes/{id}/stop-orders.
type StopOrderRequest struct {
	PID     int32  `json:"pid"`
	StartTS string `json:"start_ts"`
	Tree    bool   `json:"tree"`
}

// StopOrderReply is the reply of POST /v1/nodes/{id}/stop-orders.
// Options.Challenge is the base64url of StopHash(order.order).
type StopOrderReply struct {
	Order   StopOrder             `json:"order"`
	Options PasskeyRequestOptions `json:"options"`
}
