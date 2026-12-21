package wire

import (
	"bytes"
	"encoding/json"
)

// WithSamplerAllows adds the key samplerAllows to the JSON object of a
// node. Nil allows means unknown: the node stays as it is. An empty list
// gives [].
func WithSamplerAllows(node json.RawMessage, allows []string) json.RawMessage {
	if allows == nil {
		return node
	}
	body := bytes.TrimRight(node, " \t\r\n")
	if len(body) < 2 || body[len(body)-1] != '}' {
		return node
	}
	list, err := json.Marshal(allows)
	if err != nil {
		return node
	}
	out := make([]byte, 0, len(body)+len(list)+20)
	out = append(out, body[:len(body)-1]...)
	if len(bytes.TrimSpace(body[1:len(body)-1])) > 0 {
		out = append(out, ',')
	}
	out = append(out, `"samplerAllows":`...)
	out = append(out, list...)
	return append(out, '}')
}
