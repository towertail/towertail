package assistant

// Some models (for example DeepSeek, through a gateway) write their own
// tool-call markup as text. WithDSML finds it, hides it and changes it
// into real tool calls.
//
// Grammar:
//   - A bar is "|" (U+007C) or "｜" (U+FF5C). Each bar is read on its own,
//     so the two forms can mix.
//   - An open tag starts with "<" bar "DSML" bar. A close tag starts with
//     "</" bar "DSML" bar.
//   - Tags: function_calls (an optional wrapper), invoke name="N", and
//     parameter name="P" string="true|false".
//   - string="true": the value is a raw string. It becomes a JSON string,
//     with no trim.
//   - string="false": the value is JSON. The space around it is trimmed.
//     It must be valid.
//   - No string attribute: the value is JSON when it is valid, and a
//     string if not.
//   - White space between the tags is ignored.

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"iter"
	"log/slog"
	"strings"
	"unicode/utf8"
)

const (
	dsmlMaxBlock = 64 << 10
	dsmlMaxTag   = 256 // longest tag that the scanner waits for
	dsmlTail     = 64  // longest close tag, with a margin
	dsmlSpace    = " \t\r\n"
)

var errDSMLBroken = errors.New("assistant: the model gave broken tool-call markup")

// dsmlInvoke is one tool call in the markup. Err is set for a bad value.
// Input is then {}.
type dsmlInvoke struct {
	Name  string
	Input json.RawMessage
	Err   string
}

// dsmlDrop tells why a piece of markup was dropped.
type dsmlDrop struct {
	Reason string
	Bytes  int
}

const (
	markMiss = iota
	markPart
	markHit
)

var dsmlBars = []string{"|", "｜"}

// eatAny removes the first of alts from the start of s. It tells if it
// matched, if s is only the start of one of alts, or if it did not match.
func eatAny(s string, alts ...string) (string, int) {
	for _, a := range alts {
		if strings.HasPrefix(s, a) {
			return s[len(a):], markHit
		}
	}
	for _, a := range alts {
		if len(s) < len(a) && strings.HasPrefix(a, s) {
			return "", markPart
		}
	}
	return s, markMiss
}

// dsmlMarker reads a marker ("<" bar DSML bar, or the close form) at the
// start of s. n is its length when it matched.
func dsmlMarker(s string) (n int, closing bool, st int) {
	rest, st := eatAny(s, "<")
	if st != markHit {
		return 0, false, st
	}
	if rest == "" {
		return 0, false, markPart
	}
	if rest[0] == '/' {
		closing, rest = true, rest[1:]
	}
	for _, alts := range [][]string{dsmlBars, {"DSML"}, dsmlBars} {
		if rest, st = eatAny(rest, alts...); st != markHit {
			return 0, closing, st
		}
	}
	return len(s) - len(rest), closing, markHit
}

func isNameByte(c byte) bool { return c >= 'a' && c <= 'z' || c == '_' }

// readName reads a tag name. ok is false when the name reaches the end of s.
func readName(s string) (name string, ok bool) {
	k := 0
	for k < len(s) && isNameByte(s[k]) {
		k++
	}
	return s[:k], k < len(s)
}

// dsmlTag is one open or close tag.
type dsmlTag struct {
	closing bool
	name    string
	attrs   map[string]string
	end     int // length of the tag, with ">"
}

// readTag reads the tag at the start of s.
func readTag(s string) (dsmlTag, bool) {
	n, closing, st := dsmlMarker(s)
	if st != markHit {
		return dsmlTag{}, false
	}
	name, ok := readName(s[n:])
	if !ok {
		return dsmlTag{}, false
	}
	t := dsmlTag{closing: closing, name: name, attrs: map[string]string{}}
	i := n + len(name)
	for {
		i += len(s[i:]) - len(strings.TrimLeft(s[i:], dsmlSpace))
		if i >= len(s) {
			return dsmlTag{}, false
		}
		if s[i] == '>' {
			t.end = i + 1
			return t, true
		}
		k := i
		for k < len(s) && (isNameByte(s[k]) || s[k] == '-') {
			k++
		}
		if k == i || !strings.HasPrefix(s[k:], `="`) {
			return dsmlTag{}, false
		}
		v := strings.IndexByte(s[k+2:], '"')
		if v < 0 {
			return dsmlTag{}, false
		}
		t.attrs[s[i:k]] = s[k+2 : k+2+v]
		i = k + 2 + v + 1
	}
}

// findClose finds the close tag of name in s, from the offset from. It
// gives the start and the end of the tag, or -1.
func findClose(s, name string, from int) (start, end int) {
	for i := from; i < len(s); {
		j := strings.Index(s[i:], "</")
		if j < 0 {
			break
		}
		p := i + j
		if n, closing, st := dsmlMarker(s[p:]); st == markHit && closing && strings.HasPrefix(s[p+n:], name) {
			rest := s[p+n+len(name):]
			if t := strings.TrimLeft(rest, dsmlSpace); strings.HasPrefix(t, ">") {
				return p, p + n + len(name) + len(rest) - len(t) + 1
			}
		}
		i = p + 2
	}
	return -1, -1
}

