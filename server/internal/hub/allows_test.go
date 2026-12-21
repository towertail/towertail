package hub

import (
	"encoding/json"
	"slices"
	"testing"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/wire"
)

func TestSamplerAllowsChange(t *testing.T) {
	e := newEnv(t, false)
	node := uuid.New()
	if e.h.SamplerAllows(e.org, node) != nil {
		t.Fatal("a new node must be unknown")
	}
	steps := []struct {
		set     []string
		changed bool
	}{
		{nil, false},
		{[]string{}, true},
		{[]string{}, false},
		{[]string{"control"}, true},
		{[]string{"control"}, false},
		{nil, true},
	}
	for i, s := range steps {
		if got := e.h.SetSamplerAllows(e.org, node, s.set); got != s.changed {
			t.Fatalf("step %d: changed = %v", i, got)
		}
		got := e.h.SamplerAllows(e.org, node)
		if (got == nil) != (s.set == nil) || !slices.Equal(got, s.set) {
			t.Fatalf("step %d: allows = %#v", i, got)
		}
	}
}

func TestNodeUpdatedGetsSamplerAllows(t *testing.T) {
	e := newEnv(t, false)
	c := e.client(true)
	node := uuid.New()
	raw, _ := json.Marshal(map[string]any{"id": node, "displayName": "n"})

	keys := func() map[string]json.RawMessage {
		t.Helper()
		e.h.BroadcastOrg(e.org, wire.WSMessage{Type: "node_updated", Node: raw})
		msgs := e.wantTypes(c, "node_updated")
		var m map[string]json.RawMessage
		if err := json.Unmarshal(msgs[0].Node, &m); err != nil {
			t.Fatal(err)
		}
		return m
	}
	if _, ok := keys()["samplerAllows"]; ok {
		t.Fatal("unknown must have no samplerAllows")
	}
	e.h.SetSamplerAllows(e.org, node, []string{})
	if got := string(keys()["samplerAllows"]); got != "[]" {
		t.Fatalf("samplerAllows = %s", got)
	}
	e.h.SetSamplerAllows(e.org, node, []string{"control", "disk_scan"})
	m := keys()
	if got := string(m["samplerAllows"]); got != `["control","disk_scan"]` || string(m["displayName"]) != `"n"` {
		t.Fatalf("node = %v", m)
	}
}
