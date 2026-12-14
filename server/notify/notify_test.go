package notify

import (
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/wire"
)

func TestAlertText(t *testing.T) {
	for _, tc := range []struct {
		a           Alert
		title, text string
	}{
		{Alert{NodeName: "web-1", Metric: "cpu", From: wire.TintWarn, To: wire.TintCritical, Value: 0.934}, "web-1: CPU critical", "CPU 93% (was warn)"},
		{Alert{NodeName: "web-1", Metric: "mem", From: wire.TintWarn, To: wire.TintOK, Value: 0.5}, "web-1: Memory back to ok", "Memory 50% (was warn)"},
		{Alert{NodeName: "db", Metric: "reachability", From: wire.TintOK, To: wire.TintCritical, Value: 150.4}, "db: stopped reporting", "No sample for 2m30s."},
		{Alert{NodeName: "db", Metric: "reachability", Reason: ReasonStoppedReporting, From: wire.TintOK, To: wire.TintCritical, Value: 90, Since: time.Date(2026, 1, 2, 14, 1, 41, 0, time.UTC)}, "db: stopped reporting", "No sample for 1m30s. The last sample came at 14:01:41 UTC."},
		{Alert{NodeName: "db", Metric: "reachability", Reason: ReasonNeverReported, From: wire.TintOK, To: wire.TintCritical, Value: 600}, "db: never reported", "Registered 10m ago. No sample came."},
		{Alert{NodeName: "db", Metric: "reachability", From: wire.TintCritical, To: wire.TintOK, Value: 760, Since: time.Date(2026, 1, 2, 14, 1, 41, 0, time.UTC), At: time.Date(2026, 1, 2, 14, 14, 21, 0, time.UTC)}, "db: reports again", "Down for 12m40s, from 14:01 to 14:14 UTC."},
		{Alert{NodeName: "db", Metric: "reachability", From: wire.TintCritical, To: wire.TintOK, Value: 760}, "db: reports again", "Down for 12m40s."},
		{Alert{NodeName: "db", Metric: "disk", To: wire.TintWarn, Test: true}, "[test] db: Disk warn", "Disk 0% (was )"},
		{Alert{NodeName: "mbp", Metric: "long_proc", From: wire.TintOK, To: wire.TintWarn, Value: 85, Detail: "OrbStack Helper (pid 812) at 85% CPU for 32m."}, "mbp: long-running process", "OrbStack Helper (pid 812) at 85% CPU for 32m."},
		{Alert{NodeName: "mbp", Metric: "long_proc", From: wire.TintWarn, To: wire.TintOK, Detail: "x"}, "mbp: long-running process ended", "x"},
	} {
		if got := tc.a.Title(); got != tc.title {
			t.Errorf("title: %q, want %q", got, tc.title)
		}
		if got := tc.a.Text(); got != tc.text {
			t.Errorf("text: %q, want %q", got, tc.text)
		}
	}
	id := uuid.New()
	if got := (Alert{NodeID: id, Metric: "cpu", To: wire.TintWarn}).Title(); got != id.String()+": CPU warn" {
		t.Errorf("no name: %q", got)
	}
}

func TestDedupKeyInstance(t *testing.T) {
	a := Alert{Metric: "long_proc", Instance: "812/1799000000"}
	b := a
	b.Instance = "9/1799000000"
	if a.DedupKey() == b.DedupKey() {
		t.Fatal("two processes share a dedup key")
	}
	if got := (Alert{Metric: "cpu"}).DedupKey(); got != uuid.Nil.String()+":"+uuid.Nil.String()+":cpu" {
		t.Errorf("cpu key = %q", got)
	}
}

func TestAckDedupKey(t *testing.T) {
	org, node := uuid.New(), uuid.New()
	ack := Ack{OrgID: org, NodeID: node, Metric: "long_proc/812/1700000000"}
	alert := Alert{OrgID: org, NodeID: node, Metric: "long_proc", Instance: "812/1700000000"}
	if ack.DedupKey() != alert.DedupKey() {
		t.Errorf("long_proc: %q, want %q", ack.DedupKey(), alert.DedupKey())
	}
	cpu := Ack{OrgID: org, NodeID: node, Metric: "cpu"}
	if cpu.DedupKey() != (Alert{OrgID: org, NodeID: node, Metric: "cpu"}).DedupKey() {
		t.Errorf("cpu: %q", cpu.DedupKey())
	}
}