// parseDSMLBlock reads one complete block: one invoke, or one
// function_calls wrapper with one or more invokes. It gives an error for
// a block that the caller must drop.
func parseDSMLBlock(block string) ([]dsmlInvoke, error) {
	s := strings.TrimSpace(block)
	t, ok := readTag(s)
	if !ok || t.closing {
		return nil, errors.New("dsml: no open tag")
	}
	var out []dsmlInvoke
	switch t.name {
	case "invoke":
		// Invokes can follow each other with no wrapper.
		for {
			inv, rest, err := parseInvoke(s, t)
			if err != nil {
				return nil, err
			}
			out = append(out, inv)
			if s = strings.TrimLeft(rest, dsmlSpace); s == "" {
				return out, nil
			}
			if t, ok = readTag(s); !ok || t.closing || t.name != "invoke" {
				return nil, errors.New("dsml: text after the block")
			}
		}
	case "function_calls":
		s = s[t.end:]
		for {
			s = strings.TrimLeft(s, dsmlSpace)
			it, ok := readTag(s)
			switch {
			case !ok:
				return nil, errors.New("dsml: bad tag in function_calls")
			case it.closing && it.name == "function_calls":
				if len(out) == 0 {
					return nil, errors.New("dsml: function_calls has no invoke")
				}
				if strings.TrimSpace(s[it.end:]) != "" {
					return nil, errors.New("dsml: text after the block")
				}
				return out, nil
			case it.closing || it.name != "invoke":
				return nil, fmt.Errorf("dsml: unexpected tag %q in function_calls", it.name)
			}
			inv, rest, err := parseInvoke(s, it)
			if err != nil {
				return nil, err
			}
			out, s = append(out, inv), rest
		}
	}
	return nil, fmt.Errorf("dsml: unknown tag %q", t.name)
}

// parseInvoke reads the invoke that starts at the open tag t of s. It
// gives the text after the invoke.
func parseInvoke(s string, t dsmlTag) (dsmlInvoke, string, error) {
	inv := dsmlInvoke{Name: t.attrs["name"]}
	if inv.Name == "" {
		return inv, "", errors.New("dsml: invoke has no name")
	}
	var in bytes.Buffer
	in.WriteByte('{')
	seen := map[string]bool{}
	s = s[t.end:]
	for {
		s = strings.TrimLeft(s, dsmlSpace)
		pt, ok := readTag(s)
		switch {
		case !ok:
			return inv, "", errors.New("dsml: bad tag in invoke")
		case pt.closing && pt.name == "invoke":
			if inv.Err != "" {
				inv.Input = json.RawMessage(`{}`)
			} else {
				in.WriteByte('}')
				inv.Input = json.RawMessage(in.Bytes())
			}
			return inv, s[pt.end:], nil
		case pt.closing || pt.name != "parameter":
			return inv, "", fmt.Errorf("dsml: unexpected tag %q in invoke", pt.name)
		}
		name := pt.attrs["name"]
		if name == "" {
			return inv, "", errors.New("dsml: parameter has no name")
		}
		start, end := findClose(s, "parameter", pt.end)
		if start < 0 {
			return inv, "", errors.New("dsml: parameter does not close")
		}
		raw := s[pt.end:start]
		s = s[end:]
		if inv.Err != "" {
			continue
		}
		if seen[name] {
			inv.Err = "The parameter " + name + " occurs two times."
			continue
		}
		seen[name] = true
		val, err := dsmlValue(raw, pt.attrs["string"])
		if err != "" {
			inv.Err = "The parameter " + name + " " + err
			continue
		}
		if in.Len() > 1 {
			in.WriteByte(',')
		}
		key, _ := json.Marshal(name)
		in.Write(key)
		in.WriteByte(':')
		in.Write(val)
	}
}

// dsmlValue gives the JSON of a parameter value, or the reason it fails.
func dsmlValue(raw, str string) (json.RawMessage, string) {
	trimmed := strings.TrimSpace(raw)
	switch str {
	case "true":
		return jsonString(raw), ""
	case "false":
		if !json.Valid([]byte(trimmed)) {
			return nil, "is not valid JSON."
		}
		return json.RawMessage(trimmed), ""
	}
	if json.Valid([]byte(trimmed)) {
		return json.RawMessage(trimmed), ""
	}
	return jsonString(raw), ""
}

