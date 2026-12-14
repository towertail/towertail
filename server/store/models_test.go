package store

import (
	"encoding/json"
	"errors"
	"reflect"
	"strings"
	"testing"

	"github.com/towertail/sampler/pkg/schema"
	"github.com/towertail/towertail/server/wire"
)

func TestServerSettingsWithoutLongProcGetsDefaults(t *testing.T) {
	var s ServerSettings
	if err := json.Unmarshal([]byte(`{"notifyWarn":true}`), &s); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(s.LongProc, DefaultLongProcRule()) {
		t.Fatalf("longProc = %+v", s.LongProc)
	}
}

func TestLongProcRuleDecodesEachField(t *testing.T) {
	var r LongProcRule
	if err := json.Unmarshal([]byte(`{"cpuPct":5000,"sustainSeconds":"bad","notify":"off","ignore":["postgres"]}`), &r); err != nil {
		t.Fatal(err)
	}
	want := LongProcRule{Enabled: true, CPUPct: 800, SustainSeconds: 1800, Notify: "off", Ignore: []string{"postgres"}}
	if !reflect.DeepEqual(r, want) {
		t.Fatalf("rule = %+v, want %+v", r, want)
	}
	if err := json.Unmarshal([]byte(`{"enabled":false,"cpuPct":1,"sustainSeconds":5,"notify":"critical","ignore":null}`), &r); err != nil {
		t.Fatal(err)
	}
	want = LongProcRule{Enabled: false, CPUPct: 10, SustainSeconds: 60, Notify: "all", Ignore: []string{}}
	if !reflect.DeepEqual(r, want) {
		t.Fatalf("rule = %+v, want %+v", r, want)
	}
}

// A decode into stored settings keeps the stored rule when the JSON has
// no longProc key.
func TestServerSettingsKeepsRuleOfTarget(t *testing.T) {
	s := DefaultServerSettings()
	s.LongProc.Ignore = []string{"postgres"}
	if err := json.Unmarshal([]byte(`{"notifyWarn":false}`), &s); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(s.LongProc.Ignore, []string{"postgres"}) {
		t.Fatalf("longProc = %+v", s.LongProc)
	}
}

func TestNodeLongProcFields(t *testing.T) {
	var n Node
	if err := json.Unmarshal([]byte(`{"customLongProc":{"cpuPct":90},"ignoredProcs":["node"]}`), &n); err != nil {
		t.Fatal(err)
	}
	if n.CustomLongProc == nil || n.CustomLongProc.CPUPct != 90 || n.CustomLongProc.SustainSeconds != 1800 || n.IgnoredProcs[0] != "node" {
		t.Fatalf("node = %+v", n)
	}
	b, _ := json.Marshal(Node{})
	var m map[string]any
	_ = json.Unmarshal(b, &m)
	if _, ok := m["customLongProc"]; ok {
		t.Errorf("empty node has customLongProc: %s", b)
	}
}

func TestLongProcIgnoreSet(t *testing.T) {
	r := LongProcRule{Ignore: []string{"Postgres"}}
	got := r.IgnoreSet([]string{"NODE"}, nil)
	if !reflect.DeepEqual(got, map[string]bool{"postgres": true, "node": true}) {
		t.Fatalf("set = %v", got)
	}
}

func TestRoleAllows(t *testing.T) {
	order := []Role{RoleViewer, RoleMember, RoleAdmin, RoleOwner}
	for i, have := range order {
		for j, need := range order {
			if got, want := have.Allows(need), i >= j; got != want {
				t.Errorf("%s.Allows(%s) = %v, want %v", have, need, got, want)
			}
		}
	}
	for _, need := range order {
		if Role("").Allows(need) {
			t.Errorf("an empty role allows %s", need)
		}
	}
}

func TestMutedSignalsSkipsUnknownAndSorts(t *testing.T) {
	var m MutedSignals
	if err := json.Unmarshal([]byte(`["mem","nope","cpu","cpu"]`), &m); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(m, MutedSignals{MetricCPU, MetricMem}) {
		t.Fatalf("muted = %v", m)
	}
	m = m.Set(MetricDisk, true).Set(MetricCPU, false).Set(MetricDisk, true)
	if !reflect.DeepEqual(m, MutedSignals{MetricDisk, MetricMem}) {
		t.Fatalf("after set: %v", m)
	}
	if !m.Has(MetricDisk) || m.Has(MetricCPU) {
		t.Fatalf("has: %v", m)
	}
	var none MutedSignals
	if b, _ := json.Marshal(none); string(b) != "[]" {
		t.Errorf("nil marshals as %s, want []", b)
	}
	b, _ := json.Marshal(Node{})
	var raw map[string]json.RawMessage
	_ = json.Unmarshal(b, &raw)
	if string(raw["mutedSignals"]) != "[]" {
		t.Errorf("node mutedSignals = %s, want []", raw["mutedSignals"])
	}
}

