// Package wire contains the REST and WebSocket message shapes shared
// by the server and its clients (Mac app RemoteBackend, sampler).
// Types here are authoritative; clients must match these exactly.
//
// Metric shapes (Sample, Disk, Net, …) and push protocol shapes (join,
// ingest replies, control messages) come from
// github.com/towertail/sampler/pkg/schema so the wire contract has one source of truth.
// The sampler emits schema.Sample on stdout/push; the server decodes
// the same struct here. Types below that aren't re-exports are
// server-only (API envelopes, WebSocket framing, auth/enroll).
package wire

import (
	"encoding/json"
	"time"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"
)

// --- Metric shapes re-exported from schema ---

type (
	Disk   = schema.DiskSample
	DiskIO = schema.DiskIOInfo
	Net    = schema.NetInfo
	Procs  = schema.ProcList
)

// --- Push protocol shapes re-exported from schema ---

type (
	JoinRequest              = schema.JoinRequest
	EnrollResponse           = schema.EnrollResponse
	IngestResponse           = schema.IngestResponse
	IngestPlanFull           = schema.IngestPlanFull
	IngestGone               = schema.IngestGone
	ControlNextResponse      = schema.ControlNextResponse
	KillProcessPayload       = schema.KillProcessPayload
	DiskScanProgressResponse = schema.DiskScanProgressResponse
)

// DiskScanPayload is the payload of a disk_scan control message. It is
// schema.DiskScanPayload of sampler v1.11.0. Make it an alias again when
// go.mod requires that version.
type DiskScanPayload struct {
	JobID    string `json:"job_id"`
	Root     string `json:"root"`
	MaxDepth int    `json:"max_depth,omitempty"`
	MinBytes int64  `json:"min_bytes,omitempty"`
	// MinFrac is nil for the scan default. A refresh sends 0.
	MinFrac *float64 `json:"min_frac,omitempty"`
	// Mode is DiskScanModeFull or DiskScanModeIncremental. Empty is full.
	Mode string `json:"mode,omitempty"`
	// Index tells the sampler to read and write its size index.
	Index bool `json:"index,omitempty"`
}

// Modes of a disk scan.
const (
	DiskScanModeFull        = "full"
	DiskScanModeIncremental = "incremental"
)

// DiskScanIncremental holds the facts of an incremental scan. It is
// schema.ScanIncremental of sampler v1.11.0.
type DiskScanIncremental struct {
	// BaseTS is the time of the walk that made the index. It is empty
	// when there was no usable index.
	BaseTS       string `json:"base_ts"`
	Source       string `json:"source"`
	DirsChecked  int64  `json:"dirs_checked"`
	DirsRead     int64  `json:"dirs_read"`
	FilesChecked int64  `json:"files_checked"`
	// Fallback is the reason for a full walk. Empty when the incremental
	// scan ran.
	Fallback string `json:"fallback,omitempty"`
}

// --- Agent shapes re-exported from schema ---

type (
	AgentList          = schema.AgentList
	AgentItem          = schema.AgentItem
	AgentSession       = schema.AgentSession
	AgentDriver        = schema.AgentDriver
	AgentIdle          = schema.AgentIdle
	AgentIdleItem      = schema.AgentIdleItem
	AgentTop           = schema.AgentTop
	AgentDetailPayload = schema.AgentDetailPayload
	AgentDetail        = schema.AgentDetail
)

const (
	GoneHostRemoved    = schema.GoneHostRemoved
	GoneAccountDeleted = schema.GoneAccountDeleted
	GoneCloudOff       = schema.GoneCloudOff
)

// Sample wraps schema.Sample so that the server can add methods to it. The
// JSON shape on the wire is the same as schema.Sample.
type Sample struct {
	schema.Sample
	// AgentOver is set by the ingest from the alerter. It is not on the wire.
	AgentOver []AgentOver `json:"-"`
}

// --- Server-only types ---

// Tint is the threshold state of one metric.
type Tint string

const (
	TintOK       Tint = "ok"
	TintWarn     Tint = "warn"
	TintCritical Tint = "critical"
)

// Event is a BackendEvent equivalent.
type Event struct {
	ID uuid.UUID `json:"id"`
	// AlertID is the id of the incident. It is the same for each event from
	// the change out of ok to the change back to ok.
	AlertID uuid.UUID `json:"alertId"`
	TS      time.Time `json:"ts"`
	Kind    string    `json:"kind"`
	NodeID  uuid.UUID `json:"nodeId"`
	Metric  string    `json:"metric,omitempty"`
	Tint    string    `json:"tint,omitempty"`
	// Notify is true when the server sends a notification for the event.
	Notify bool   `json:"notify,omitempty"`
	Title  string `json:"title,omitempty"`
	Text   string `json:"text,omitempty"`
}

