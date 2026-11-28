package assistant

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strconv"
	"strings"
	"testing"
	"unicode/utf8"
)

const (
	alertsInput  = `{"host":"top","range":"24h","state":"all","kind":["health"],"limit":30,"sort":"start"}`
	metricsInput = `{"host":"top","metrics":["load_1","cpu","psi_cpu","procs"],"range":"24h"}`
)

// dsmlTagText writes a tag with the given bars.
func dsmlTagText(bar, name, attrs string, closing bool) string {
	open := "<"
	if closing {
		open = "</"
	}
	return open + bar + "DSML" + bar + name + attrs + ">"
}

func dsmlParam(bar, name, str, val string) string {
	return dsmlTagText(bar, "parameter", ` name="`+name+`" string="`+str+`"`, false) + val + dsmlTagText(bar, "parameter", "", true)
}

func dsmlAlerts(bar string) string {
	return dsmlTagText(bar, "invoke", ` name="alerts"`, false) +
		dsmlParam(bar, "host", "true", "top") + dsmlParam(bar, "range", "true", "24h") +
		dsmlParam(bar, "state", "true", "all") + dsmlParam(bar, "kind", "false", `["health"]`) +
		dsmlParam(bar, "limit", "false", "30") + dsmlParam(bar, "sort", "true", "start") +
		dsmlTagText(bar, "invoke", "", true)
}

func dsmlMetrics(bar string) string {
	return dsmlTagText(bar, "invoke", ` name="host_metrics"`, false) +
		dsmlParam(bar, "host", "true", "top") +
		dsmlParam(bar, "metrics", "false", `["load_1","cpu","psi_cpu","procs"]`) +
		dsmlParam(bar, "range", "true", "24h") +
		dsmlTagText(bar, "invoke", "", true)
}

// dsmlShot is the markup of the bug report.
func dsmlShot(bar string) string { return dsmlAlerts(bar) + dsmlMetrics(bar) }

func dsmlWrapped(bar string) string {
	return dsmlTagText(bar, "function_calls", "", false) + "\n" + dsmlAlerts(bar) + "\n" + dsmlMetrics(bar) + "\n" + dsmlTagText(bar, "function_calls", "", true)
}

func checkShotInvokes(t *testing.T, got []dsmlInvoke) {
	t.Helper()
	if len(got) != 2 || got[0].Name != "alerts" || got[1].Name != "host_metrics" {
		t.Fatalf("invokes %+v", got)
	}
	if !jsonEqual(got[0].Input, alertsInput) || !jsonEqual(got[1].Input, metricsInput) {
		t.Fatalf("inputs %s %s", got[0].Input, got[1].Input)
	}
	if got[0].Err != "" || got[1].Err != "" {
		t.Fatalf("errors %+v", got)
	}
}