func TestServerSettingsMutedSet(t *testing.T) {
	s := ServerSettings{Muted: MutedSignals{MetricMem, MetricCPU}}
	n := Node{MutedSignals: MutedSignals{MetricCPU, MetricDisk, "Bogus"}}
	if got := s.MutedSet(&n); !reflect.DeepEqual(got, MutedSignals{MetricCPU, MetricDisk, MetricMem}) {
		t.Errorf("union = %v", got)
	}
	if got := s.MutedSet(nil); !reflect.DeepEqual(got, MutedSignals{MetricCPU, MetricMem}) {
		t.Errorf("nil node = %v", got)
	}
	var old ServerSettings
	if err := json.Unmarshal([]byte(`{"muted":["CPU","disk"]}`), &old); err != nil {
		t.Fatal(err)
	}
	if !old.Muted.Has(MetricDisk) || old.Muted.Has(MetricCPU) {
		t.Errorf("decoded = %v", old.Muted)
	}
}

func TestNodeReadsLegacyCustomThresholds(t *testing.T) {
	var n Node
	body := `{"customThresholds":{"cpuWarn":0.5,"cpuCritical":0.6,"memWarn":0.55,"memCritical":0.65,"diskWarn":0.7,"diskCritical":0.8}}`
	if err := json.Unmarshal([]byte(body), &n); err != nil {
		t.Fatal(err)
	}
	o := n.ThresholdOverrides
	if o == nil || o.CPU.Warn != 0.5 || o.Mem.Critical != 0.65 || o.Disk.Warn != 0.7 || o.PIDs != nil {
		t.Fatalf("overrides = %+v", o)
	}
	b, _ := json.Marshal(n)
	var raw map[string]json.RawMessage
	_ = json.Unmarshal(b, &raw)
	if _, ok := raw["customThresholds"]; ok {
		t.Errorf("node writes customThresholds: %s", b)
	}
	if _, ok := raw["thresholdOverrides"]; !ok {
		t.Errorf("node has no thresholdOverrides: %s", b)
	}
}

func TestNodeNewKeyWinsOverLegacy(t *testing.T) {
	var n Node
	body := `{"customThresholds":{"cpuWarn":0.5,"cpuCritical":0.6,"memWarn":0.5,"memCritical":0.6,"diskWarn":0.5,"diskCritical":0.6},
		"thresholdOverrides":{"pids":{"warn":0.5,"critical":0.6}}}`
	if err := json.Unmarshal([]byte(body), &n); err != nil {
		t.Fatal(err)
	}
	if o := n.ThresholdOverrides; o.CPU != nil || o.PIDs == nil {
		t.Fatalf("overrides = %+v", o)
	}
}

func TestServerSettingsWithoutAlertsGetsDefaults(t *testing.T) {
	var s ServerSettings
	if err := json.Unmarshal([]byte(`{"thresholds":{"cpuWarn":0.5,"cpuCritical":0.6,"memWarn":0.5,"memCritical":0.6,"diskWarn":0.5,"diskCritical":0.6}}`), &s); err != nil {
		t.Fatal(err)
	}
	th := s.Thresholds
	if s.Alerts != DefaultAlertRules() || th.Health != DefaultHealthLimits() ||
		th.ProcsWarn != 5000 || th.ProcsCritical != 20000 || th.ZombiesWarn != 200 || th.ZombiesCritical != 2000 {
		t.Fatalf("settings = %+v", s)
	}
}

func TestThresholdsDecodeKeepsStoredValues(t *testing.T) {
	s := DefaultServerSettings()
	s.Thresholds.Health.PIDs = ThresholdPair{0.5, 0.6}
	s.Alerts.Mem.SustainSeconds = 7
	if err := json.Unmarshal([]byte(`{"thresholds":{"cpuWarn":0.4,"cpuCritical":0.5},"alerts":{"cpu":{"notify":"all"}}}`), &s); err != nil {
		t.Fatal(err)
	}
	if s.Thresholds.CPUWarn != 0.4 || s.Thresholds.MemWarn != 0.75 || s.Thresholds.Health.PIDs.Warn != 0.5 {
		t.Errorf("thresholds = %+v", s.Thresholds)
	}
	if s.Alerts.Mem.SustainSeconds != 7 || s.Alerts.CPU.Notify != NotifyAll || s.Alerts.CPU.SustainSeconds != 300 {
		t.Errorf("alerts = %+v", s.Alerts)
	}
}

func TestThresholdOverridesApplied(t *testing.T) {
	g := DefaultServerSettings().Thresholds
	got := ThresholdOverrides{Mem: &ThresholdPair{0.85, 0.95}}.Applied(g)
	want := g
	want.MemWarn, want.MemCritical = 0.85, 0.95
	if got != want {
		t.Errorf("mem override: %+v", got)
	}
	p := ThresholdPair{98, 99}
	got = ThresholdOverrides{MemPressure: &p}.Applied(g)
	if got.Health.MemPressure != p || got.Health.MacMemPressure != p || got.CPUWarn != g.CPUWarn {
		t.Errorf("memPressure override: %+v", got.Health)
	}
	z := ThresholdOverrides{Procs: &ThresholdPair{100, 200}}.Applied(g)
	if z.ProcsWarn != 100 || z.ProcsCritical != 200 {
		t.Errorf("procs override: %+v", z)
	}
}