// WSMessage is a tagged envelope for WebSocket frames. The frame types
// hello, summary, detail and lease are for lease mode (docs/wire.md §4).
type WSMessage struct {
	Type    string          `json:"type"`
	NodeID  *uuid.UUID      `json:"nodeId,omitempty"`
	Sample  json.RawMessage `json:"sample,omitempty"`
	Event   *Event          `json:"event,omitempty"`
	Node    json.RawMessage `json:"node,omitempty"`
	Nodes   json.RawMessage `json:"nodes,omitempty"`
	Setting json.RawMessage `json:"settings,omitempty"`
	Job     *DiskScanJob    `json:"job,omitempty"`
	Hello   *StreamHello    `json:"hello,omitempty"`
	Summary *LiveSummary    `json:"summary,omitempty"`
	Tab     DetailTab       `json:"tab,omitempty"`
	Detail  json.RawMessage `json:"detail,omitempty"`
	Lease   *LeaseNotice    `json:"lease,omitempty"`
	Alert   *Alert          `json:"alert,omitempty"`
	// AgentJob is the job of an agent_detail_updated frame.
	AgentJob *AgentDetailJob `json:"agentJob,omitempty"`
}

// ClientMessage is sent client → server: subscribe (legacy mode), view
// (lease mode) and ping.
type ClientMessage struct {
	Type    string      `json:"type"`
	NodeIDs []uuid.UUID `json:"node_ids,omitempty"`
	Hosts   []uuid.UUID `json:"hosts,omitempty"`
	Detail  *ViewDetail `json:"detail,omitempty"`
	// TTL is the lease time in seconds.
	TTL int `json:"ttl,omitempty"`
}

// APIError is the uniform error envelope.
type APIError struct {
	Code      string `json:"code"`
	Message   string `json:"message"`
	RequestID string `json:"request_id,omitempty"`
	// ResetAt tells when a limit resets (daily_limit, plan_limit).
	ResetAt *time.Time `json:"resetAt,omitempty"`
}

type APIErrorEnvelope struct {
	Error APIError `json:"error"`
	// Job is the active disk scan of the node on a 409 for a second scan.
	Job *DiskScanJob `json:"job,omitempty"`
}

// LoginRequest / LoginResponse for /v1/auth/login.
type LoginRequest struct {
	Email    string `json:"email" validate:"required,email"`
	Password string `json:"password" validate:"required"`
}

type LoginResponse struct {
	Token     string    `json:"token"`
	ExpiresAt time.Time `json:"expires_at"`
}

// EnrollRequest is the body of /v1/sampler/enroll. The reply is an EnrollResponse. A NodeID that
// does not exist makes the node with that ID. An empty NodeID with a
// known MachineID binds to the node of that machine.
type EnrollRequest struct {
	DisplayName string    `json:"display_name" validate:"required"`
	MachineID   string    `json:"machine_id,omitempty"`
	NodeID      uuid.UUID `json:"node_id,omitempty"`
}

// JoinTokenRequest is the body of POST /v1/sampler/join-tokens.
type JoinTokenRequest struct {
	DisplayName string `json:"display_name,omitempty"`
}

// JoinTokenResponse holds the one-use join token. It works for one hour.
type JoinTokenResponse struct {
	Token     string    `json:"token"`
	ExpiresAt time.Time `json:"expires_at"`
}

// SamplerToken is one sampler token in GET /v1/sampler/tokens. It has no
// secret.
type SamplerToken struct {
	ID         uuid.UUID  `json:"id"`
	Label      string     `json:"label"`
	NodeID     *uuid.UUID `json:"nodeId,omitempty"`
	CreatedAt  time.Time  `json:"createdAt"`
	LastUsedAt *time.Time `json:"lastUsedAt,omitempty"`
}

// NodeHistoryPoint is one bucket of a history range response.
type NodeHistoryPoint struct {
	TS    time.Time `json:"ts"`
	Value float64   `json:"value"`
	Max   float64   `json:"max,omitempty"`
}

// NodeHistoryResponse wraps a series of points.
type NodeHistoryResponse struct {
	NodeID     uuid.UUID `json:"node_id"`
	Metric     string    `json:"metric"`
	Resolution string    `json:"resolution"`
	// Clamped is true when the plan history limit moved "from" later.
	Clamped bool               `json:"clamped,omitempty"`
	Points  []NodeHistoryPoint `json:"points"`
}

// NodeHistorySeries is the series of many metrics of one node. Each key
// of Series is a metric name.
type NodeHistorySeries struct {
	NodeID uuid.UUID                     `json:"node_id"`
	Series map[string][]NodeHistoryPoint `json:"series"`
}

// NodeHistoryMultiResponse is the answer of the node history route with
// "metrics".
type NodeHistoryMultiResponse struct {
	NodeHistorySeries
	From       time.Time `json:"from"`
	To         time.Time `json:"to"`
	Resolution string    `json:"resolution"`
	// Clamped is true when the plan history limit moved "from" later.
	Clamped bool `json:"clamped,omitempty"`
}

