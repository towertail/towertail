package clickhouse

import (
	"slices"
	"testing"
	"time"
)

func TestHistoryTier(t *testing.T) {
	day := 24 * time.Hour
	for _, tc := range []struct {
		span, age time.Duration
		want      tier
	}{
		{time.Hour, 0, tierRaw},
		{6 * time.Hour, 0, tierRaw},
		{7 * time.Hour, 0, tier1m},
		{7 * day, 0, tier1m},
		{8 * day, 0, tier5m},
		{30 * day, 0, tier5m},
		{90 * day, 0, tier1h},
		{time.Hour, 2 * day, tierRaw},
		{time.Hour, 8 * day, tier1m},
		{time.Hour, 40 * day, tier5m},
		{time.Hour, 100 * day, tier1h},
	} {
		if got := historyTier(tc.span, tc.age); got != tc.want {
			t.Errorf("historyTier(%v, %v) = %s, want %s", tc.span, tc.age, got.table, tc.want.table)
		}
	}
}

func TestMetricFamily(t *testing.T) {
	for _, tc := range []struct {
		tier   tier
		metric string
		want   string
		err    error
	}{
		{tier1m, "cpu", familySamples, nil},
		{tier1m, "load", familyHealth, nil},
		{tier1m, "agent_cpu", familyAgents, nil},
		{tier1m, "docker_volumes", familyChecks, nil},
		{tier1h, "sample_time", familyChecks, nil},
		{tierRaw, "docker_reclaim", familySamples, nil},
		{tier1h, "agent_mem", familyAgents, nil},
		{tierRaw, "agent_cpu", familySamples, nil},
		{tier1h, "load_1", familyHealth, nil},
		{tier5m, "psi_mem_full", familyHealth, nil},
		{tierRaw, "zombies", familySamples, nil},
		{tier1m, "nope", "", ErrUnknownMetric},
		{tierRaw, "nope", "", ErrUnknownMetric},
	} {
		got, err := metricFamily(tc.tier, tc.metric)
		if got != tc.want || err != tc.err {
			t.Errorf("metricFamily(%s, %s) = %q, %v; want %q, %v", tc.tier.table, tc.metric, got, err, tc.want, tc.err)
		}
	}
	// Every metric that the raw tier has also has a rollup.
	for m := range rawExprs {
		if _, ok := rollupCols[m]; !ok {
			t.Errorf("metric %s has no rollup", m)
		}
	}
}

func TestMetricNames(t *testing.T) {
	got := MetricNames()
	want := []string{
		"cpu", "mem", "net_rx", "net_tx", "disk_read", "disk_write", "load_1", "procs", "disk", "inodes", "zombies",
		"pids", "files", "psi_cpu", "psi_mem", "psi_mem_full", "psi_io", "psi_io_full", "mem_pressure",
	}
	want = append(want, "load")
	if a := AgentMetricNames(); !slices.Equal(a, []string{"agent_cpu", "agent_mem"}) {
		t.Fatalf("AgentMetricNames = %v", a)
	}
	slices.Sort(want)
	if !slices.Equal(got, want) {
		t.Fatalf("MetricNames = %v, want %v", got, want)
	}
	for _, m := range got {
		if _, ok := rollupCols[m]; !ok {
			t.Errorf("%s has no rollup column", m)
		}
	}
}

func TestDiskTier(t *testing.T) {
	day := 24 * time.Hour
	for _, tc := range []struct {
		age  time.Duration
		want tier
	}{
		{day, tierRaw},
		{7 * day, tierRaw},
		{8 * day, tierDisk1h},
		{300 * day, tierDisk1h},
	} {
		if got := diskTier(tc.age); got != tc.want {
			t.Errorf("diskTier(%v) = %v, want %v", tc.age, got, tc.want)
		}
	}
}

func TestDiskBucket(t *testing.T) {
	day := 24 * time.Hour
	for _, tc := range []struct {
		span, floor, want time.Duration
	}{
		{time.Hour, time.Minute, time.Minute},
		{2 * day, time.Minute, 12 * time.Minute},
		{30 * day, time.Hour, 3 * time.Hour},
		{10 * day, time.Hour, time.Hour},
		{365 * day, time.Hour, 36 * time.Hour},
	} {
		if got := diskBucket(tc.span, tc.floor); got != tc.want {
			t.Errorf("diskBucket(%v, %v) = %v, want %v", tc.span, tc.floor, got, tc.want)
		}
	}
}

func TestCheckMetricNames(t *testing.T) {
	want := []string{"collector_timeouts", "docker_reclaim", "docker_volumes", "kernel_panics", "network_mounts", "nfs_mounts", "nfs_resets", "sample_time"}
	if got := CheckMetricNames(); !slices.Equal(got, want) {
		t.Fatalf("CheckMetricNames = %v, want %v", got, want)
	}
	for _, m := range want {
		if slices.Contains(MetricNames(), m) {
			t.Errorf("MetricNames has the check metric %s", m)
		}
		if slices.Contains(AgentMetricNames(), m) {
			t.Errorf("AgentMetricNames has the check metric %s", m)
		}
	}
}