func TestAlertOverridesApplied(t *testing.T) {
	g := DefaultAlertRules()
	tol := 0.9
	got := AlertOverrides{CPU: &AlertRule{600, NotifyAll}, Tolerance: &tol}.Applied(g)
	want := g
	want.CPU = AlertRule{600, NotifyAll}
	want.Tolerance = 0.9
	if got != want {
		t.Errorf("alerts = %+v", got)
	}
}

func TestAlertNotifyAllows(t *testing.T) {
	cases := []struct {
		n          AlertNotify
		warn, crit bool
	}{{NotifyOff, false, false}, {NotifyCritical, false, true}, {NotifyAll, true, true}, {"", false, false}}
	for _, c := range cases {
		if c.n.Allows(wire.TintWarn) != c.warn || c.n.Allows(wire.TintCritical) != c.crit || c.n.Allows(wire.TintOK) {
			t.Errorf("%q: warn %v critical %v ok %v", c.n, c.n.Allows(wire.TintWarn), c.n.Allows(wire.TintCritical), c.n.Allows(wire.TintOK))
		}
	}
}

func TestRulesValidate(t *testing.T) {
	d := DefaultServerSettings().Rules()
	if err := d.Validate(); err != nil {
		t.Fatalf("defaults: %v", err)
	}
	cases := map[string]func(r *OrgRules){
		"warn over critical": func(r *OrgRules) { r.Thresholds.CPUWarn = 0.95 },
		"fraction over 1":    func(r *OrgRules) { r.Thresholds.DiskCritical = 1.5 },
		"percent over 100":   func(r *OrgRules) { r.Thresholds.Health.IOPressure.Critical = 120 },
		"sustain 3601":       func(r *OrgRules) { r.Alerts.CPU.SustainSeconds = 3601 },
		"tolerance 0.4":      func(r *OrgRules) { r.Alerts.Tolerance = 0.4 },
		"unknown notify":     func(r *OrgRules) { r.Alerts.Mem.Notify = "loud" },
		"zero warn":          func(r *OrgRules) { r.Thresholds.Health.PIDs.Warn = 0 },
		"cooldown 90000":     func(r *OrgRules) { r.NotifyCooldownSeconds = 90000 },
		"cooldown -1":        func(r *OrgRules) { r.NotifyCooldownSeconds = -1 },
	}
	for name, mutate := range cases {
		r := d
		mutate(&r)
		if err := r.Validate(); !errors.Is(err, ErrInvalidRules) {
			t.Errorf("%s: %v, want ErrInvalidRules", name, err)
		}
	}
	h := HostRules{Thresholds: &ThresholdOverrides{PIDs: &ThresholdPair{0.9, 0.8}}}
	if err := h.Validate(); !errors.Is(err, ErrInvalidRules) {
		t.Errorf("host pair: %v", err)
	}
	h = HostRules{Alerts: &AlertOverrides{CPU: &AlertRule{10, "x"}}}
	if err := h.Validate(); !errors.Is(err, ErrInvalidRules) {
		t.Errorf("host alert: %v", err)
	}
}

func TestOrgRulesForSources(t *testing.T) {
	org := DefaultServerSettings().Rules()
	org.Muted = MutedSignals{MetricZombies}
	host := HostRules{
		Thresholds: &ThresholdOverrides{Mem: &ThresholdPair{0.85, 0.95}},
		Muted:      MutedSignals{MetricDisk},
		Alerts:     &AlertOverrides{CPU: &AlertRule{600, NotifyAll}},
	}
	e := org.For(host)
	if e.Thresholds.MemWarn != 0.85 || e.Sources.Thresholds[MetricMem] != SourceHost || e.Sources.Thresholds[MetricCPU] != SourceOrg {
		t.Errorf("thresholds: %+v", e.Sources.Thresholds)
	}
	if e.Sources.Muted[MetricDisk] != SourceHost || e.Sources.Muted[MetricZombies] != SourceOrg || len(e.Sources.Muted) != 2 {
		t.Errorf("muted: %+v", e.Sources.Muted)
	}
	if !e.Muted.Has(MetricDisk) || !e.Muted.Has(MetricZombies) {
		t.Errorf("muted set: %v", e.Muted)
	}
	if e.Alerts.CPU.SustainSeconds != 600 || e.Sources.Alerts["cpu"] != SourceHost || e.Sources.Alerts["mem"] != SourceOrg {
		t.Errorf("alerts: %+v %+v", e.Alerts, e.Sources.Alerts)
	}
	if e.Sources.LongProc != SourceOrg {
		t.Errorf("longProc source: %s", e.Sources.LongProc)
	}
}

func ip(v int) *int      { return &v }
func i64(v int64) *int64 { return &v }

