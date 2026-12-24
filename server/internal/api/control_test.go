package api

import (
	"net/http"
	"testing"
)

// An unsigned stop of an old app reaches no host.
func TestKillProcessAppTooOld(t *testing.T) {
	e := newScanEnv(t)
	for _, q := range []string{"pid=42", "pid=42&tree=1&start_ts=2026-05-01T09:00:00Z", ""} {
		rec := e.do(http.MethodPost, "/v1/nodes/"+e.on.String()+"/kill-process?"+q, e.user, nil)
		wantErrorCode(t, rec, http.StatusGone, "app_too_old")
	}
	wantCode(t, e.do(http.MethodGet, "/v1/control/next", e.samplerOn, nil), http.StatusNoContent)
}
