package wire

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/go-faster/city"
)

func TestProcessKeyRoundTrip(t *testing.T) {
	for _, name := range []string{"node", "python3.11", "a/b", "my app", "日本語", "x.y.z", strings.Repeat("n", 300)} {
		k := NewProcessKey(name, "/usr/bin/"+name+" --flag")
		s := k.String()
		if strings.Contains(s, "/") || strings.Count(s, ".") < 1 {
			t.Errorf("key %q is not URL safe", s)
		}
		got, err := ParseProcessKey(s)
		if err != nil || got != k {
			t.Errorf("ParseProcessKey(%q) = %+v, %v; want %+v", s, got, err, k)
		}
		b, err := json.Marshal(struct{ K ProcessKey }{k})
		if err != nil {
			t.Fatal(err)
		}
		var back struct{ K ProcessKey }
		if err := json.Unmarshal(b, &back); err != nil || back.K != k {
			t.Errorf("json round trip of %q: %+v, %v", name, back.K, err)
		}
	}
}

func TestParseProcessKeyErrors(t *testing.T) {
	for _, s := range []string{"", "abc", "zz.bmFtZQ", "0123456789abcdef.", "0123456789abcdef.!!!", "123.bmFtZQ"} {
		if _, err := ParseProcessKey(s); !errors.Is(err, ErrBadProcessKey) {
			t.Errorf("ParseProcessKey(%q) error = %v, want ErrBadProcessKey", s, err)
		}
	}
}

func TestProcessKeyHashIsStable(t *testing.T) {
	// cityHash64('') in ClickHouse is 0x9ae16a3b2f90404f.
	if got := NewProcessKey("x", "").CmdHash; got != 0x9ae16a3b2f90404f {
		t.Errorf("hash of empty cmd = %#x", got)
	}
}

func TestKeyCmd(t *testing.T) {
	for in, want := range map[string]string{
		"postgres: app db 10.0.0.5(55622) idle":                      "postgres: app db 10.0.0.5",
		"postgres: app db 10.0.0.5(55623) idle in transaction":       "postgres: app db 10.0.0.5",
		"postgres: app db [local] SELECT":                            "postgres: app db [local]",
		"postgres: 16/main: app db 10.0.0.5(1) UPDATE":               "postgres: 16/main: app db 10.0.0.5",
		"postgres: walsender rep 10.0.0.9(4000) streaming 0/3000148": "postgres: walsender rep 10.0.0.9",
		"postgres: app db 10.0.0.5(55622)  \x00\x00":                 "postgres: app db 10.0.0.5",
		"postgres: checkpointer":                                     "postgres: checkpointer",
		"postgres: autovacuum launcher":                              "postgres: autovacuum launcher",
		"/usr/bin/node x.js":                                         "/usr/bin/node x.js",
		"app db 10.0.0.5(55622) idle":                                "app db 10.0.0.5(55622) idle",
		"postgres: app db host(abc) idle":                            "postgres: app db host(abc) idle",
		"postgres:":                                                  "postgres:",
		"":                                                           "",
	} {
		if got := KeyCmd(in); got != want {
			t.Errorf("KeyCmd(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestNewProcessKeyPostgres(t *testing.T) {
	titles := []string{
		"postgres: app db 10.0.0.5(55622) idle",
		"postgres: app db 10.0.0.5(55623) SELECT",
		"postgres: app db 10.0.0.5(1) idle in transaction",
	}
	want := NewProcessKey("postgres", titles[0])
	for _, c := range titles {
		if got := NewProcessKey("postgres", c); got != want {
			t.Errorf("key of %q = %v, want %v", c, got, want)
		}
	}
	if other := NewProcessKey("postgres", "postgres: app db 10.0.0.6(55622) idle"); other == want {
		t.Error("a different client host gives the same key")
	}
	if got := NewProcessKey("node", "/usr/bin/node x.js").CmdHash; got != city.CH64([]byte("/usr/bin/node x.js")) {
		t.Errorf("non-postgres hash = %d", got)
	}
}