func TestHealthChecks(t *testing.T) {
	th := DefaultServerSettings().Thresholds
	psi := func(memSome, memFull, ioFull float64) *schema.PSIInfo {
		return &schema.PSIInfo{MemSome: memSome, MemFull: memFull, IOFull: ioFull}
	}
	cases := []struct {
		name  string
		h     wire.HealthBrief
		muted MutedSignals
		crit  bool
		want  []HealthCheck
	}{
		{"quiet", wire.HealthBrief{Procs: 300, Zombies: ip(0)}, nil, false, nil},
		{"procs and zombies warn", wire.HealthBrief{Procs: 5000, Zombies: ip(200)}, nil, false, []HealthCheck{
			{MetricProcs, wire.TintWarn, "5,000 processes"}, {MetricZombies, wire.TintWarn, "200 zombies"}}},
		{"zombies critical first", wire.HealthBrief{Procs: 6000, Zombies: ip(33817)}, nil, false, []HealthCheck{
			{MetricZombies, wire.TintCritical, "33,817 zombies"}, {MetricProcs, wire.TintWarn, "6,000 processes"}}},
		{"pids critical", wire.HealthBrief{PidsUsed: i64(95), PidsMax: i64(100)}, nil, false, []HealthCheck{
			{MetricPIDs, wire.TintCritical, "PIDs 95% of limit"}}},
		{"files warn", wire.HealthBrief{FilesUsed: i64(81), FilesMax: i64(100)}, nil, false, []HealthCheck{
			{MetricFiles, wire.TintWarn, "Open files 81% of limit"}}},
		{"mac pressure warn", wire.HealthBrief{MemPressurePct: ip(85)}, nil, false, []HealthCheck{
			{MetricMemPressure, wire.TintWarn, "Memory pressure 85%"}}},
		{"mac pressure wins over kernel level", wire.HealthBrief{MemPressurePct: ip(58), MemPressure: ip(2)}, nil, false, nil},
		{"psi mem full critical", wire.HealthBrief{PSI: psi(50, 25, 0)}, nil, false, []HealthCheck{
			{MetricMemPressure, wire.TintCritical, "Memory pressure 25%"}}},
		{"psi mem some warn", wire.HealthBrief{PSI: psi(12, 1, 0)}, nil, false, []HealthCheck{
			{MetricMemPressure, wire.TintWarn, "Memory pressure 12%"}}},
		{"kernel level 4", wire.HealthBrief{MemPressure: ip(4)}, nil, false, []HealthCheck{
			{MetricMemPressure, wire.TintCritical, "Memory pressure critical"}}},
		{"kernel level 2", wire.HealthBrief{MemPressure: ip(2)}, nil, false, []HealthCheck{
			{MetricMemPressure, wire.TintWarn, "Memory pressure high"}}},
		{"kernel level 2 critical only", wire.HealthBrief{MemPressure: ip(2)}, nil, true, nil},
		{"kernel level 4 critical only", wire.HealthBrief{MemPressure: ip(4)}, nil, true, []HealthCheck{
			{MetricMemPressure, wire.TintCritical, "Memory pressure critical"}}},
		{"psi io warn", wire.HealthBrief{PSI: psi(0, 0, 25)}, nil, false, []HealthCheck{
			{MetricIOPressure, wire.TintWarn, "I/O pressure 25%"}}},
		{"inodes critical", wire.HealthBrief{Inodes: 0.96}, nil, false, []HealthCheck{
			{MetricInodes, wire.TintCritical, "Inodes 96%"}}},
		{"muted check", wire.HealthBrief{Procs: 6000, Zombies: ip(5000)}, MutedSignals{MetricZombies}, false, []HealthCheck{
			{MetricProcs, wire.TintWarn, "6,000 processes"}}},
		{"docker volumes warn", wire.HealthBrief{Docker: dockerBrief(50, 0)}, nil, false, []HealthCheck{
			{MetricDockerVolumes, wire.TintWarn, "50 unused Docker volumes"}}},
		{"docker volumes critical", wire.HealthBrief{Docker: dockerBrief(234, 0)}, nil, false, []HealthCheck{
			{MetricDockerVolumes, wire.TintCritical, "234 unused Docker volumes"}}},
		{"docker space warn", wire.HealthBrief{Docker: dockerBrief(0, 38_700_000_000)}, nil, false, []HealthCheck{
			{MetricDockerSpace, wire.TintWarn, "Docker space to free 38.7 GB"}}},
		{"docker space critical", wire.HealthBrief{Docker: dockerBrief(0, 50_000_000_000)}, nil, false, []HealthCheck{
			{MetricDockerSpace, wire.TintCritical, "Docker space to free 50.0 GB"}}},
		{"docker under limits", wire.HealthBrief{Docker: dockerBrief(49, 19_900_000_000)}, nil, false, nil},
		{"network mounts warn", wire.HealthBrief{Mounts: &schema.MountInfo{Network: 100}}, nil, false, []HealthCheck{
			{MetricNetworkMounts, wire.TintWarn, "100 network mounts"}}},
		{"network mounts critical", wire.HealthBrief{Mounts: &schema.MountInfo{Network: 282}}, nil, false, []HealthCheck{
			{MetricNetworkMounts, wire.TintCritical, "282 network mounts"}}},
		{"collector timeouts warn", wire.HealthBrief{Sampler: &schema.SamplerInfo{Timeouts10m: 1, TimeoutCollectors: []string{"ports"}}}, nil, false, []HealthCheck{
			{MetricCollectorTimeouts, wire.TintWarn, "1 collector timeouts in 10 min (ports)"}}},
		{"collector timeouts critical", wire.HealthBrief{Sampler: &schema.SamplerInfo{Timeouts10m: 3, TimeoutCollectors: []string{"ports", "docker"}}}, nil, false, []HealthCheck{
			{MetricCollectorTimeouts, wire.TintCritical, "3 collector timeouts in 10 min (ports, docker)"}}},
		{"sample time warn", wire.HealthBrief{Sampler: &schema.SamplerInfo{SampleMs: 5000}}, nil, false, []HealthCheck{
			{MetricSampleTime, wire.TintWarn, "Sample took 5.0 s"}}},
		{"sample time warn text", wire.HealthBrief{Sampler: &schema.SamplerInfo{SampleMs: 7500}}, nil, false, []HealthCheck{
			{MetricSampleTime, wire.TintWarn, "Sample took 7.5 s"}}},
		{"sample time critical", wire.HealthBrief{Sampler: &schema.SamplerInfo{SampleMs: 10000}}, nil, false, []HealthCheck{
			{MetricSampleTime, wire.TintCritical, "Sample took 10.0 s"}}},
		{"sampler quiet", wire.HealthBrief{Sampler: &schema.SamplerInfo{SampleMs: 900}, Mounts: &schema.MountInfo{Local: 4}}, nil, false, nil},
		{"nil parts add no check", wire.HealthBrief{Procs: 100}, nil, false, nil},
		{"muted new checks", wire.HealthBrief{Docker: dockerBrief(300, 60_000_000_000), Mounts: &schema.MountInfo{Network: 300},
			Sampler: &schema.SamplerInfo{Timeouts10m: 5, SampleMs: 20000}},
			MutedSignals{MetricDockerVolumes, MetricDockerSpace, MetricNetworkMounts, MetricCollectorTimeouts, MetricSampleTime}, false, nil},
	}
	for _, c := range cases {
		got := th.HealthChecks(c.h, c.muted, c.crit)
		if !reflect.DeepEqual(got, c.want) {
			t.Errorf("%s: got %+v, want %+v", c.name, got, c.want)
		}
	}
	over := ThresholdOverrides{MemPressure: &ThresholdPair{98, 99}}.Applied(th)
	if got := over.HealthChecks(wire.HealthBrief{MemPressurePct: ip(97), MemPressure: ip(4)}, nil, true); got != nil {
		t.Errorf("mac override: %+v", got)
	}
}

