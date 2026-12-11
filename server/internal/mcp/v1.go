package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"slices"

	"github.com/google/jsonschema-go/jsonschema"
	sdk "github.com/modelcontextprotocol/go-sdk/mcp"
)

// v1Form is the frozen form of a tool on ToolSetV1. Description is the
// frozen tool text. Inputs holds the frozen text of input properties by
// name. DropIn names the input properties and Drop names the output
// properties that came after the freeze. The frozen schemas come from the
// types of the tool, so v1 needs no copy of them.
type v1Form struct {
	Description string
	Inputs      map[string]string
	DropIn      []string
	Drop        []string
}

// frozen makes the tool and the handler of ToolSetV1 from the latest ones.
// The handler leaves out the dropped output properties.
func frozen[In, Out any](t *sdk.Tool, h sdk.ToolHandlerFor[In, Out], f *v1Form) (*sdk.Tool, sdk.ToolHandlerFor[In, any]) {
	ft := *t
	if f.Description != "" {
		ft.Description = f.Description
	}
	in, err := jsonschema.For[In](&jsonschema.ForOptions{})
	if err != nil {
		panic(fmt.Sprintf("mcp: tool %q: input schema: %v", t.Name, err))
	}
	for name, text := range f.Inputs {
		p := in.Properties[name]
		if p == nil {
			panic(fmt.Sprintf("mcp: tool %q: no input property %q", t.Name, name))
		}
		p.Description = text
	}
	dropProps(in, f.DropIn)
	var out *jsonschema.Schema
	if set, ok := t.OutputSchema.(*jsonschema.Schema); ok && set != nil {
		out = set.CloneSchemas()
	} else if out, err = jsonschema.For[Out](&jsonschema.ForOptions{}); err != nil {
		panic(fmt.Sprintf("mcp: tool %q: output schema: %v", t.Name, err))
	}
	dropProps(out, f.Drop)
	ft.InputSchema, ft.OutputSchema = in, out
	return &ft, func(ctx context.Context, req *sdk.CallToolRequest, args In) (*sdk.CallToolResult, any, error) {
		res, v, err := h(ctx, req, args)
		if err != nil {
			return res, nil, err
		}
		pruned, err := dropKeys(v, f.Drop)
		return res, pruned, err
	}
}

// dropProps removes the properties from the schema and from its children.
func dropProps(s *jsonschema.Schema, names []string) {
	if s == nil {
		return
	}
	for _, n := range names {
		delete(s.Properties, n)
	}
	s.Required = slices.DeleteFunc(s.Required, func(r string) bool { return slices.Contains(names, r) })
	for _, p := range s.Properties {
		dropProps(p, names)
	}
	dropProps(s.Items, names)
	dropProps(s.AdditionalProperties, names)
}

// dropKeys removes the keys from the JSON form of v, at any depth.
func dropKeys(v any, names []string) (any, error) {
	raw, err := json.Marshal(v)
	if err != nil {
		return nil, err
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var tree any
	if err := dec.Decode(&tree); err != nil {
		return nil, err
	}
	var walk func(any)
	walk = func(n any) {
		switch x := n.(type) {
		case map[string]any:
			for _, k := range names {
				delete(x, k)
			}
			for _, c := range x {
				walk(c)
			}
		case []any:
			for _, c := range x {
				walk(c)
			}
		}
	}
	walk(tree)
	return tree, nil
}

// The frozen input texts of the tools that changed after the freeze.
const (
	suggestMetricV1     = "cpu, mem or disk"
	suggestCandidatesV1 = "extra pairs of limits to test (at most 10). The current limits and pairs from the percentiles of the data are always tested."
	referenceTopicV1    = "one of: metrics, thresholds, alerts, long_process, history, plan"
	muteMetricV1        = "metric to mute: cpu, mem, disk, procs, zombies, pids, files, inodes, memPressure, ioPressure or long (long-running process)"
	setMetricV1         = "metric with limits: cpu, mem, disk, procs, zombies, pids, files, inodes, memPressure or ioPressure. health sets only sustain_seconds and notify of the health checks. Not needed when only cooldown_seconds is set."
	setWarnV1           = "warn limit in the unit of the metric. cpu, mem, disk, pids, files and inodes are ratios from 0 to 1 (0.9 is 90 %). memPressure and ioPressure are percents. procs and zombies are counts."
	setSustainV1        = "seconds that the value must stay over the limit before the alert starts, 0 to 3600. For cpu, mem, disk and the health checks."
	setNotifyV1         = "which levels send a notification: off, critical or all. For cpu, mem, disk and the health checks."
)