// FleetHistoryResponse is the answer of the fleet history route. A node
// with no points in the range has no entry.
type FleetHistoryResponse struct {
	From       time.Time `json:"from"`
	To         time.Time `json:"to"`
	Resolution string    `json:"resolution"`
	// Clamped is true when the plan history limit moved "from" later.
	Clamped bool                `json:"clamped,omitempty"`
	Nodes   []NodeHistorySeries `json:"nodes"`
}

// TopProcess is one process of a node over a range: a name and a cmd.
type TopProcess struct {
	Key       ProcessKey  `json:"key"`
	Name      string      `json:"name"`
	Cmd       string      `json:"cmd"`
	Repo      string      `json:"repo,omitempty"`
	Cwd       string      `json:"cwd,omitempty"`
	Parent    string      `json:"parent,omitempty"`
	CPUPctAvg float64     `json:"cpu_pct_avg"`
	CPUPctMax float64     `json:"cpu_pct_max"`
	RSSMax    uint64      `json:"rss_max"`
	IOBpsAvg  float64     `json:"io_bps_avg,omitempty"`
	Series    *ProcSeries `json:"series,omitempty"`
}

// ProcSeries is the history of one process. Point i is at series_from +
// i * series_step_s of the response. A bucket with no row is 0.
type ProcSeries struct {
	CPU []float64 `json:"cpu"`
	RSS []uint64  `json:"rss"`
	IO  []float64 `json:"io,omitempty"`
}

// NodeProcessesResponse is the top processes of a node, by average CPU.
// SeriesFrom and SeriesStepS are set when the request has "series".
type NodeProcessesResponse struct {
	NodeID      uuid.UUID    `json:"node_id"`
	From        time.Time    `json:"from"`
	To          time.Time    `json:"to"`
	Clamped     bool         `json:"clamped,omitempty"`
	SeriesFrom  *time.Time   `json:"series_from,omitempty"`
	SeriesStepS int          `json:"series_step_s,omitempty"`
	Processes   []TopProcess `json:"processes"`
}

// ProcessDetail is one process of a node over a range. Points are on the
// buckets of Resolution. A bucket with no row has no point.
type ProcessDetail struct {
	NodeID     uuid.UUID     `json:"node_id"`
	Key        ProcessKey    `json:"key"`
	Name       string        `json:"name"`
	Cmd        string        `json:"cmd"`
	Repo       string        `json:"repo,omitempty"`
	From       time.Time     `json:"from"`
	To         time.Time     `json:"to"`
	Resolution string        `json:"resolution"`
	Clamped    bool          `json:"clamped,omitempty"`
	Points     []ProcPoint   `json:"points"`
	Facts      *ProcessFacts `json:"facts,omitempty"` // nil when the process has no row in the last hour
}

// ProcPoint is one bucket of a process: the average CPU, the highest
// memory and the average disk I/O.
type ProcPoint struct {
	TS     time.Time `json:"ts"`
	CPUPct float64   `json:"cpu_pct"`
	RSS    uint64    `json:"rss"`
	IOBps  float64   `json:"io_bps,omitempty"`
}

// ProcessFacts are the facts of the newest raw row of a process. The
// ports come from the samples that carry ports.
type ProcessFacts struct {
	SeenAt    time.Time  `json:"seen_at"`
	PID       int32      `json:"pid"`
	PPID      int32      `json:"ppid,omitempty"`
	Parent    string     `json:"parent,omitempty"`
	User      string     `json:"user,omitempty"`
	Cwd       string     `json:"cwd,omitempty"`
	State     string     `json:"state,omitempty"`
	Threads   int32      `json:"threads,omitempty"`
	StartTS   *time.Time `json:"start_ts,omitempty"`
	ListenTCP []uint16   `json:"listen_tcp,omitempty"`
	ListenUDP []uint16   `json:"listen_udp,omitempty"`
}

// ProcessSnapshot is the top processes of a node at one time.
type ProcessSnapshot struct {
	NodeID    uuid.UUID         `json:"node_id"`
	TS        time.Time         `json:"ts"`       // the sample or bucket start
	Tier      string            `json:"tier"`     // "raw", "1m", "1h"
	BucketS   int               `json:"bucket_s"` // 0 for raw
	By        string            `json:"by"`
	Total     int               `json:"total,omitempty"` // raw only
	Prev      *time.Time        `json:"prev,omitempty"`
	Next      *time.Time        `json:"next,omitempty"`
	Clamped   bool              `json:"clamped,omitempty"`
	Processes []SnapshotProcess `json:"processes"`
}

