// Package agents keeps the last AI agent facts of each node in memory.
package agents

import (
	"context"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/wire"
)

// MinSamplerVersion is the first sampler version with the agent detail
// job and the tree stop.
const MinSamplerVersion = "1.8.0"

// factsWindow is how far back Supports looks for the version of a node.
const factsWindow = 24 * time.Hour

// SessionKey identifies one agent process. Start is a Unix time in seconds.
type SessionKey struct {
	PID   int32
	Start int64
}

// KeyOf makes the key from the pid and the start_ts of a wire row.
func KeyOf(pid int32, startTS string) (SessionKey, bool) {
	t, err := time.Parse(time.RFC3339Nano, startTS)
	if err != nil {
		return SessionKey{}, false
	}
	return SessionKey{PID: pid, Start: t.Unix()}, true
}

// VersionReader reads the sampler version of a node from storage.
type VersionReader interface {
	HostFacts(ctx context.Context, orgID, nodeID uuid.UUID, since time.Time) (clickhouse.HostFacts, bool, error)
}

type nodeState struct {
	sampler string
	list    *wire.AgentList
	seen    time.Time
}

// Registry keeps the sampler version and the last agent list of each node.
type Registry struct {
	reader VersionReader
	now    func() time.Time

	mu    sync.Mutex
	nodes map[uuid.UUID]*nodeState
}

// NewRegistry makes an empty registry. A nil reader makes a node with no
// sample count as an old sampler.
func NewRegistry(r VersionReader, now func() time.Time) *Registry {
	if now == nil {
		now = time.Now
	}
	return &Registry{reader: r, now: now, nodes: map[uuid.UUID]*nodeState{}}
}

// Observe keeps the sampler version and the agent list of a sample. The
// list is nil when the sample has no agent block.
func (r *Registry) Observe(nodeID uuid.UUID, sampler string, list *wire.AgentList) {
	r.mu.Lock()
	defer r.mu.Unlock()
	n := r.nodes[nodeID]
	if n == nil {
		n = &nodeState{}
		r.nodes[nodeID] = n
	}
	if sampler != "" {
		n.sampler = sampler
	}
	n.list = list
	n.seen = r.now()
}

// Latest gives the last agent list of the node, or nil.
func (r *Registry) Latest(nodeID uuid.UUID) *wire.AgentList {
	r.mu.Lock()
	defer r.mu.Unlock()
	if n := r.nodes[nodeID]; n != nil {
		return n.list
	}
	return nil
}

// Session finds the kind and the title of a session in the last list of
// the node. It looks in the items and in the idle items.
func (r *Registry) Session(nodeID uuid.UUID, key SessionKey) (kind, title string, ok bool) {
	list := r.Latest(nodeID)
	if list == nil {
		return "", "", false
	}
	for _, it := range list.Items {
		if k, valid := KeyOf(it.PID, it.StartTS); valid && k == key {
			return it.Kind, sessionTitle(it.Session), true
		}
	}
	for _, it := range list.Idle.Items {
		if k, valid := KeyOf(it.PID, it.StartTS); valid && k == key {
			return it.Kind, sessionTitle(it.Session), true
		}
	}
	return "", "", false
}

func sessionTitle(s *wire.AgentSession) string {
	if s == nil {
		return ""
	}
	return s.Title
}

// Supports reports whether the sampler of the node is MinSamplerVersion or
// newer.
func (r *Registry) Supports(ctx context.Context, orgID, nodeID uuid.UUID) bool {
	return r.AtLeast(ctx, orgID, nodeID, MinSamplerVersion)
}

// AtLeast reports whether the sampler of the node is min or newer. On a
// miss it reads the version from storage once and keeps it.
func (r *Registry) AtLeast(ctx context.Context, orgID, nodeID uuid.UUID, min string) bool {
	r.mu.Lock()
	n := r.nodes[nodeID]
	known := n != nil && n.sampler != ""
	var sampler string
	if known {
		sampler = n.sampler
	}
	r.mu.Unlock()
	if known {
		return versionAtLeast(sampler, min)
	}
	if r.reader == nil {
		return false
	}
	f, found, err := r.reader.HostFacts(ctx, orgID, nodeID, r.now().Add(-factsWindow))
	if err != nil || !found || f.Sampler == "" {
		return false
	}
	r.mu.Lock()
	if n := r.nodes[nodeID]; n == nil {
		r.nodes[nodeID] = &nodeState{sampler: f.Sampler, seen: r.now()}
	} else if n.sampler == "" {
		n.sampler = f.Sampler
	}
	r.mu.Unlock()
	return versionAtLeast(f.Sampler, min)
}

// Sweep removes the nodes with no sample for maxAge.
func (r *Registry) Sweep(maxAge time.Duration) {
	cutoff := r.now().Add(-maxAge)
	r.mu.Lock()
	defer r.mu.Unlock()
	for id, n := range r.nodes {
		if n.seen.Before(cutoff) {
			delete(r.nodes, id)
		}
	}
}

// versionAtLeast compares MAJOR.MINOR.PATCH values. It ignores a "v"
// prefix and a "+" or "-" suffix. A dev build (0.0.0) counts as new. An
// unreadable version counts as old.
func versionAtLeast(have, min string) bool {
	h, ok := parseVersion(have)
	if !ok {
		return false
	}
	if h == [3]int{} {
		return true
	}
	m, _ := parseVersion(min)
	for i := range h {
		if h[i] != m[i] {
			return h[i] > m[i]
		}
	}
	return true
}

func parseVersion(v string) (out [3]int, ok bool) {
	v = strings.TrimPrefix(strings.TrimSpace(v), "v")
	if i := strings.IndexAny(v, "-+"); i >= 0 {
		v = v[:i]
	}
	parts := strings.Split(v, ".")
	if len(parts) != 3 {
		return out, false
	}
	for i, p := range parts {
		n, err := strconv.Atoi(p)
		if err != nil || n < 0 {
			return out, false
		}
		out[i] = n
	}
	return out, true
}