// dsmlScanner finds markup blocks in a stream of text deltas.
type dsmlScanner struct {
	buf   string // held text
	in    bool   // inside a block
	skip  bool   // dropping the rest of a block that is too large
	end   string // tag name that closes the block
	from  int    // buf before this offset has no close tag
	limit int    // largest block; 0 means dsmlMaxBlock
}

func (s *dsmlScanner) max() int {
	if s.limit > 0 {
		return s.limit
	}
	return dsmlMaxBlock
}

// Feed adds a delta. It gives the text that is safe to show, the invokes
// of the blocks that closed, and the markup that it dropped. It holds
// back a tail that can be the start of a marker, and an incomplete rune.
func (s *dsmlScanner) Feed(delta string) (text string, invokes []dsmlInvoke, dropped []dsmlDrop) {
	s.buf += delta
	var out strings.Builder
	for s.step(&out, &invokes, &dropped) {
	}
	return out.String(), invokes, dropped
}

// step does one move of the scanner. It tells if it can move again.
func (s *dsmlScanner) step(out *strings.Builder, inv *[]dsmlInvoke, dr *[]dsmlDrop) bool {
	drop := func(reason string, n int) { *dr = append(*dr, dsmlDrop{reason, n}) }
	switch {
	case s.skip:
		if _, e := findClose(s.buf, s.end, 0); e >= 0 {
			s.buf, s.skip, s.in, s.from = s.buf[e:], false, false, 0
			return true
		}
		s.buf = s.buf[max(0, len(s.buf)-dsmlTail):]
		return false

	case s.in:
		_, e := findClose(s.buf, s.end, s.from)
		if e < 0 {
			if len(s.buf) > s.max() {
				drop("too_large", len(s.buf))
				s.skip = true
				return true
			}
			s.from = max(0, len(s.buf)-dsmlTail)
			return false
		}
		block := s.buf[:e]
		s.buf, s.in, s.from = s.buf[e:], false, 0
		if len(block) > s.max() {
			drop("too_large", len(block))
			return true
		}
		invs, err := parseDSMLBlock(block)
		if err != nil {
			drop("malformed", len(block))
			return true
		}
		*inv = append(*inv, invs...)
		return true
	}

	i := strings.IndexByte(s.buf, '<')
	if i < 0 {
		n := completeLen(s.buf)
		out.WriteString(s.buf[:n])
		s.buf = s.buf[n:]
		return false
	}
	out.WriteString(s.buf[:i])
	s.buf = s.buf[i:]
	n, closing, st := dsmlMarker(s.buf)
	switch st {
	case markMiss:
		out.WriteByte('<')
		s.buf = s.buf[1:]
		return true
	case markPart:
		return false
	}
	name, named := readName(s.buf[n:])
	if !closing && named && (name == "invoke" || name == "function_calls") {
		s.in, s.end, s.from = true, name, 0
		return true
	}
	if !closing && !named {
		// The name can still grow.
		if len(s.buf) > dsmlMaxTag {
			drop("unknown_tag", n)
			s.buf = s.buf[n:]
			return true
		}
		return false
	}
	// A close tag or an unknown tag: drop it up to ">".
	reason := "unknown_tag"
	if closing {
		reason = "stray_close"
	}
	switch j := strings.IndexByte(s.buf[n:], '>'); {
	case j >= 0:
		drop(reason, n+j+1)
		s.buf = s.buf[n+j+1:]
		return true
	case len(s.buf) > dsmlMaxTag:
		drop(reason, n)
		s.buf = s.buf[n:]
		return true
	}
	return false
}

// completeLen gives the length of s without an incomplete rune at the end.
func completeLen(s string) int {
	for i := len(s) - 1; i >= 0 && i >= len(s)-utf8.UTFMax+1; i-- {
		if utf8.RuneStart(s[i]) {
			if utf8.FullRuneInString(s[i:]) {
				return len(s)
			}
			return i
		}
	}
	return len(s)
}

// End ends the stream. A held part of a marker is plain text. A block
// that did not close is dropped.
func (s *dsmlScanner) End() (text string, dropped []dsmlDrop) {
	switch {
	case s.skip:
	case s.in:
		dropped = append(dropped, dsmlDrop{"incomplete", len(s.buf)})
	case s.buf != "":
		if _, _, st := dsmlMarker(s.buf); st == markHit {
			dropped = append(dropped, dsmlDrop{"incomplete", len(s.buf)})
		} else {
			text = s.buf
		}
	}
	*s = dsmlScanner{limit: s.limit}
	return text, dropped
}

// dsmlModel changes DSML markup in the text of a model into tool calls.
type dsmlModel struct {
	next  Model
	log   *slog.Logger
	newID func() string
}

// WithDSML gives m with the DSML adapter. Text with no markup goes through
// unchanged.
func WithDSML(m Model, log *slog.Logger) Model {
	if log == nil {
		log = slog.Default()
	}
	return &dsmlModel{next: m, log: log, newID: func() string {
		b := make([]byte, 12)
		_, _ = rand.Read(b)
		return "toolu_dsml_" + hex.EncodeToString(b)
	}}
}