func dockerBrief(unused int, reclaim int64) *schema.DockerInfo {
	return &schema.DockerInfo{VolumesUnused: unused, Reclaimable: schema.DockerBytes{Total: reclaim}}
}

func TestHealthCheckScoreOnly(t *testing.T) {
	for _, m := range []ThresholdMetric{MetricDockerVolumes, MetricDockerSpace, MetricNetworkMounts, MetricCollectorTimeouts, MetricSampleTime} {
		if !(HealthCheck{Metric: m}).ScoreOnly() {
			t.Errorf("%s: ScoreOnly = false, want true", m)
		}
	}
	for _, m := range []ThresholdMetric{MetricCPU, MetricProcs, MetricZombies, MetricInodes, MetricMemPressure} {
		if (HealthCheck{Metric: m}).ScoreOnly() {
			t.Errorf("%s: ScoreOnly = true, want false", m)
		}
	}
}

func TestHealthLimitsDecodeKeepsNewDefaults(t *testing.T) {
	var h HealthLimits
	if err := json.Unmarshal([]byte(`{"pids":{"warn":0.5,"critical":0.6}}`), &h); err != nil {
		t.Fatal(err)
	}
	d := DefaultHealthLimits()
	if h.PIDs != (ThresholdPair{0.5, 0.6}) {
		t.Errorf("pids = %+v", h.PIDs)
	}
	if h.DockerVolumes != d.DockerVolumes || h.DockerSpace != d.DockerSpace || h.NetworkMounts != d.NetworkMounts ||
		h.CollectorTimeouts != d.CollectorTimeouts || h.SampleTime != d.SampleTime {
		t.Errorf("new limits = %+v, want the defaults", h)
	}
	want := map[string]ThresholdPair{
		"dockerVolumes": {50, 200}, "dockerSpace": {20e9, 50e9}, "networkMounts": {100, 250},
		"collectorTimeouts": {1, 3}, "sampleTime": {5, 10},
	}
	b, _ := json.Marshal(d)
	var got map[string]ThresholdPair
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatal(err)
	}
	for k, p := range want {
		if got[k] != p {
			t.Errorf("%s = %+v, want %+v", k, got[k], p)
		}
	}

	// Stored settings from before the new keys keep the defaults.
	var th MetricThresholds
	if err := json.Unmarshal([]byte(`{"cpuWarn":0.5,"health":{"pids":{"warn":0.5,"critical":0.6}}}`), &th); err != nil {
		t.Fatal(err)
	}
	if th.Health.DockerSpace != d.DockerSpace || th.Health.SampleTime != d.SampleTime {
		t.Errorf("thresholds health = %+v", th.Health)
	}
}

