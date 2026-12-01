package mcp

import (
	"context"
	"math"
	"strings"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/actions"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

func agentLimitNames() []string {
	out := make([]string, len(store.AgentLimitKinds))
	for i, k := range store.AgentLimitKinds {
		out[i] = string(k)
	}
	return out
}

func agentUnit(k store.AgentLimitKind) string {
	if k.Percent() {
		return "percent of one core"
	}
	return "ratio 0 to 1"
}

// agentEffective gives the limit of the kind in the rule. The value is in
// the field of its level.
func agentEffective(k store.AgentLimitKind, r store.AgentRule) EffectiveOut {
	l := *r.Limit(k)
	sustain := l.SustainSeconds
	out := EffectiveOut{Metric: string(k), Unit: agentUnit(k), SustainSeconds: &sustain, Notify: string(r.Notify)}
	if l.Level == wire.TintCritical {
		out.Critical = &l.Value
	} else {
		out.Warn = &l.Value
	}
	return out
}

// agentThresholdsCall builds the edit of one AI session limit. The limit
// has one value and one level: warn gives the value at the warn level and
// critical gives it at the critical level. The notify level is one setting
// of the whole rule. On a host, clear removes the host rule.
func (s *Server) agentThresholdsCall(ctx context.Context, org uuid.UUID, in SetThresholdsIn, k store.AgentLimitKind) (rulesCall, error) {
	if in.Warn != nil && in.Critical != nil {
		return rulesCall{}, badf("%s has one value and one level. Give warn or critical, not both.", k)
	}
	value, level := in.Warn, wire.TintWarn
	if in.Critical != nil {
		value, level = in.Critical, wire.TintCritical
	}
	if value != nil {
		lo, hi := k.Range()
		if math.IsNaN(*value) || *value < lo || *value > hi {
			return rulesCall{}, badf("%s must be from %g to %g (%s)", k, lo, hi, agentUnit(k))
		}
	}
	set := func(r *store.AgentRule) {
		l := r.Limit(k)
		if value != nil {
			l.Value, l.Level = *value, level
		}
		if in.SustainSeconds != nil {
			l.SustainSeconds = *in.SustainSeconds
		}
		if in.Notify != "" {
			r.Notify = store.AlertNotify(in.Notify)
		}
	}
	if strings.TrimSpace(in.Host) == "" {
		return rulesCall{targets: []ChangeTarget{orgChangeTarget}, edit: actions.RulesEdit{
			Org: true,
			Apply: func(cfg *store.ServerSettings, _ map[uuid.UUID]*store.Node) error {
				set(&cfg.Agents)
				return nil
			},
		}}, nil
	}
	host, err := s.q.ResolveHost(ctx, org, in.Host)
	if err != nil {
		return rulesCall{}, err
	}
	return rulesCall{host: &host, targets: []ChangeTarget{hostChangeTarget(host)}, edit: actions.RulesEdit{
		// A host rule that starts new copies the org rule.
		Org: !in.Clear, Hosts: []uuid.UUID{host.ID},
		Apply: func(cfg *store.ServerSettings, nodes map[uuid.UUID]*store.Node) error {
			n := nodes[host.ID]
			if in.Clear {
				n.CustomAgents = nil
				return nil
			}
			r := cfg.Agents
			if n.CustomAgents != nil {
				r = *n.CustomAgents
			}
			set(&r)
			n.CustomAgents = &r
			return nil
		},
	}}, nil
}