// dsmlReply is the state of one model reply.
type dsmlReply struct {
	m       *dsmlModel
	known   map[string]bool
	noTools bool
	sc      dsmlScanner

	clean   strings.Builder // text given since the last native text block
	calls   []ToolCall      // calls made since the last native text block
	marked  bool            // markup seen since the last native text block
	n       int             // calls made in the reply
	dropped int             // pieces of markup dropped in the reply
	visible bool            // text that is not space was given
	native  bool            // the model gave a tool call
}

func (m *dsmlModel) Stream(ctx context.Context, r Request) iter.Seq2[Part, error] {
	return func(yield func(Part, error) bool) {
		d := &dsmlReply{m: m, known: map[string]bool{}, noTools: r.NoTools}
		for _, t := range r.Tools {
			d.known[t.Name] = true
		}
		emit := func(parts []Part) bool {
			for _, p := range parts {
				if !yield(p, nil) {
					return false
				}
			}
			return true
		}
		for p, err := range m.next.Stream(ctx, r) {
			if err != nil {
				yield(Part{}, err)
				return
			}
			switch p.Kind {
			case PartText:
				if !emit(d.feed(p.Text)) {
					return
				}
				continue
			case PartToolCall:
				d.native = true
			case PartNative:
				if nativeType(p.Native) == "text" {
					if !emit(d.flush()) {
						return
					}
					if d.marked {
						if !emit(dsmlNatives(d.clean.String(), d.calls)) {
							return
						}
					} else if !yield(p, nil) {
						return
					}
					d.clean.Reset()
					d.calls, d.marked = nil, false
					continue
				}
			case PartStop:
				if !emit(d.flush()) {
					return
				}
				if d.dropped > 0 && d.n == 0 && !d.native && !d.visible {
					yield(Part{}, &ProviderError{Err: errDSMLBroken})
					return
				}
				if d.n > 0 {
					if p.Stop == StopEnd || p.Stop == StopPause {
						p.Stop = StopToolUse
					}
					m.log.Info("assistant: dsml tool calls", "calls", d.n)
				}
			}
			if !yield(p, nil) {
				return
			}
		}
	}
}

func nativeType(raw json.RawMessage) string {
	var h struct {
		Type string `json:"type"`
	}
	_ = json.Unmarshal(raw, &h)
	return h.Type
}

func (d *dsmlReply) feed(delta string) []Part {
	text, invs, drops := d.sc.Feed(delta)
	return d.parts(text, invs, drops)
}

func (d *dsmlReply) flush() []Part {
	text, drops := d.sc.End()
	return d.parts(text, nil, drops)
}

func (d *dsmlReply) parts(text string, invs []dsmlInvoke, drops []dsmlDrop) []Part {
	var out []Part
	if text != "" {
		out = append(out, Part{Kind: PartText, Text: text})
		d.clean.WriteString(text)
		d.visible = d.visible || strings.TrimSpace(text) != ""
	}
	if len(invs)+len(drops) > 0 {
		d.marked = true
	}
	for _, dr := range drops {
		d.dropped++
		d.m.log.Warn("assistant: dsml markup dropped", "reason", dr.Reason, "bytes", dr.Bytes)
	}
	for _, iv := range invs {
		reason := ""
		switch {
		case d.noTools:
			reason = "no_tools"
		case !d.known[iv.Name]:
			reason = "unknown_tool"
		}
		if reason != "" {
			d.dropped++
			d.m.log.Warn("assistant: dsml markup dropped", "reason", reason, "tool", iv.Name)
			continue
		}
		c := ToolCall{ID: d.m.newID(), Name: iv.Name, Input: iv.Input, Err: iv.Err}
		d.calls = append(d.calls, c)
		d.n++
		out = append(out, Part{Kind: PartToolCall, Call: &c})
	}
	return out
}

// dsmlNatives gives the native blocks of a reply: the clean text, then one
// tool_use block for each call.
func dsmlNatives(text string, calls []ToolCall) []Part {
	var out []Part
	if strings.TrimSpace(text) != "" {
		b, _ := json.Marshal(struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}{"text", text})
		out = append(out, Part{Kind: PartNative, Native: b})
	}
	for _, c := range calls {
		input := c.Input
		if c.Err != "" || len(input) == 0 {
			input = json.RawMessage(`{}`)
		}
		b, _ := json.Marshal(struct {
			Type  string          `json:"type"`
			ID    string          `json:"id"`
			Name  string          `json:"name"`
			Input json.RawMessage `json:"input"`
		}{"tool_use", c.ID, c.Name, input})
		out = append(out, Part{Kind: PartNative, Native: b})
	}
	return out
}