func TestThresholdOverridesNewChecks(t *testing.T) {
	g := DefaultServerSettings().Thresholds
	for m, p := range map[ThresholdMetric]ThresholdPair{
		MetricDockerVolumes: {10, 20}, MetricDockerSpace: {1e9, 2e9}, MetricNetworkMounts: {5, 6},
		MetricCollectorTimeouts: {2, 4}, MetricSampleTime: {1, 2},
	} {
		if !m.Valid() {
			t.Errorf("%s: not valid", m)
		}
		var o ThresholdOverrides
		o.SetPair(m, &p)
		if err := o.Validate(); err != nil {
			t.Errorf("%s: %v", m, err)
		}
		if got := o.Applied(g).Pair(m); got != p {
			t.Errorf("%s: applied = %+v, want %+v", m, got, p)
		}
		if o.IsEmpty() {
			t.Errorf("%s: IsEmpty", m)
		}
		b, _ := json.Marshal(o)
		if !strings.Contains(string(b), `"`+string(m)+`"`) {
			t.Errorf("%s: JSON = %s", m, b)
		}
	}
	bad := ThresholdOverrides{DockerVolumes: &ThresholdPair{300, 200}}
	if err := bad.Validate(); !errors.Is(err, ErrInvalidRules) {
		t.Errorf("warn over critical: %v", err)
	}
	if err := (ThresholdOverrides{SampleTime: &ThresholdPair{0, 5}}).Validate(); !errors.Is(err, ErrInvalidRules) {
		t.Errorf("warn 0: %v", err)
	}
}

func TestParseScopes(t *testing.T) {
	for in, want := range map[string][]Scope{
		"":                                     {ScopeFleetRead},
		"rules:write foo offline_access":       {ScopeFleetRead, ScopeRulesWrite},
		"rules:write rules:write alerts:write": {ScopeAlertsWrite, ScopeFleetRead, ScopeRulesWrite},
	} {
		if got := ParseScopes(in); !reflect.DeepEqual(got, want) {
			t.Errorf("ParseScopes(%q) = %v, want %v", in, got, want)
		}
	}
}

func TestTokenHasScope(t *testing.T) {
	oauth := Token{Kind: TokenKindOAuth, Scopes: []Scope{ScopeFleetRead, ScopeAlertsWrite}}
	for _, tc := range []struct {
		tok   Token
		scope Scope
		want  bool
	}{
		{Token{Kind: TokenKindAPI}, ScopeFleetRead, true},
		{Token{Kind: TokenKindAPI}, ScopeAlertsWrite, false},
		{oauth, ScopeAlertsWrite, true},
		{oauth, ScopeRulesWrite, false},
		{Token{Kind: TokenKindUser}, ScopeRulesWrite, true},
		{Token{Kind: TokenKindAdmin}, ScopeAlertsWrite, true},
		{Token{Kind: TokenKindUser}, Scope("other"), false},
		{Token{Kind: TokenKindSampler}, ScopeFleetRead, false},
	} {
		if got := tc.tok.HasScope(tc.scope); got != tc.want {
			t.Errorf("%s HasScope(%s) = %v, want %v", tc.tok.Kind, tc.scope, got, tc.want)
		}
	}
}

func TestServerSettingsWithoutMCPGetsDefaults(t *testing.T) {
	var s ServerSettings
	if err := json.Unmarshal([]byte(`{"notifyWarn":true}`), &s); err != nil {
		t.Fatal(err)
	}
	if s.MCP != DefaultMCPSettings() {
		t.Fatalf("mcp = %+v", s.MCP)
	}
	if DefaultServerSettings().MCP.AIChanges != AIChangesAlerts {
		t.Fatalf("default aiChanges = %q", DefaultServerSettings().MCP.AIChanges)
	}
	// A partial mcp key keeps the stored keys.
	s.MCP = MCPSettings{SignInDays: 90, AIChanges: AIChangesOff, APIKeys: true}
	if err := json.Unmarshal([]byte(`{"mcp":{"anyClient":true}}`), &s); err != nil {
		t.Fatal(err)
	}
	want := MCPSettings{AnyClient: true, APIKeys: true, SignInDays: 90, AIChanges: AIChangesOff}
	if s.MCP != want {
		t.Fatalf("mcp = %+v, want %+v", s.MCP, want)
	}
}

func TestMCPSettingsValidate(t *testing.T) {
	good := DefaultMCPSettings()
	if err := good.Validate(); err != nil {
		t.Fatal(err)
	}
	bad := good
	bad.SignInDays = 14
	if bad.Validate() == nil {
		t.Error("signInDays 14: want error")
	}
	bad = good
	bad.AIChanges = "all"
	if bad.Validate() == nil {
		t.Error("aiChanges all: want error")
	}
}

