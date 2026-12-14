package alerter

import (
	"strings"
	"testing"
	"time"

	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

func nfsReading(log bool, sources ...schema.NFSSource) Reading {
	r := quiet()
	r.Health = brief(func(h *wire.HealthBrief) { h.NFS = &schema.NFSInfo{WindowS: 600, Log: log, Sources: sources} })
	return r
}

var orbStorm = schema.NFSSource{Source: "OrbStack", MountsPerH: 1408, ResetsPerH: 1402}

func (v *rulesEnv) stored(metric string) []string {
	var out []string
	for _, e := range v.st.events {
		if e.Metric == metric {
			out = append(out, e.Tint+" "+e.Payload)
		}
	}
	return out
}

func TestEvaluateNFSOpensAfterSustain(t *testing.T) {
	v := newRulesEnv(sustained())
	r := nfsReading(true, orbStorm)
	v.feed(r, 30*time.Second, 11) // 0..300 s
	if got := v.events("nfs"); len(got) != 0 {
		t.Fatalf("at 300 s: %+v", got)
	}
	v.feed(r, 30*time.Second, 11) // 300..600 s
	got := v.events("nfs")
	if len(got) != 1 || got[0].Tint != "critical" || !got[0].Notify || got[0].Kind != "threshold_crossed" {
		t.Fatalf("at 600 s: %+v", got)
	}
	if want := "mbp: NFS server drops connections (OrbStack)"; !strings.HasSuffix(got[0].Title, "NFS server drops connections (OrbStack)") {
		t.Errorf("title = %q, want %q", got[0].Title, want)
	}
	if want := "1,402 resets/h, 1,408 mounts/h from OrbStack"; got[0].Text != want {
		t.Errorf("text = %q, want %q", got[0].Text, want)
	}
	stored := v.stored("nfs/OrbStack")
	if len(stored) != 1 || !strings.Contains(stored[0], `"source":"OrbStack"`) || !strings.Contains(stored[0], `"resets_per_h":1402`) ||
		!strings.Contains(stored[0], `"mounts_per_h":1408`) {
		t.Errorf("stored = %v", stored)
	}
	if n := v.n.wait(1); len(n) != 1 || n[0].Metric != "nfs" || n[0].Instance != "OrbStack" {
		t.Errorf("notifications = %+v", n)
	}
	if got := v.events("health"); len(got) != 0 {
		t.Errorf("health events: %+v", got)
	}
}

func TestEvaluateNFSWarnThenRecovers(t *testing.T) {
	v := newRulesEnv(sustained())
	warn := nfsReading(true, schema.NFSSource{Source: "nas", MountsPerH: 150, ResetsPerH: 2})
	v.feed(warn, 30*time.Second, 22)
	if got := v.events("nfs"); len(got) != 1 || got[0].Tint != "warn" {
		t.Fatalf("warn: %+v", got)
	}
	v.feed(nfsReading(true, schema.NFSSource{Source: "nas", MountsPerH: 1}), 30*time.Second, 22)
	got := v.events("nfs")
	if len(got) != 2 || got[1].Tint != "ok" || !strings.HasSuffix(got[1].Title, "NFS server nas is stable again") {
		t.Fatalf("recovery: %+v", got)
	}
}

func TestEvaluateNFSNoLogUsesMounts(t *testing.T) {
	v := newRulesEnv(sustained())
	v.feed(nfsReading(false, schema.NFSSource{Source: "OrbStack", MountsPerH: 20, ResetsPerH: 500}), 30*time.Second, 22)
	if got := v.events("nfs"); len(got) != 0 {
		t.Fatalf("resets with no log reader opened an alert: %+v", got)
	}
}

func TestEvaluateNFSClosesWhenSourceGoes(t *testing.T) {
	v := newRulesEnv(sustained())
	v.feed(nfsReading(true, orbStorm), 30*time.Second, 21)
	if got := v.events("nfs"); len(got) != 1 {
		t.Fatalf("open: %+v", got)
	}
	gone := quiet()
	gone.Health = brief(func(*wire.HealthBrief) {})
	v.clock.advance(30 * time.Second)
	v.feed(gone, 30*time.Second, 3) // 60 s with no nfs block
	if got := v.events("nfs"); len(got) != 1 {
		t.Fatalf("after 60 s: %+v", got)
	}
	v.feed(gone, 30*time.Second, 21) // up to 660 s
	got := v.events("nfs")
	if len(got) != 2 || got[1].Tint != "ok" || !strings.Contains(got[1].Text, "OrbStack") {
		t.Fatalf("after 600 s: %+v", got)
	}
	v.feed(gone, 30*time.Second, 5)
	if len(v.e.nfsSources) != 0 {
		t.Errorf("sources kept: %v", v.e.nfsSources)
	}
}

func TestEvaluateNFSMuteClosesQuietly(t *testing.T) {
	v := newRulesEnv(sustained())
	r := nfsReading(true, orbStorm)
	v.feed(r, 30*time.Second, 21)
	v.node.MutedSignals = store.MutedSignals{store.MetricNFSMounts, store.MetricNFSResets}
	v.clock.advance(30 * time.Second)
	v.feed(r, 30*time.Second, 2)
	got := v.events("nfs")
	if len(got) != 2 || got[1].Tint != "ok" || got[1].Notify {
		t.Fatalf("events: %+v", got)
	}
	if s := v.stored("nfs/OrbStack"); len(s) != 2 || !strings.Contains(s[1], `"reason":"muted"`) {
		t.Errorf("stored = %v", s)
	}
}

func crashReading(n int) Reading {
	r := quiet()
	r.Health = brief(func(h *wire.HealthBrief) {
		h.Crashes = &schema.CrashInfo{Panics7d: n}
		if n > 0 {
			h.Crashes.Panics = []schema.PanicReport{{
				TS: "2026-12-14T06:28:38Z", Message: "Some one has grabbed a ref", Kext: "com.apple.filesystems.nfs", Incident: "ABC",
			}}
		}
	})
	return r
}

func TestEvaluatePanics(t *testing.T) {
	v := newRulesEnv(sustained())
	v.feed(crashReading(0), 10*time.Second, 3)
	if got := v.events("kernel_panics"); len(got) != 0 {
		t.Fatalf("no panic: %+v", got)
	}
	v.feed(crashReading(1), 10*time.Second, 3)
	got := v.events("kernel_panics")
	if len(got) != 1 || got[0].Tint != "warn" || !got[0].Notify || !strings.Contains(got[0].Text, "com.apple.filesystems.nfs") {
		t.Fatalf("one panic: %+v", got)
	}
	if !strings.HasSuffix(got[0].Title, ": kernel panic") {
		t.Errorf("title = %q", got[0].Title)
	}
	if s := v.stored("kernel_panics"); len(s) != 1 || !strings.Contains(s[0], `"incident":"ABC"`) || !strings.Contains(s[0], `"kext":"com.apple.filesystems.nfs"`) {
		t.Errorf("stored = %v", s)
	}
	v.feed(crashReading(2), 10*time.Second, 2)
	if got := v.events("kernel_panics"); len(got) != 2 || got[1].Tint != "critical" {
		t.Fatalf("two panics: %+v", got)
	}
	v.feed(crashReading(0), 10*time.Second, 2)
	if got := v.events("kernel_panics"); len(got) != 3 || got[2].Tint != "ok" {
		t.Fatalf("closed: %+v", got)
	}
}

func TestEvaluatePanicsFirstSampleAlerts(t *testing.T) {
	v := newRulesEnv(sustained())
	v.feed(crashReading(1), 10*time.Second, 2)
	if got := v.events("kernel_panics"); len(got) != 1 || got[0].Tint != "warn" {
		t.Fatalf("events: %+v", got)
	}
}

func TestEvaluatePanicsMutedClosesQuietly(t *testing.T) {
	v := newRulesEnv(sustained())
	v.feed(crashReading(1), 10*time.Second, 2)
	v.node.MutedSignals = store.MutedSignals{store.MetricKernelPanics}
	v.feed(crashReading(1), 10*time.Second, 2)
	if got := v.events("kernel_panics"); len(got) != 2 || got[1].Tint != "ok" || got[1].Notify {
		t.Fatalf("events: %+v", got)
	}
}

func TestHealthAlertSkipsOwnAlertChecks(t *testing.T) {
	v := newRulesEnv(sustained())
	r := nfsReading(true, orbStorm)
	r.Health.Crashes = &schema.CrashInfo{Panics7d: 2}
	v.feed(r, 10*time.Second, 70) // 10 min, longer than the health sustain time
	if got := v.events("health"); len(got) != 0 {
		t.Fatalf("health events: %+v", got)
	}
	if len(v.events("nfs")) != 1 || len(v.events("kernel_panics")) != 1 {
		t.Errorf("own alerts: nfs %+v, panics %+v", v.events("nfs"), v.events("kernel_panics"))
	}
	if got := healthMuteSig(store.MutedSignals{store.MetricNFSMounts, store.MetricKernelPanics, store.MetricProcs}); got != "procs" {
		t.Errorf("healthMuteSig = %q, want procs", got)
	}
}

func TestNFSUsesHealthNotifyLevel(t *testing.T) {
	s := sustained()
	s.Alerts.Health = store.AlertRule{SustainSeconds: 300, Notify: store.NotifyCritical}
	v := newRulesEnv(s)
	v.feed(nfsReading(true, schema.NFSSource{Source: "nas", MountsPerH: 150}), 30*time.Second, 22)
	got := v.events("nfs")
	if len(got) != 1 || got[0].Tint != "warn" || got[0].Notify {
		t.Fatalf("warn with level critical: %+v", got)
	}
}