func TestParseDSMLBlock(t *testing.T) {
	const fw = "｜"
	mixed := strings.Replace(dsmlShot("|"), "|", fw, 7)
	t.Run("ascii", func(t *testing.T) {
		got, err := parseDSMLBlock(dsmlShot("|"))
		if err != nil {
			t.Fatal(err)
		}
		checkShotInvokes(t, got)
	})
	t.Run("fullwidth", func(t *testing.T) {
		got, err := parseDSMLBlock(dsmlShot(fw))
		if err != nil {
			t.Fatal(err)
		}
		checkShotInvokes(t, got)
	})
	t.Run("mixed bars", func(t *testing.T) {
		if !strings.Contains(mixed, fw) || !strings.Contains(mixed, "|") {
			t.Fatal("bad fixture")
		}
		got, err := parseDSMLBlock(mixed)
		if err != nil {
			t.Fatal(err)
		}
		checkShotInvokes(t, got)
	})
	t.Run("wrapper", func(t *testing.T) {
		got, err := parseDSMLBlock(dsmlWrapped("|"))
		if err != nil {
			t.Fatal(err)
		}
		checkShotInvokes(t, got)
	})
	t.Run("raw string", func(t *testing.T) {
		val := "  a b\nc  "
		got, err := parseDSMLBlock(dsmlTagText("|", "invoke", ` name="x"`, false) + dsmlParam("|", "q", "true", val) + dsmlTagText("|", "invoke", "", true))
		if err != nil || len(got) != 1 {
			t.Fatalf("%v %+v", err, got)
		}
		var in map[string]string
		if err := json.Unmarshal(got[0].Input, &in); err != nil || in["q"] != val {
			t.Fatalf("input %s", got[0].Input)
		}
	})
	t.Run("no string attribute", func(t *testing.T) {
		b := dsmlTagText("|", "invoke", ` name="x"`, false) +
			dsmlTagText("|", "parameter", ` name="n"`, false) + " 5 " + dsmlTagText("|", "parameter", "", true) +
			dsmlTagText("|", "parameter", ` name="s"`, false) + "top" + dsmlTagText("|", "parameter", "", true) +
			dsmlTagText("|", "invoke", "", true)
		got, err := parseDSMLBlock(b)
		if err != nil || len(got) != 1 || !jsonEqual(got[0].Input, `{"n":5,"s":"top"}`) {
			t.Fatalf("%v %+v", err, got)
		}
	})
	t.Run("bad json", func(t *testing.T) {
		got, err := parseDSMLBlock(dsmlTagText("|", "invoke", ` name="x"`, false) + dsmlParam("|", "k", "false", "[1,") + dsmlTagText("|", "invoke", "", true))
		if err != nil || len(got) != 1 || got[0].Err == "" || string(got[0].Input) != "{}" {
			t.Fatalf("%v %+v", err, got)
		}
	})
	t.Run("duplicate parameter", func(t *testing.T) {
		got, err := parseDSMLBlock(dsmlTagText("|", "invoke", ` name="x"`, false) + dsmlParam("|", "k", "true", "a") + dsmlParam("|", "k", "true", "b") + dsmlTagText("|", "invoke", "", true))
		if err != nil || len(got) != 1 || got[0].Err == "" || string(got[0].Input) != "{}" {
			t.Fatalf("%v %+v", err, got)
		}
	})
	for name, b := range map[string]string{
		"no name":     dsmlTagText("|", "invoke", "", false) + dsmlTagText("|", "invoke", "", true),
		"unknown tag": "<|DSML|foo>x</|DSML|foo>",
		"bad nesting": dsmlTagText("|", "invoke", ` name="x"`, false) + dsmlTagText("|", "function_calls", "", true),
		"no close":    dsmlTagText("|", "invoke", ` name="x"`, false) + dsmlTagText("|", "parameter", ` name="a"`, false) + "v",
		"stray text":  dsmlTagText("|", "invoke", ` name="x"`, false) + "hello" + dsmlTagText("|", "invoke", "", true),
	} {
		t.Run(name, func(t *testing.T) {
			if got, err := parseDSMLBlock(b); err == nil {
				t.Fatalf("no error: %+v", got)
			}
		})
	}
}

type scanResult struct {
	text    string
	invokes []dsmlInvoke
	dropped []dsmlDrop
}

// scan runs a scanner over the pieces and ends it. It checks each text
// piece.
func scan(t *testing.T, limit int, pieces ...string) scanResult {
	t.Helper()
	sc := dsmlScanner{limit: limit}
	var res scanResult
	var text strings.Builder
	check := func(s string) {
		if !utf8.ValidString(s) || strings.Contains(s, "DSML") {
			t.Fatalf("bad text piece %q", s)
		}
		text.WriteString(s)
	}
	for _, p := range pieces {
		s, inv, dr := sc.Feed(p)
		check(s)
		res.invokes = append(res.invokes, inv...)
		res.dropped = append(res.dropped, dr...)
	}
	s, dr := sc.End()
	check(s)
	res.dropped = append(res.dropped, dr...)
	res.text = text.String()
	return res
}