// SnapshotProcess is one process of a ProcessSnapshot. PID, PPID, Parent,
// User, Cwd, Threads, State and StartTS come from raw samples only. On a
// rollup, CPUPct is the average and RSS is the maximum.
type SnapshotProcess struct {
	Key       ProcessKey `json:"key"`
	PID       int32      `json:"pid,omitempty"`
	PPID      int32      `json:"ppid,omitempty"`
	Parent    string     `json:"parent,omitempty"`
	User      string     `json:"user,omitempty"`
	Name      string     `json:"name"`
	Cmd       string     `json:"cmd"`
	Repo      string     `json:"repo,omitempty"`
	Cwd       string     `json:"cwd,omitempty"`
	CPUPct    float64    `json:"cpu_pct"`
	CPUPctMax float64    `json:"cpu_pct_max,omitempty"`
	RSS       uint64     `json:"rss"`
	IOBps     float64    `json:"io_bps,omitempty"`
	Threads   int32      `json:"threads,omitempty"`
	State     string     `json:"state,omitempty"`
	StartTS   *time.Time `json:"start_ts,omitempty"`
	// AgentPID is the pid of the AI session that owns the process. Only
	// raw rows (the last hour) have it.
	AgentPID int32 `json:"agent_pid,omitempty"`
}

// FleetHost is one host with its latest values. A host with no sample in
// the last 10 minutes is offline and has no values. CPU is a percent. Mem
// and Disk are ratios from 0 to 1. NetRx and NetTx are bytes each second.
type FleetHost struct {
	NodeID   uuid.UUID  `json:"node_id"`
	Name     string     `json:"name"`
	Tags     []string   `json:"tags,omitempty"`
	Online   bool       `json:"online"`
	LastSeen *time.Time `json:"last_seen,omitempty"`
	CPU      *float64   `json:"cpu,omitempty"`
	Mem      *float64   `json:"mem,omitempty"`
	Disk     *float64   `json:"disk,omitempty"`
	Load1    *float64   `json:"load1,omitempty"`
	NetRx    *uint64    `json:"net_rx,omitempty"`
	NetTx    *uint64    `json:"net_tx,omitempty"`
	// AgentCPU is the CPU of the AI sessions as a percent of the host. It
	// is absent when the newest sample has no agents block.
	AgentCPU *float64 `json:"agent_cpu,omitempty"`
}

// SeriesPoint is one bucket of the series of an AI session.
type SeriesPoint struct {
	TS     time.Time `json:"ts"`
	CPUPct float64   `json:"cpu_pct"`
	RSS    int64     `json:"rss"`
}

// AgentSessionStat is one AI session over a range. A session is a pid and
// a start time. CPU values are percents where 100 is one core and count
// only the samples that list the session. The context fields are the
// newest ones. AlertID is the open alert of the session, if any.
type AgentSessionStat struct {
	PID       int32         `json:"pid"`
	StartTS   string        `json:"start_ts"`
	Kind      string        `json:"kind"`
	ParentPID int32         `json:"parent_pid,omitempty"`
	Session   *AgentSession `json:"session,omitempty"`
	Drivers   []AgentDriver `json:"drivers,omitempty"`
	Cwd       string        `json:"cwd,omitempty"`
	Repo      string        `json:"repo,omitempty"`
	FirstSeen time.Time     `json:"first_seen"`
	LastSeen  time.Time     `json:"last_seen"`
	CPUAvg    float64       `json:"cpu_avg"`
	CPUMax    float64       `json:"cpu_max"`
	RSSMax    int64         `json:"rss_max"`
	ProcsMax  int           `json:"procs_max"`
	TopName   string        `json:"top_name,omitempty"`
	AlertID   *uuid.UUID    `json:"alert_id,omitempty"`
	Series    []SeriesPoint `json:"series,omitempty"`
}

// FleetAgentSession is an AgentSessionStat with its host.
type FleetAgentSession struct {
	AgentSessionStat
	NodeID uuid.UUID `json:"node_id"`
	Host   string    `json:"host"`
}

// FleetAgents is the AI sessions of all nodes of an org over a range.
type FleetAgents struct {
	From     time.Time           `json:"from"`
	To       time.Time           `json:"to"`
	Clamped  bool                `json:"clamped,omitempty"`
	Sessions []FleetAgentSession `json:"sessions"`
}

// AgentTotals sums all AI sessions of a node over a range.
type AgentTotals struct {
	CPUAvg    float64 `json:"cpu_avg"`
	CPUMax    float64 `json:"cpu_max"`
	RSSMax    int64   `json:"rss_max"`
	ActiveMax int     `json:"active_max"`
}

// NodeAgents is the body of GET /v1/nodes/{id}/agents. Clamped is true
// when the plan history limit moved From later.
type NodeAgents struct {
	From     time.Time          `json:"from"`
	To       time.Time          `json:"to"`
	Clamped  bool               `json:"clamped,omitempty"`
	Sessions []AgentSessionStat `json:"sessions"`
	Total    *AgentTotals       `json:"total,omitempty"`
}

// FleetHosts is the body of GET /v1/fleet/hosts.
type FleetHosts struct {
	Hosts []FleetHost `json:"hosts"`
}