func TestTitleAgentSession(t *testing.T) {
	for _, tc := range []struct {
		a           Alert
		title, text string
	}{
		{Alert{NodeName: "dev", Metric: "agent_session", To: wire.TintWarn, Detail: "AI session x uses 150% CPU for 5m."}, "dev: AI session over limit", "AI session x uses 150% CPU for 5m."},
		{Alert{NodeName: "dev", Metric: "agent_session", From: wire.TintWarn, To: wire.TintOK, Detail: "x"}, "dev: AI sessions back under the limit", "x"},
		{Alert{NodeName: "dev", Metric: "agent_total", To: wire.TintWarn, Detail: "y"}, "dev: AI sessions use too much CPU", "y"},
	} {
		if got := tc.a.Title(); got != tc.title {
			t.Errorf("title = %q, want %q", got, tc.title)
		}
		if got := tc.a.Text(); got != tc.text {
			t.Errorf("text = %q, want %q", got, tc.text)
		}
	}
}

func TestAlertTitleNFS(t *testing.T) {
	for _, tc := range []struct {
		a     Alert
		title string
	}{
		{Alert{NodeName: "mbp", Metric: "nfs", Instance: "OrbStack", To: wire.TintCritical}, "mbp: NFS server drops connections (OrbStack)"},
		{Alert{NodeName: "mbp", Metric: "nfs", Instance: "OrbStack", From: wire.TintCritical, To: wire.TintOK}, "mbp: NFS server OrbStack is stable again"},
		{Alert{NodeName: "mbp", Metric: "kernel_panics", To: wire.TintWarn}, "mbp: kernel panic"},
		{Alert{NodeName: "mbp", Metric: "kernel_panics", From: wire.TintWarn, To: wire.TintOK}, "mbp: no kernel panic in 7 days"},
	} {
		if got := tc.a.Title(); got != tc.title {
			t.Errorf("title = %q, want %q", got, tc.title)
		}
	}
}

func TestAlertTextNFSDetail(t *testing.T) {
	detail := "1,402 resets/h, 1,408 mounts/h from OrbStack"
	a := Alert{NodeName: "mbp", Metric: "nfs", Instance: "OrbStack", To: wire.TintCritical, Value: 1408, Detail: detail}
	if got := a.Text(); got != detail {
		t.Errorf("text = %q, want %q", got, detail)
	}
	a.Repeat = true
	if got := a.Text(); got != "Still open. "+detail {
		t.Errorf("repeat text = %q", got)
	}
}

func TestAlertTitleFlapping(t *testing.T) {
	a := Alert{NodeName: "mbp", Metric: "reachability", Reason: ReasonFlapping, From: wire.TintOK, To: wire.TintCritical, Value: 70, Count: 4}
	if got := a.Title(); got != "mbp: is flapping" {
		t.Errorf("title = %q", got)
	}
	want := "Stopped reporting 4 times in 30 min. Next notifications wait until the host is stable for 30 min."
	if got := a.Text(); got != want {
		t.Errorf("text = %q, want %q", got, want)
	}
}

func TestAlertTextFlapEnded(t *testing.T) {
	a := Alert{
		NodeName: "mbp", Metric: "reachability", Reason: ReasonFlapEnded, From: wire.TintCritical, To: wire.TintOK,
		Value: 840, Count: 7,
		Since: time.Date(2026, 12, 3, 12, 10, 0, 0, time.UTC), At: time.Date(2026, 12, 3, 13, 5, 0, 0, time.UTC),
	}
	if got := a.Title(); got != "mbp: is stable again" {
		t.Errorf("title = %q", got)
	}
	want := "Stable again. 7 outages from 12:10 to 13:05 UTC, 14m down in total."
	if got := a.Text(); got != want {
		t.Errorf("text = %q, want %q", got, want)
	}
}