func TestMCPSettingsAllows(t *testing.T) {
	for _, tc := range []struct {
		changes AIChanges
		scope   Scope
		want    bool
	}{
		{AIChangesOff, ScopeFleetRead, true},
		{AIChangesOff, ScopeAlertsWrite, false},
		{AIChangesOff, ScopeRulesWrite, false},
		{AIChangesAlerts, ScopeFleetRead, true},
		{AIChangesAlerts, ScopeAlertsWrite, true},
		{AIChangesAlerts, ScopeRulesWrite, false},
		{AIChangesAlertsAndRules, ScopeAlertsWrite, true},
		{AIChangesAlertsAndRules, ScopeRulesWrite, true},
	} {
		if got := (MCPSettings{AIChanges: tc.changes}).Allows(tc.scope); got != tc.want {
			t.Errorf("%s Allows(%s) = %v, want %v", tc.changes, tc.scope, got, tc.want)
		}
	}
}

func TestAgentRuleDefaults(t *testing.T) {
	var s ServerSettings
	if err := json.Unmarshal([]byte(`{}`), &s); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(s.Agents, DefaultAgentRule()) {
		t.Fatalf("agents = %+v", s.Agents)
	}
	var r AgentRule
	if err := json.Unmarshal([]byte(`{"sessionCpu":{"value":150}}`), &r); err != nil {
		t.Fatal(err)
	}
	want := DefaultAgentRule()
	want.SessionCPU.Value = 150
	if !reflect.DeepEqual(r, want) {
		t.Fatalf("rule = %+v, want %+v", r, want)
	}
	if !DefaultServerSettings().Agents.Enabled {
		t.Error("default settings: agents off")
	}
}

func TestAgentRuleClamped(t *testing.T) {
	r := AgentRule{
		Notify:      "bad",
		SessionCPU:  AgentLimit{Value: 1, SustainSeconds: -5, Level: "bad"},
		SessionHost: AgentLimit{Value: 5, SustainSeconds: 99999, Level: wire.TintCritical},
		SessionMem:  AgentLimit{Value: 0, SustainSeconds: 10, Level: wire.TintWarn},
		TotalCPU:    AgentLimit{Value: 0.5, SustainSeconds: 10, Level: wire.TintOK},
	}.Clamped()
	if r.SessionCPU != (AgentLimit{Value: 10, SustainSeconds: 0, Level: wire.TintWarn}) {
		t.Errorf("sessionCpu = %+v", r.SessionCPU)
	}
	if r.SessionHost != (AgentLimit{Value: 1, SustainSeconds: 3600, Level: wire.TintCritical}) {
		t.Errorf("sessionHost = %+v", r.SessionHost)
	}
	if r.SessionMem.Value != 0.05 || r.TotalCPU.Level != wire.TintWarn || r.Notify != NotifyAll {
		t.Errorf("rule = %+v", r)
	}
	if big := (AgentRule{SessionCPU: AgentLimit{Value: 1e9}}).Clamped(); big.SessionCPU.Value != 10000 {
		t.Errorf("sessionCpu max = %v", big.SessionCPU.Value)
	}
}

func TestAgentRuleNotifies(t *testing.T) {
	r := DefaultAgentRule()
	if !r.Notifies(wire.TintWarn) || !r.Notifies(wire.TintCritical) {
		t.Error("all: warn or critical not allowed")
	}
	r.Notify = NotifyCritical
	if r.Notifies(wire.TintWarn) || !r.Notifies(wire.TintCritical) {
		t.Error("critical: wrong result")
	}
	r.Notify = NotifyOff
	if r.Notifies(wire.TintCritical) {
		t.Error("off: critical allowed")
	}
}

func TestMetricAgentsValid(t *testing.T) {
	if !MetricAgents.Valid() {
		t.Error("agents is not a valid metric")
	}
}

func nfsBrief(log bool, sources ...schema.NFSSource) wire.HealthBrief {
	return wire.HealthBrief{NFS: &schema.NFSInfo{WindowS: 600, Log: log, Sources: sources}}
}

func TestHealthLimitsDefaultsNFS(t *testing.T) {
	var th MetricThresholds
	if err := json.Unmarshal([]byte(`{"health":{"pids":{"warn":0.5,"critical":0.6}}}`), &th); err != nil {
		t.Fatal(err)
	}
	if h := th.Health; h.NFSMounts != (ThresholdPair{100, 500}) || h.NFSResets != (ThresholdPair{10, 100}) || h.KernelPanics != (ThresholdPair{1, 2}) {
		t.Errorf("health = %+v, want the NFS defaults", h)
	}
}