// FleetProcess is one process of a host over a range.
type FleetProcess struct {
	NodeID    uuid.UUID  `json:"node_id"`
	NodeName  string     `json:"node_name"`
	Key       ProcessKey `json:"key"`
	Name      string     `json:"name"`
	Cmd       string     `json:"cmd"`
	Repo      string     `json:"repo,omitempty"`
	Cwd       string     `json:"cwd,omitempty"`
	Parent    string     `json:"parent,omitempty"`
	CPUPctAvg float64    `json:"cpu_pct_avg"`
	CPUPctMax float64    `json:"cpu_pct_max"`
	RSSMax    uint64     `json:"rss_max"`
	IOBpsAvg  float64    `json:"io_bps_avg,omitempty"`
}

// FleetProcesses is the body of GET /v1/fleet/processes. By is cpu, mem or io.
type FleetProcesses struct {
	From      time.Time      `json:"from"`
	To        time.Time      `json:"to"`
	Clamped   bool           `json:"clamped,omitempty"`
	By        string         `json:"by"`
	Processes []FleetProcess `json:"processes"`
}

// Window is a time range.
type Window struct {
	From time.Time `json:"from"`
	To   time.Time `json:"to"`
}

// Stat is the average and the highest value of a metric in a window.
type Stat struct {
	Avg    float64 `json:"avg"`
	Max    float64 `json:"max"`
	Points int     `json:"points"`
}

// CompareHost is the change of one host between two windows. Previous
// and DeltaAvg are empty when the host has no data in the previous window.
type CompareHost struct {
	NodeID   uuid.UUID `json:"node_id"`
	Name     string    `json:"name"`
	Current  Stat      `json:"current"`
	Previous *Stat     `json:"previous,omitempty"`
	DeltaAvg *float64  `json:"delta_avg,omitempty"`
}

// Compare is the body of GET /v1/fleet/compare. Clamped is true when the
// plan history limit cuts the previous window.
type Compare struct {
	Metric   string        `json:"metric"`
	Current  Window        `json:"current"`
	Previous Window        `json:"previous"`
	Clamped  bool          `json:"clamped,omitempty"`
	Hosts    []CompareHost `json:"hosts"`
}

// APIKey is a read-only API key. The secret is not part of it.
type APIKey struct {
	ID         uuid.UUID  `json:"id"`
	Label      string     `json:"label"`
	UserID     *uuid.UUID `json:"userId,omitempty"`
	CreatedAt  time.Time  `json:"createdAt"`
	LastUsedAt *time.Time `json:"lastUsedAt,omitempty"`
}

// APIKeyCreated is the answer of POST /v1/api-keys. Token shows only one
// time.
type APIKeyCreated struct {
	APIKey
	Token string `json:"token"`
}

// APIKeyRequest is the body of POST /v1/api-keys.
type APIKeyRequest struct {
	Label string `json:"label" validate:"required,max=80"`
}

// DiskPoint is the use of a mount at the end of one bucket. The inode
// counts are left out for a filesystem with no inodes and for old rows.
type DiskPoint struct {
	TS          time.Time `json:"ts"`
	Used        uint64    `json:"used"`
	Total       uint64    `json:"total"`
	InodesUsed  uint64    `json:"inodes_used,omitempty"`
	InodesTotal uint64    `json:"inodes_total,omitempty"`
}

// DiskSeries is the use of one mount over a range.
type DiskSeries struct {
	Mount  string      `json:"mount"`
	FS     string      `json:"fs"`
	Points []DiskPoint `json:"points"`
}

// NodeDisksResponse is the use of each mount of a node over a range.
type NodeDisksResponse struct {
	NodeID     uuid.UUID    `json:"node_id"`
	From       time.Time    `json:"from"`
	To         time.Time    `json:"to"`
	Resolution string       `json:"resolution"`
	Clamped    bool         `json:"clamped,omitempty"`
	Mounts     []DiskSeries `json:"mounts"`
}

// Alert is an open alert: the last event of a (node, metric) when its
// tint is not ok. ID is the alert id: the event id of the change out of ok.
type Alert struct {
	ID           uuid.UUID  `json:"id"`
	NodeID       uuid.UUID  `json:"node_id"`
	Kind         string     `json:"kind"`
	Metric       string     `json:"metric"`
	Tint         Tint       `json:"tint"`
	TS           time.Time  `json:"ts"`
	Value        float64    `json:"value"`
	AckedBy      *uuid.UUID `json:"acked_by,omitempty"`
	AckedAt      *time.Time `json:"acked_at,omitempty"`
	SnoozedUntil *time.Time `json:"snoozed_until,omitempty"`
	Proc         *AlertProc `json:"proc,omitempty"`
	// Agent is the AI session of an agent_session alert.
	Agent *AlertAgent `json:"agent,omitempty"`
	// The fields below are set by the alerts page (GET /v1/alerts with
	// state) and by GET /v1/alerts/{id}. The old lists leave them empty.
	// Start is the first event of the alert and End the change back to ok.
	Start *time.Time `json:"start,omitempty"`
	End   *time.Time `json:"end,omitempty"`
	// Peak is the highest value. Severity is the worst tint of the alert.
	Peak     *float64 `json:"peak,omitempty"`
	Severity Tint     `json:"severity,omitempty"`
	// State is open, acked, snoozed or resolved.
	State    string `json:"state,omitempty"`
	NodeName string `json:"node_name,omitempty"`
}