func TestDSMLScanner(t *testing.T) {
	big := dsmlTagText("|", "invoke", ` name="x"`, false) + dsmlParam("|", "q", "true", strings.Repeat("a", 500)) + dsmlTagText("|", "invoke", "", true)
	cases := []struct {
		name    string
		in      string
		limit   int
		text    string
		invokes int
		dropped []string
	}{
		{name: "screenshot", in: dsmlShot("|"), invokes: 2},
		{name: "text around", in: "Let me look.\n" + dsmlShot("|") + "Done.", text: "Let me look.\nDone.", invokes: 2},
		{name: "fullwidth", in: dsmlShot("｜"), invokes: 2},
		{name: "wrapper", in: dsmlWrapped("｜"), invokes: 2},
		{name: "plain angle", in: "load < 2 and <b>x</b> and <|D" + "ata", text: "load < 2 and <b>x</b> and <|Data"},
		{name: "partial block", in: `Check.<|DSML|invoke name="alerts"><|DSML|parameter`, text: "Check.", dropped: []string{"incomplete"}},
		{name: "partial marker", in: "a <｜DS", text: "a <｜DS"},
		{name: "stray close", in: "x</|DSML|invoke>y", text: "xy", dropped: []string{"stray_close"}},
		{name: "unknown tag", in: "x<|DSML|foo>y", text: "xy", dropped: []string{"unknown_tag"}},
		{name: "malformed", in: "x<|DSML|invoke>z</|DSML|invoke>y", text: "xy", dropped: []string{"malformed"}},
		{name: "too large", in: "a" + big + "b", limit: 200, text: "ab", dropped: []string{"too_large"}},
		{name: "unicode", in: "é ✓ ｜ <｜x " + dsmlShot("｜") + " ü", text: "é ✓ ｜ <｜x  ü", invokes: 2},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			check := func(mode string, r scanResult) {
				if r.text != tc.text || len(r.invokes) != tc.invokes || len(r.dropped) != len(tc.dropped) {
					t.Fatalf("%s: text %q invokes %d dropped %v, want %q %d %v", mode, r.text, len(r.invokes), r.dropped, tc.text, tc.invokes, tc.dropped)
				}
				for i, d := range r.dropped {
					if d.Reason != tc.dropped[i] {
						t.Fatalf("%s: dropped %v, want %v", mode, r.dropped, tc.dropped)
					}
				}
			}
			check("one delta", scan(t, tc.limit, tc.in))
			for i := 0; i <= len(tc.in); i++ {
				check("split "+strconv.Itoa(i), scan(t, tc.limit, tc.in[:i], tc.in[i:]))
			}
			var bytes []string
			for i := 0; i < len(tc.in); i++ {
				bytes = append(bytes, tc.in[i:i+1])
			}
			check("bytes", scan(t, tc.limit, bytes...))
		})
	}
}

func TestDSMLScannerInvokeValues(t *testing.T) {
	r := scan(t, 0, "Let me look.\n", dsmlShot("｜"), "Done.")
	checkShotInvokes(t, r.invokes)
}

func TestDSMLScannerLargeBlock(t *testing.T) {
	big := dsmlTagText("|", "invoke", ` name="x"`, false) + dsmlParam("|", "q", "true", strings.Repeat("a", dsmlMaxBlock)) + dsmlTagText("|", "invoke", "", true)
	r := scan(t, 0, "a", big, "b")
	if r.text != "ab" || len(r.invokes) != 0 || len(r.dropped) != 1 || r.dropped[0].Reason != "too_large" {
		t.Fatalf("%q %d %v", r.text, len(r.invokes), r.dropped)
	}
	// One byte at a time, with the skip state.
	var parts []string
	for _, c := range "a" + big + "b" {
		parts = append(parts, string(c))
	}
	if r := scan(t, 0, parts...); r.text != "ab" || len(r.dropped) != 1 {
		t.Fatalf("%q %v", r.text, r.dropped)
	}
}

// dsmlEnv makes a request that knows two tools.
func dsmlRequest() Request {
	return Request{Tools: []ToolDef{{Name: "alerts"}, {Name: "host_metrics"}}}
}

