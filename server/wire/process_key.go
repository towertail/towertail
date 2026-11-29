package wire

import (
	"encoding/base64"
	"errors"
	"fmt"
	"strconv"
	"strings"

	"github.com/go-faster/city"
)

// ErrBadProcessKey is the error for a text that is not a process key.
var ErrBadProcessKey = errors.New("wire: bad process key")

// ProcessKey names a process across samples and rollups: the name and
// the ClickHouse cityHash64 of KeyCmd(cmd).
type ProcessKey struct {
	Name    string
	CmdHash uint64
}

// NewProcessKey makes the key of a process name and command.
func NewProcessKey(name, cmd string) ProcessKey {
	return ProcessKey{Name: name, CmdHash: CmdHash(cmd)}
}

// CmdHash is the value of ProcessKey.CmdHash and of the column
// procs_topn.cmd_hash. It equals the ClickHouse cityHash64 of KeyCmd(cmd).
func CmdHash(cmd string) uint64 {
	return city.CH64([]byte(KeyCmd(cmd)))
}

const postgresPrefix = "postgres: "

// KeyCmd gives the text that the key hashes. A postgres backend title
// changes with the state and the client port. So the text keeps the
// fields up to the client address, without the port. Any other cmd is
// unchanged.
func KeyCmd(cmd string) string {
	rest, ok := strings.CutPrefix(cmd, postgresPrefix)
	if !ok {
		return cmd
	}
	fields := strings.Split(strings.TrimRight(rest, " \x00"), " ")
	for i, f := range fields {
		if f == "[local]" {
			return postgresPrefix + strings.Join(fields[:i+1], " ")
		}
		if host, ok := cutPort(f); ok {
			fields[i] = host
			return postgresPrefix + strings.Join(fields[:i+1], " ")
		}
	}
	return cmd
}

// cutPort splits "host(digits)" into the host.
func cutPort(f string) (string, bool) {
	host, port, ok := strings.Cut(f, "(")
	if !ok || host == "" || len(port) < 2 || !strings.HasSuffix(port, ")") {
		return "", false
	}
	for _, r := range port[:len(port)-1] {
		if r < '0' || r > '9' {
			return "", false
		}
	}
	return host, true
}

// ParseProcessKey reads the text form of a key.
func ParseProcessKey(s string) (ProcessKey, error) {
	hash, name, ok := strings.Cut(s, ".")
	if !ok || len(hash) != 16 || name == "" {
		return ProcessKey{}, ErrBadProcessKey
	}
	h, err := strconv.ParseUint(hash, 16, 64)
	if err != nil {
		return ProcessKey{}, fmt.Errorf("%w: hash", ErrBadProcessKey)
	}
	raw, err := base64.RawURLEncoding.DecodeString(name)
	if err != nil || len(raw) == 0 {
		return ProcessKey{}, fmt.Errorf("%w: name", ErrBadProcessKey)
	}
	return ProcessKey{Name: string(raw), CmdHash: h}, nil
}

// String gives "<16 hex digits of CmdHash>.<base64url(Name), no padding>".
// The text has no "/" and always one ".".
func (k ProcessKey) String() string {
	return fmt.Sprintf("%016x.%s", k.CmdHash, base64.RawURLEncoding.EncodeToString([]byte(k.Name)))
}

func (k ProcessKey) MarshalText() ([]byte, error) { return []byte(k.String()), nil }

func (k *ProcessKey) UnmarshalText(b []byte) error {
	v, err := ParseProcessKey(string(b))
	if err != nil {
		return err
	}
	*k = v
	return nil
}