// AlertProc is the process of a long_process alert, from the event
// payload. StartTS is nil when the sampler did not send a start time.
type AlertProc struct {
	Key       ProcessKey `json:"key"`
	PID       int32      `json:"pid"`
	Name      string     `json:"name"`
	Cmd       string     `json:"cmd"`
	StartTS   *time.Time `json:"start_ts,omitempty"`
	HighSince *time.Time `json:"high_since,omitempty"`
	CPUPct    float64    `json:"cpu_pct"`
	Cwd       string     `json:"cwd,omitempty"`
	Repo      string     `json:"repo,omitempty"`
	Parent    string     `json:"parent,omitempty"`
}

// AlertAgent is the AI session of an agent_session alert, from the event
// payload. Limit is the JSON key of the limit that the session went over
// (sessionCpu, sessionHost, sessionMem or totalCpu). The fields of a
// totalCpu alert are about all sessions: PID is 0.
type AlertAgent struct {
	PID       int32        `json:"pid"`
	StartTS   string       `json:"start_ts"`
	Kind      string       `json:"kind"`
	ParentPID int32        `json:"parent_pid,omitempty"`
	SessionID string       `json:"session_id,omitempty"`
	Title     string       `json:"title,omitempty"`
	Model     string       `json:"model,omitempty"`
	Primary   *AgentDriver `json:"primary,omitempty"`
	Cwd       string       `json:"cwd,omitempty"`
	Repo      string       `json:"repo,omitempty"`
	CPUPct    float64      `json:"cpu_pct"`
	RSS       int64        `json:"rss"`
	Procs     int          `json:"procs"`
	Top       *AgentTop    `json:"top,omitempty"`
	Limit     string       `json:"limit"`
	HighSince string       `json:"high_since,omitempty"`
}

// AgentOver is one open limit alert of an AI session, for the live sample.
// Limit is the JSON key of the limit. Level is the open level and Since the
// start of the alert (RFC 3339). A totalCpu alert has PID 0.
type AgentOver struct {
	PID     int32  `json:"pid"`
	StartTS string `json:"start_ts"`
	Limit   string `json:"limit"`
	Level   Tint   `json:"level"`
	Since   string `json:"since"`
}

// AlertList is the body of GET /v1/alerts.
type AlertList struct {
	Alerts []Alert `json:"alerts"`
	// Clamped is true when the plan history limit moved the start later.
	Clamped bool `json:"clamped,omitempty"`
}

// AlertCounts is the count of each state tab of the alerts page.
type AlertCounts struct {
	Open     int `json:"open"`
	Action   int `json:"action"`
	Resolved int `json:"resolved"`
	All      int `json:"all"`
}

// AlertFacets count the alerts by value. Each facet leaves its own filter
// out, so a menu shows what a click would add.
type AlertFacets struct {
	State map[string]int `json:"state,omitempty"`
	Tint  map[string]int `json:"tint,omitempty"`
	Kind  map[string]int `json:"kind,omitempty"`
	Host  map[string]int `json:"host,omitempty"`
}

// AlertBin counts the alerts that started in [Start, End), by severity.
type AlertBin struct {
	Start    time.Time `json:"start"`
	End      time.Time `json:"end"`
	Critical int       `json:"critical"`
	Warn     int       `json:"warn"`
}

// AlertPage is the body of GET /v1/alerts with a state. It is a superset
// of AlertList. Total is the count of the alerts that match all filters.
// Truncated is true when the server read only the newest 10000 alerts, so
// the counts are not complete.
type AlertPage struct {
	Alerts    []Alert      `json:"alerts"`
	Total     int          `json:"total"`
	Truncated bool         `json:"truncated,omitempty"`
	Clamped   bool         `json:"clamped,omitempty"`
	Counts    AlertCounts  `json:"counts"`
	Facets    *AlertFacets `json:"facets,omitempty"`
	Bins      []AlertBin   `json:"bins,omitempty"`
	From      time.Time    `json:"from"`
	To        time.Time    `json:"to"`
}

// AlertLine is one entry of the timeline of an alert. Kind is opened,
// changed, notified, escalated, acked, unacked, snoozed, unsnoozed,
// recovered or closed.
type AlertLine struct {
	TS    time.Time  `json:"ts"`
	Kind  string     `json:"kind"`
	Tint  Tint       `json:"tint,omitempty"`
	User  *uuid.UUID `json:"user,omitempty"`
	Until *time.Time `json:"until,omitempty"`
	Text  string     `json:"text,omitempty"`
}

// AlertLimits are the warn and critical limits of the rule of an alert.
type AlertLimits struct {
	Warn     float64 `json:"warn"`
	Critical float64 `json:"critical"`
}

