package wire

import "testing"

func TestWithSamplerAllows(t *testing.T) {
	for _, tc := range []struct {
		node   string
		allows []string
		want   string
	}{
		{`{"id":"a"}`, nil, `{"id":"a"}`},
		{`{"id":"a"}`, []string{}, `{"id":"a","samplerAllows":[]}`},
		{`{"id":"a"}` + "\n", []string{"control"}, `{"id":"a","samplerAllows":["control"]}`},
		{`{}`, []string{"disk_scan"}, `{"samplerAllows":["disk_scan"]}`},
		{`null`, []string{"control"}, `null`},
	} {
		if got := string(WithSamplerAllows([]byte(tc.node), tc.allows)); got != tc.want {
			t.Errorf("%s %v: got %s", tc.node, tc.allows, got)
		}
	}
}
