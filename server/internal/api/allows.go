package api

import (
	"context"
	"encoding/json"
	"net/http"
	"slices"
	"strings"

	"github.com/google/uuid"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// readAllows parses the allow header of a sampler request. No header
// gives nil (an old sampler: unknown). An empty value gives an empty list.
func readAllows(h http.Header) []string {
	values := h.Values(schema.AllowHeader)
	if len(values) == 0 {
		return nil
	}
	out := []string{}
	for _, v := range values {
		for item := range strings.SplitSeq(v, ",") {
			if item = strings.TrimSpace(item); item != "" && !slices.Contains(out, item) {
				out = append(out, item)
			}
		}
	}
	return out
}

// refuses reports whether a known allow list does not have the order.
func refuses(allows []string, order string) bool {
	return allows != nil && !slices.Contains(allows, order)
}

// samplerAllows gives the orders that the sampler of the node accepts.
// Nil means unknown.
func (s *Server) samplerAllows(orgID, nodeID uuid.UUID) []string {
	if s.hub == nil {
		return nil
	}
	return s.hub.SamplerAllows(orgID, nodeID)
}

// noteAllows keeps the allow header of a sampler request. On a change it
// sends node_updated. node is nil when the caller did not load it.
func (s *Server) noteAllows(ctx context.Context, h http.Header, orgID, nodeID uuid.UUID, node *store.Node) {
	if s.hub == nil || !s.hub.SetSamplerAllows(orgID, nodeID, readAllows(h)) {
		return
	}
	if node == nil {
		n, err := s.store.GetNode(ctx, orgID, nodeID)
		if err != nil {
			return
		}
		node = &n
	}
	s.broadcastNode(orgID, *node)
}

func errSamplerControlOff(host string) error {
	return &codedError{
		Status:  http.StatusConflict,
		Code:    "sampler_control_off",
		Message: "The sampler of " + host + " does not accept stop orders. Run towertail-sampler start --allow-control on the host.",
	}
}

func errSamplerScanOff(host string) error {
	return &codedError{
		Status:  http.StatusConflict,
		Code:    "sampler_scan_off",
		Message: "The sampler of " + host + " does not accept disk scans. Run towertail-sampler start --allow-disk-scan on the host.",
	}
}

// nodeView is the JSON of a node with the live samplerAllows.
type nodeView struct {
	store.Node
	allows []string
}

func (v nodeView) MarshalJSON() ([]byte, error) {
	raw, err := json.Marshal(v.Node)
	if err != nil {
		return nil, err
	}
	return wire.WithSamplerAllows(raw, v.allows), nil
}

func (s *Server) nodeView(orgID uuid.UUID, n store.Node) nodeView {
	return nodeView{Node: n, allows: s.samplerAllows(orgID, n.ID)}
}
