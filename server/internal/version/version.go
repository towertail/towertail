package version

import (
	"strconv"
	"strings"
)

// Version is injected via -ldflags at build time.
var Version = "dev"

// SHA is the short commit SHA, injected via -ldflags at build time.
var SHA = "unknown"

// Parse reads MAJOR.MINOR.PATCH. It ignores a "v" prefix and a "-" or "+"
// suffix.
func Parse(v string) (out [3]int, ok bool) {
	v = strings.TrimPrefix(strings.TrimSpace(v), "v")
	if i := strings.IndexAny(v, "-+"); i >= 0 {
		v = v[:i]
	}
	parts := strings.Split(v, ".")
	if len(parts) != 3 {
		return out, false
	}
	for i, p := range parts {
		n, err := strconv.Atoi(p)
		if err != nil || n < 0 {
			return out, false
		}
		out[i] = n
	}
	return out, true
}