// AlertDetail is the body of GET /v1/alerts/{id}. Limits is nil for an
// alert with no limits in its events.
type AlertDetail struct {
	Alert    Alert        `json:"alert"`
	Limits   *AlertLimits `json:"limits,omitempty"`
	Timeline []AlertLine  `json:"timeline"`
	// Trace is the process tree of an agent_session alert. TraceState is
	// queued, done or failed. It is empty when the alert has no trace.
	Trace      *AgentDetail `json:"trace,omitempty"`
	TraceState string       `json:"trace_state,omitempty"`
}

// DiskScanRequest is the body of POST /v1/nodes/{id}/disk-scans. All
// keys are optional. Zero values tell the sampler to use its defaults.
type DiskScanRequest struct {
	Root     string `json:"root"`
	MaxDepth int    `json:"max_depth"`
	MinBytes int64  `json:"min_bytes"`
	// MinFrac is nil for the sampler default. A refresh sends 0.
	MinFrac *float64 `json:"min_frac,omitempty"`
	// RefreshOf is the scope that this scan refreshes, for example ~.
	// The apps merge the result into that scope.
	RefreshOf string `json:"refresh_of,omitempty"`
	// Mode is full or incremental. Empty is full.
	Mode string `json:"mode,omitempty"`
}

// DiskScanJob is a disk scan as the app sees it (docs/wire.md §3.1).
type DiskScanJob struct {
	ID              uuid.UUID            `json:"id"`
	NodeID          uuid.UUID            `json:"node_id"`
	State           string               `json:"state"`
	Root            string               `json:"root"`
	MaxDepth        int                  `json:"max_depth"`
	MinBytes        int64                `json:"min_bytes"`
	MinFrac         *float64             `json:"min_frac,omitempty"`
	RefreshOf       string               `json:"refresh_of,omitempty"`
	Progress        *schema.ScanProgress `json:"progress"`
	Error           string               `json:"error"`
	CancelRequested bool                 `json:"cancel_requested"`
	CreatedTS       time.Time            `json:"created_ts"`
	StartedTS       *time.Time           `json:"started_ts"`
	FinishedTS      *time.Time           `json:"finished_ts"`
	ResultBytes     int64                `json:"result_bytes"`
	// Mode is the requested mode. Ran is the mode that ran, from the
	// result. Fallback is the reason for a full walk in place of an
	// incremental scan.
	Mode        string               `json:"mode,omitempty"`
	Ran         string               `json:"ran,omitempty"`
	Fallback    string               `json:"fallback,omitempty"`
	Incremental *DiskScanIncremental `json:"incremental,omitempty"`
	// Origin is user or daily. Not there for old jobs (user).
	Origin string `json:"origin,omitempty"`
}

// DailyScan is the body of GET /v1/nodes/{id}/daily-scan.
type DailyScan struct {
	// On is the setting that applies: the host, else the org, else the
	// built-in rule (Incremental).
	On bool `json:"on"`
	// Effective is On with a plan that permits it and disk scans on.
	Effective bool `json:"effective"`
	// Setting is the host setting. Null follows the org.
	Setting *bool `json:"setting"`
	// OrgDefault is the org setting. Null follows the built-in rule.
	OrgDefault   *bool `json:"org_default"`
	HourUTC      int   `json:"hour_utc"`
	PlanOK       bool  `json:"plan_ok"`
	ScansAllowed bool  `json:"scans_allowed"`
	// Incremental tells if the sampler of the host can do incremental scans.
	Incremental bool `json:"incremental"`
	// Last is the newest daily job.
	Last *DiskScanJob `json:"last,omitempty"`
	// Next is the time of the next daily scan, when Effective.
	Next *time.Time     `json:"next,omitempty"`
	Hint *DailyScanHint `json:"hint,omitempty"`
}

// DailyScanHint tells why to suggest the daily scan. Reasons are
// disk_full, fills_soon and fast_growth.
type DailyScanHint struct {
	Reasons    []string `json:"reasons"`
	Mount      string   `json:"mount"`
	UsedRatio  float64  `json:"used_ratio"`
	Growth24h  int64    `json:"growth_24h"`
	DaysToFull *float64 `json:"days_to_full,omitempty"`
}

// DailyScanPut is the body of PUT /v1/nodes/{id}/daily-scan. A key that
// is not there keeps its value. On null follows the org again.
type DailyScanPut struct {
	On      *bool `json:"on"`
	HourUTC *int  `json:"hour_utc,omitempty"`
}

// DailyScanHintAction is the body of POST /v1/nodes/{id}/daily-scan/hint.
type DailyScanHintAction struct {
	// Action is later (hide for 30 days) or never.
	Action string `json:"action"`
}

// DiskScanJobList is the body of GET /v1/nodes/{id}/disk-scans.
type DiskScanJobList struct {
	Jobs []DiskScanJob `json:"jobs"`
}

// DiskScanDiff is the body of GET /v1/nodes/{id}/disk-scans/diff
// (docs/wire.md §3.1).
type DiskScanDiff struct {
	From DiskScanJob `json:"from"`
	To   DiskScanJob `json:"to"`
	DiskScanDelta
}