func dsmlModelOf(rounds ...round) *dsmlModel {
	m := WithDSML(&scripted{rounds: rounds}, nil).(*dsmlModel)
	n := 0
	m.newID = func() string { n++; return "d" + strconv.Itoa(n) }
	return m
}

func nativeOf(t *testing.T, p Part) (typ, id, text string) {
	t.Helper()
	if p.Kind != PartNative {
		t.Fatalf("not a native part: %+v", p)
	}
	j := parse(string(p.Native))
	return j.get("type").str(), j.get("id").str(), j.get("text").str()
}

// deltas cuts s into n pieces at rune borders.
func deltas(s string, n int) []Part {
	rs := []rune(s)
	var out []Part
	step := (len(rs) + n - 1) / n
	for i := 0; i < len(rs); i += step {
		out = append(out, txt(string(rs[i:min(i+step, len(rs))])))
	}
	return out
}

func natText(s string) Part {
	b, _ := json.Marshal(map[string]string{"type": "text", "text": s})
	return Part{Kind: PartNative, Native: b}
}

func runParts(m Model, r Request) ([]Part, error) {
	var parts []Part
	for p, err := range m.Stream(context.Background(), r) {
		if err != nil {
			return parts, err
		}
		parts = append(parts, p)
	}
	return parts, nil
}

func TestDSMLModelMakesToolCalls(t *testing.T) {
	shot := dsmlShot("｜")
	parts := append(deltas(shot, 7), natText(shot), stop(StopEnd, 5, 6))
	got, err := runParts(dsmlModelOf(round{parts: parts}), dsmlRequest())
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 5 {
		t.Fatalf("parts %+v", got)
	}
	for i, want := range []string{"d1:alerts", "d2:host_metrics"} {
		if p := got[i]; p.Kind != PartToolCall || p.Call.ID+":"+p.Call.Name != want {
			t.Fatalf("part %d: %+v", i, p)
		}
	}
	if !jsonEqual(got[0].Call.Input, alertsInput) || !jsonEqual(got[1].Call.Input, metricsInput) {
		t.Fatalf("inputs %s %s", got[0].Call.Input, got[1].Call.Input)
	}
	for i, id := range []string{"d1", "d2"} {
		if typ, got, _ := nativeOf(t, got[2+i]); typ != "tool_use" || got != id {
			t.Fatalf("native %d: %s", i, got)
		}
	}
	if got[4].Kind != PartStop || got[4].Stop != StopToolUse || got[4].Usage.Output != 6 {
		t.Fatalf("stop %+v", got[4])
	}
	for _, p := range got {
		if strings.Contains(p.Text+string(p.Native), "DSML") {
			t.Fatalf("markup in %+v", p)
		}
	}
}

func TestDSMLModelTextAroundCalls(t *testing.T) {
	raw := "Let me look.\n" + dsmlShot("|") + "Done."
	got, err := runParts(dsmlModelOf(round{parts: []Part{txt("Let me look.\n"), txt(dsmlShot("|")), txt("Done."), natText(raw), stop(StopEnd, 1, 1)}}), dsmlRequest())
	if err != nil {
		t.Fatal(err)
	}
	var kinds []string
	var text string
	for _, p := range got {
		kinds = append(kinds, string(p.Kind))
		text += p.Text
	}
	if text != "Let me look.\nDone." {
		t.Fatalf("text %q", text)
	}
	n := slices.IndexFunc(got, func(p Part) bool { return p.Kind == PartNative })
	if typ, _, tx := nativeOf(t, got[n]); typ != "text" || tx != "Let me look.\nDone." {
		t.Fatalf("native text %s", got[n].Native)
	}
	if typ, id, _ := nativeOf(t, got[n+1]); typ != "tool_use" || id != "d1" {
		t.Fatalf("native %s", got[n+1].Native)
	}
	if typ, id, _ := nativeOf(t, got[n+2]); typ != "tool_use" || id != "d2" {
		t.Fatalf("native %s", got[n+2].Native)
	}
	if last := got[len(got)-1]; last.Stop != StopToolUse {
		t.Fatalf("kinds %v", kinds)
	}
}