func TestHealthChecksNFS(t *testing.T) {
	th := DefaultServerSettings().Thresholds
	orb := schema.NFSSource{Source: "OrbStack", MountsPerH: 1408, ResetsPerH: 1402}
	other := schema.NFSSource{Source: "nas", MountsPerH: 120, ResetsPerH: 12}
	got := th.HealthChecks(nfsBrief(true, other, orb), nil, false)
	want := []HealthCheck{
		{MetricNFSMounts, wire.TintCritical, "1,408 NFS mounts/h from OrbStack"},
		{MetricNFSResets, wire.TintCritical, "1,402 NFS resets/h from OrbStack"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("worst source: got %+v, want %+v", got, want)
	}
	for _, c := range got {
		if !c.OwnAlert() || c.ScoreOnly() {
			t.Errorf("%s: OwnAlert = %v, ScoreOnly = %v", c.Metric, c.OwnAlert(), c.ScoreOnly())
		}
	}
	got = th.HealthChecks(nfsBrief(false, orb), nil, false)
	if len(got) != 1 || got[0].Metric != MetricNFSMounts {
		t.Errorf("no log: got %+v, want the mount check only", got)
	}
	got = th.HealthChecks(wire.HealthBrief{Crashes: &schema.CrashInfo{Panics7d: 1}}, nil, false)
	want = []HealthCheck{{MetricKernelPanics, wire.TintWarn, "1 kernel panic in 7 days"}}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("panic: got %+v, want %+v", got, want)
	}
	got = th.HealthChecks(wire.HealthBrief{Crashes: &schema.CrashInfo{Panics7d: 2}}, nil, false)
	if len(got) != 1 || got[0].Tint != wire.TintCritical || got[0].Text != "2 kernel panics in 7 days" {
		t.Errorf("panics: got %+v", got)
	}
	if got := th.HealthChecks(wire.HealthBrief{Crashes: &schema.CrashInfo{}}, nil, false); got != nil {
		t.Errorf("no panic: got %+v", got)
	}
	muted := MutedSignals{MetricNFSMounts, MetricNFSResets, MetricKernelPanics}
	b := nfsBrief(true, orb)
	b.Crashes = &schema.CrashInfo{Panics7d: 3}
	if got := th.HealthChecks(b, muted, false); got != nil {
		t.Errorf("muted: got %+v", got)
	}
}

func TestNFSSourceChecks(t *testing.T) {
	th := DefaultServerSettings().Thresholds
	orb := schema.NFSSource{Source: "OrbStack", MountsPerH: 1408, ResetsPerH: 1402}
	quiet := schema.NFSSource{Source: "nas", MountsPerH: 3}
	n := &schema.NFSInfo{Log: true, Sources: []schema.NFSSource{orb, quiet}}
	got := th.NFSSourceChecks(n, nil)
	want := []NFSSourceCheck{
		{"OrbStack", wire.TintCritical, 1408, 1402, "1,402 resets/h, 1,408 mounts/h from OrbStack"},
		{"nas", wire.TintOK, 3, 0, "0 resets/h, 3 mounts/h from nas"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %+v, want %+v", got, want)
	}
	got = th.NFSSourceChecks(n, MutedSignals{MetricNFSResets})
	if got[0].Tint != wire.TintCritical || got[0].Text != "1,408 mounts/h from OrbStack" {
		t.Errorf("muted resets: got %+v, want mounts only", got[0])
	}
	resetsOnly := &schema.NFSInfo{Log: true, Sources: []schema.NFSSource{{Source: "OrbStack", MountsPerH: 50, ResetsPerH: 20}}}
	if got := th.NFSSourceChecks(resetsOnly, nil); got[0].Tint != wire.TintWarn {
		t.Errorf("resets warn: got %+v", got[0])
	}
	if got := th.NFSSourceChecks(resetsOnly, MutedSignals{MetricNFSResets}); got[0].Tint != wire.TintOK {
		t.Errorf("muted resets: got %+v, want ok", got[0])
	}
	n.Log = false
	if got := th.NFSSourceChecks(n, nil); got[0].Text != "1,408 mounts/h from OrbStack" {
		t.Errorf("no log: got %+v", got[0])
	}
	if got := th.NFSSourceChecks(n, MutedSignals{MetricNFSMounts}); len(got) != 0 {
		t.Errorf("both off: got %+v", got)
	}
	if got := th.NFSSourceChecks(nil, nil); got != nil {
		t.Errorf("nil: got %+v", got)
	}
}

func TestThresholdOverridesNFS(t *testing.T) {
	g := DefaultServerSettings().Thresholds
	for m, p := range map[ThresholdMetric]ThresholdPair{
		MetricNFSMounts: {20, 40}, MetricNFSResets: {2, 4}, MetricKernelPanics: {2, 3},
	} {
		if !m.Valid() {
			t.Errorf("%s: not valid", m)
		}
		var o ThresholdOverrides
		o.SetPair(m, &p)
		if err := o.Validate(); err != nil {
			t.Errorf("%s: %v", m, err)
		}
		if got := o.Applied(g).Pair(m); got != p {
			t.Errorf("%s: applied = %+v, want %+v", m, got, p)
		}
		if o.IsEmpty() || o.Pair(m) == nil {
			t.Errorf("%s: not set", m)
		}
	}
}