// DiskScanDelta is the compare of two scan results. Entries are in tree
// order: each level has the largest absolute change first, and the
// children of an entry come right after it.
type DiskScanDelta struct {
	Root      string              `json:"root"`
	Path      string              `json:"path"`
	Change    int64               `json:"change"`
	FS        *DiskScanDiffFS     `json:"fs"`
	Unscanned *DiskScanDiffPair   `json:"unscanned"`
	Entries   []DiskScanDiffEntry `json:"entries"`
	Truncated bool                `json:"truncated"`
}

// DiskScanDiffFS is the used bytes of the file system on each side.
type DiskScanDiffFS struct {
	Mount    string `json:"mount"`
	FromUsed int64  `json:"from_used"`
	ToUsed   int64  `json:"to_used"`
	Change   int64  `json:"change"`
}

// DiskScanDiffPair is a size on each side and its change.
type DiskScanDiffPair struct {
	From   int64 `json:"from"`
	To     int64 `json:"to"`
	Change int64 `json:"change"`
}

// DiskScanDiffEntry is one folder or file of a diff. FromBytes or ToBytes
// is null when that scan does not hold the path.
type DiskScanDiffEntry struct {
	Path      string `json:"path"`
	Name      string `json:"name"`
	Depth     int    `json:"depth"`
	FromBytes *int64 `json:"from_bytes"`
	ToBytes   *int64 `json:"to_bytes"`
	Change    int64  `json:"change"`
	// Status is grew, shrank, new or gone.
	Status   string `json:"status"`
	File     bool   `json:"file,omitempty"`
	Estimate bool   `json:"estimate,omitempty"`
}

// States of an AgentDetailJob.
const (
	AgentJobQueued = "queued"
	AgentJobDone   = "done"
	AgentJobFailed = "failed"
)

// AgentDetailJob is a request for the process tree of an AI session
// (docs/wire.md §3.4). Detail is set when State is done, and also when the
// sampler sent a failure with the reason in Error.
type AgentDetailJob struct {
	ID      uuid.UUID    `json:"id"`
	NodeID  uuid.UUID    `json:"node_id"`
	PID     int32        `json:"pid"`
	StartTS string       `json:"start_ts"`
	State   string       `json:"state"`
	Error   string       `json:"error,omitempty"`
	Created time.Time    `json:"created_at"`
	Done    *time.Time   `json:"done_at,omitempty"`
	Detail  *AgentDetail `json:"detail,omitempty"`
}

// ChannelRoute selects the alerts of a channel. minTint is warn (the
// default) or critical. Empty metrics or tags match all.
type ChannelRoute struct {
	MinTint Tint     `json:"minTint,omitempty"`
	Metrics []string `json:"metrics,omitempty"`
	Tags    []string `json:"tags,omitempty"`
}

// Channel is an alert channel of the org. The secret is never sent.
type Channel struct {
	ID        uuid.UUID    `json:"id"`
	Kind      string       `json:"kind"` // slack | discord | pagerduty | webhook | email
	Name      string       `json:"name"`
	Enabled   bool         `json:"enabled"`
	Target    string       `json:"target"`
	HasSecret bool         `json:"hasSecret"`
	Route     ChannelRoute `json:"route"`
	CreatedAt time.Time    `json:"createdAt"`
	// Blocked is true when the plan does not permit the kind. The server
	// sends no alert to a blocked channel.
	Blocked bool `json:"blocked,omitempty"`
}

// ChannelRequest is the body of POST /v1/channels and PUT
// /v1/channels/{id}. On PUT, a missing enabled, target or secret keeps
// the stored value. An empty secret removes it.
type ChannelRequest struct {
	Kind    string       `json:"kind"`
	Name    string       `json:"name"`
	Enabled *bool        `json:"enabled,omitempty"`
	Target  *string      `json:"target,omitempty"`
	Secret  *string      `json:"secret,omitempty"`
	Route   ChannelRoute `json:"route"`
}

// ChannelTestResponse is the result of POST /v1/channels/{id}/test.
type ChannelTestResponse struct {
	OK    bool   `json:"ok"`
	Error string `json:"error,omitempty"`
}

// AlertPayload is the body that a generic webhook channel gets. Type is
// alert or test.
type AlertPayload struct {
	V        int       `json:"v"`
	Type     string    `json:"type"`
	EventID  uuid.UUID `json:"eventId"`
	OrgID    uuid.UUID `json:"orgId"`
	NodeID   uuid.UUID `json:"nodeId"`
	NodeName string    `json:"nodeName"`
	Tags     []string  `json:"tags"`
	Metric   string    `json:"metric"`
	From     Tint      `json:"from"`
	To       Tint      `json:"to"`
	Value    float64   `json:"value"`
	At       time.Time `json:"at"`
	Title    string    `json:"title"`
	Text     string    `json:"text"`
}