func TestDSMLModelUnknownTool(t *testing.T) {
	drop := strings.ReplaceAll(dsmlMetrics("|"), "host_metrics", "drop_tables")
	r := Request{Tools: []ToolDef{{Name: "alerts"}}}
	raw := dsmlAlerts("|") + drop
	got, err := runParts(dsmlModelOf(round{parts: []Part{txt(raw), natText(raw), stop(StopEnd, 1, 1)}}), r)
	if err != nil {
		t.Fatal(err)
	}
	var calls, natives int
	for _, p := range got {
		if strings.Contains(p.Text+string(p.Native), "drop_tables") {
			t.Fatalf("unknown tool in %+v", p)
		}
		switch p.Kind {
		case PartToolCall:
			calls++
			if p.Call.Name != "alerts" {
				t.Fatalf("call %+v", p.Call)
			}
		case PartNative:
			natives++
		}
	}
	if calls != 1 || natives != 1 {
		t.Fatalf("calls %d natives %d", calls, natives)
	}
	if got[len(got)-1].Stop != StopToolUse {
		t.Fatalf("stop %+v", got[len(got)-1])
	}
}

func TestDSMLModelNoTools(t *testing.T) {
	r := dsmlRequest()
	r.NoTools = true
	got, err := runParts(dsmlModelOf(round{parts: []Part{txt("Summary."), txt(dsmlShot("|")), stop(StopEnd, 1, 1)}}), r)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0].Kind != PartText || got[0].Text != "Summary." || got[1].Kind != PartStop || got[1].Stop != StopEnd {
		t.Fatalf("parts %+v", got)
	}
	_, err = runParts(dsmlModelOf(round{parts: []Part{txt(dsmlShot("|")), stop(StopEnd, 1, 1)}}), r)
	var pe *ProviderError
	if !errors.As(err, &pe) || !errors.Is(err, errDSMLBroken) {
		t.Fatalf("error %v", err)
	}
}

func TestDSMLModelPassThrough(t *testing.T) {
	in := []Part{
		txt("Let me "), txt("check."),
		natText("Let me check."),
		call("toolu_01", "alerts", `{"range":"30d"}`),
		{Kind: PartNative, Native: json.RawMessage(`{"type":"tool_use","id":"toolu_01","name":"alerts","input":{"range":"30d"}}`)},
		stop(StopToolUse, 3, 4),
	}
	got, err := runParts(dsmlModelOf(round{parts: in}), dsmlRequest())
	if err != nil {
		t.Fatal(err)
	}
	a, _ := json.Marshal(in)
	b, _ := json.Marshal(got)
	if string(a) != string(b) {
		t.Fatalf("parts changed:\n%s\n%s", a, b)
	}
}

func TestDSMLModelKeepsMaxTokens(t *testing.T) {
	got, err := runParts(dsmlModelOf(round{parts: []Part{txt(dsmlShot("|")), stop(StopMaxTokens, 1, 1)}}), dsmlRequest())
	if err != nil {
		t.Fatal(err)
	}
	if last := got[len(got)-1]; last.Stop != StopMaxTokens {
		t.Fatalf("stop %+v", last)
	}
}

func TestDSMLModelBrokenOnly(t *testing.T) {
	_, err := runParts(dsmlModelOf(round{parts: []Part{txt(`<|DSML|invoke name="alerts"><|DSML|parameter`), stop(StopEnd, 1, 1)}}), dsmlRequest())
	var pe *ProviderError
	if !errors.As(err, &pe) || !errors.Is(err, errDSMLBroken) {
		t.Fatalf("error %v", err)
	}
}

func TestDSMLModelPassesErrors(t *testing.T) {
	boom := errors.New("boom")
	_, err := runParts(dsmlModelOf(round{parts: []Part{txt("a")}, err: boom}), dsmlRequest())
	if !errors.Is(err, boom) {
		t.Fatalf("error %v", err)
	}
}
