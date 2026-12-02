using CommunityToolkit.Mvvm.ComponentModel;

using Towertail.WinUI.Backend;

namespace Towertail.WinUI.State;

/// <summary>Where the live data of a host comes from.</summary>
public enum LiveSource { Poll, Cloud }

/// <summary>
/// View model for a single card in the popover — wraps a <see cref="Node"/> + derived metrics
/// computed from cumulative sample counters. Mirrors ServerViewModel.swift.
/// </summary>
public sealed partial class ServerViewModel : ObservableObject
{
    public Node Node { get; private set; }

    [ObservableProperty] private double? _cpuPct;
    [ObservableProperty] private double? _memPct;
    [ObservableProperty] private double? _diskMaxPct;
    [ObservableProperty] private double? _rxMBps;
    [ObservableProperty] private double? _txMBps;
    [ObservableProperty] private DateTime? _lastSeen;
    [ObservableProperty] private string? _samplerVersion;
    /// <summary><c>host.os</c> of the latest sample: linux, darwin or windows.</summary>
    [ObservableProperty] private string? _hostOs;
    [ObservableProperty] private string? _offlineReason;
    [ObservableProperty] private int _errorCount;
    [ObservableProperty] private HealthStatus _health = HealthStatus.Nominal;
    /// <summary>"windows amd64 · 8 cores · 16.0 GB · up 3d". Null until the first sample.</summary>
    [ObservableProperty] private string? _factsLine;
    public long? MemTotal { get; private set; }
    public int? Cores { get; private set; }
    /// <summary>The worst check, from the current values. Muted checks are skipped.</summary>
    [ObservableProperty] private HealthScore _healthScore = HealthScore.Empty;
    /// <summary>Latest <c>procs.total</c> when the sampler skipped the per-process scan.</summary>
    [ObservableProperty] private int? _procsSkippedTotal;
    /// <summary>Set when the watchdog finds no sample for longer than the limit.</summary>
    [ObservableProperty] private DateTime? _noDataSince;
    /// <summary>Processes over the long-running rule, sorted by CPU.</summary>
    [ObservableProperty] private IReadOnlyList<LongProc> _longProcs = Array.Empty<LongProc>();

    /// <summary>Effective rule for this host: <c>Node.CustomLongProc ?? settings.LongProc</c>.</summary>
    public LongProcRule LongProcRule { get; private set; } = LongProcRule.Defaults;
    /// <summary>Lowercase <c>rule.Ignore ∪ global.Ignore ∪ Node.IgnoredProcs</c>.</summary>
    public IReadOnlySet<string> IgnoredProcs { get; private set; } = new HashSet<string>();
    private readonly LongProcTracker _longProcTracker = new();

    /// <summary>AI sessions over a limit of the rule. Local and SSH hosts only: a cloud host gets <c>over</c> from the server.</summary>
    [ObservableProperty] private IReadOnlyList<AgentOffender> _agentOffenders = Array.Empty<AgentOffender>();
    /// <summary>The global rule for AI sessions. Set by <see cref="ApplyAiSessionRule"/>.</summary>
    public AiSessionRule AiRule { get; private set; } = AiSessionRule.Defaults;
    private readonly AgentOffenderTracker _agentTracker = new();
    private readonly Dictionary<string, AgentDetail> _agentTraces = new();

    /// <summary>Local clock (UTC) at the last ingest. The host clock can be wrong, so the stale check does not use <c>sample.ts</c>.</summary>
    public DateTime? LastIngestAt { get; private set; }
    /// <summary>
    /// Start of the stale check when there is no newer ingest: VM creation and
    /// each wake from sleep, so a wake does not flag hosts.
    /// </summary>
    public DateTime StaleBaseline { get; private set; } = DateTime.UtcNow;
    /// <summary>Reason of the last failed poll, for the no-data text.</summary>
    public string? LastError { get; private set; }
    /// <summary>True after one good sample (or stored history). The watchdog skips other hosts.</summary>
    public bool EverConnected { get; set; }

    /// <summary>Cloud sends data while a view lease is open, so the stale check does not apply.</summary>
    public LiveSource LiveSource { get; set; } = LiveSource.Poll;

    /// <summary>Effective thresholds for this host. Set by <see cref="ServerStore"/> before each ingest.</summary>
    public MetricThresholds Thresholds { get; set; } = MetricThresholds.Defaults;

    /// <summary>True when this host overrides memory pressure. Kernel level 2 then does not warn.</summary>
    public bool MemPressureOverridden { get; set; }

    /// <summary>Effective alert rules for this host. Set by <see cref="ServerStore"/> before each ingest.</summary>
    public AlertRules AlertRules { get; set; } = AlertRules.Defaults;

    /// <summary>Global and host mutes. Set by <see cref="ServerStore"/> before each ingest.</summary>
    public MutedSignals Muted
    {
        get => _muted;
        set
        {
            if (_muted.Equals(value)) return;
            _muted = value;
            _windows[AlertMetric.Health].Reset();
        }
    }
    private MutedSignals _muted = MutedSignals.None;

    /// <summary>
    /// True when the host shows real memory stress (PSI, macOS pressure, or fast swap growth);
    /// false when it shows none; null when the host gives no signal.
    /// </summary>
    public bool? MemPressured { get; private set; }

    public const double PsiMemFullPressured = 5, PsiMemSomePressured = 20;
    public const double SwapGrowthPressuredBps = 1_048_576;

    public MetricSeries CpuSeries { get; } = new();
    public MetricSeries MemSeries { get; } = new();
    public MetricSeries DiskSeries { get; } = new();
    public MetricSeries NetSeries { get; } = new();
    public MetricSeries RxSeries { get; } = new();
    public MetricSeries TxSeries { get; } = new();
    public DiskSeries Disk { get; } = new();
    public ProcSeries Procs { get; } = new();
    public AgentSeries Agents { get; } = new();
    /// <summary>True when a sample or detail frame had an <c>agents</c> block.</summary>
    public bool AgentsAvailable { get; private set; }
    /// <summary>Raw process count per sample (not a percentage).</summary>
    public MetricSeries ProcCountSeries { get; } = new();
    /// <summary>The health score of each sample, 0 to 100.</summary>
    public MetricSeries HealthScoreSeries { get; } = new();
    /// <summary>The 1 minute load average of each sample.</summary>
    public MetricSeries LoadSeries { get; } = new();
    /// <summary>Total disk read and write rate in MB/s.</summary>
    public MetricSeries DiskReadSeries { get; } = new();
    public MetricSeries DiskWriteSeries { get; } = new();

    /// <summary>
    /// Latest-known per-process port snapshot. Snapshot-only (not
    /// time-windowed) — the sampler refreshes every 10s by default and
    /// re-emits the cached snapshot in between, so there's no useful
    /// per-tick history. <c>PortsAvailable</c> is set the first time a
    /// sample carries a <c>ports</c> payload so the UI can show "ports
    /// disabled" separately from "ports loading".
    /// </summary>
    [ObservableProperty] private PortList? _ports;
    [ObservableProperty] private bool _portsAvailable;

    private HealthInfo? _healthInfo;
    private IReadOnlyList<DiskSample>? _scoreDisks;
    private long? _lastRxCum;
    private long? _lastTxCum;
    private DateTime? _lastSampleTs;
    private long? _lastSwapUsed;
    private readonly Dictionary<AlertMetric, SustainWindow> _windows = new()
    {
        [AlertMetric.Cpu] = new(), [AlertMetric.Mem] = new(), [AlertMetric.Disk] = new(), [AlertMetric.Health] = new(),
    };

    public ServerViewModel(Node node) { Node = node; }

    public void UpdateNode(Node node) => Node = node;

    public void Ingest(Sample s, DateTime? receivedAt = null)
    {
        LastIngestAt = receivedAt ?? DateTime.UtcNow;
        NoDataSince = null;
        LastError = null;
        OfflineReason = null;
        EverConnected = true;
        var now = s.Ts;
        LastSeen = now;
        SamplerVersion = s.Host.Sampler;
        HostOs = s.Host.Os;
        MemTotal = s.Mem.Total;
        Cores = s.Cpu.Cores;
        FactsLine = $"{s.Host.Os}/{s.Host.Arch} · {s.Cpu.Cores} cores · {s.Mem.Total / 1_073_741_824.0:0.0} GB · up {ShortDuration.Age(TimeSpan.FromSeconds(s.Host.UptimeS))} · sampler {s.Host.Sampler}";
        ErrorCount = s.Errors.Count;

        CpuPct = Math.Clamp(s.Cpu.Pct, 0, 100);
        CpuSeries.Append(now, CpuPct.Value);
        LoadSeries.Append(now, s.Cpu.Load1);

        var memFrac = s.Mem.Total > 0 ? (double)s.Mem.Used / s.Mem.Total : 0;
        MemPct = memFrac * 100.0;
        MemSeries.Append(now, MemPct.Value);

        if (s.Disks is { Count: > 0 } disks)
        {
            double max = 0;
            foreach (var d in disks)
                if (d.Total > 0)
                    max = Math.Max(max, (double)d.Used / d.Total);
            DiskMaxPct = max * 100.0;
            DiskSeries.Append(now, DiskMaxPct.Value);
            Disk.AppendCapacity(now, disks);
        }

        if (s.Net is { } net)
        {
            if (_lastRxCum is long prevRx && _lastTxCum is long prevTx && _lastSampleTs is DateTime prevT)
            {
                var elapsed = (now - prevT).TotalSeconds;
                if (elapsed > 0)
                {
                    var rx = Math.Max(0, net.RxCum - prevRx) / elapsed;
                    var tx = Math.Max(0, net.TxCum - prevTx) / elapsed;
                    RxMBps = rx / 1_048_576.0;
                    TxMBps = tx / 1_048_576.0;
                    RxSeries.Append(now, RxMBps.Value);
                    TxSeries.Append(now, TxMBps.Value);
                    NetSeries.Append(now, RxMBps.Value + TxMBps.Value);
                }
            }
            _lastRxCum = net.RxCum;
            _lastTxCum = net.TxCum;
        }
        MemPressured = MemPressureOf(s, MacPressureCritical, _lastSwapUsed, _lastSampleTs is DateTime prevTs ? (now - prevTs).TotalSeconds : null);
        _lastSwapUsed = s.Swap.Total > 0 ? s.Swap.Used : null;
        _lastSampleTs = now;

        if (s.DiskIo is { } dio)
        {
            Disk.AppendIo(now, dio.Devices);
            DiskReadSeries.Append(now, Math.Max(0, dio.ReadBps) / 1_048_576.0);
            DiskWriteSeries.Append(now, Math.Max(0, dio.WriteBps) / 1_048_576.0);
        }

        if (s.Procs is { } p)
        {
            LongProcs = _longProcTracker.Observe(p.Items, p.Skipped == true, now, LongProcRule, IgnoredProcs);
            ProcsSkippedTotal = p.Skipped == true ? p.Total : null;
            if (p.Skipped != true) Procs.Append(now, p.Root, p.Items);
        }
        if (s.Agents is { } agents) ApplyAgents(agents, now);

        if (s.Health is { } h)
            ProcCountSeries.Append(now, h.Procs);
        Health = HealthStatus.Evaluate(s.Health, s.Disks, Thresholds, LongProcs, now, MemPressureOverridden);
        _healthInfo = s.Health;
        _scoreDisks = s.Disks;
        RefreshScore(now);
        foreach (var (m, w) in _windows)
            w.Record(now, m == AlertMetric.Health ? Health.AlertWindowLevel(Muted) : RawLevel(m),
                     AlertRules.For(m).SustainSeconds);

        if (s.Ports is { } pl)
        {
            Ports = pl;
            PortsAvailable = true;
        }
    }

    /// <summary>
    /// Takes a summary of a leased cloud host. It has no history rows: cloud hosts read their
    /// history from the server. The summary has no load; the card shows none.
    /// </summary>
    public void IngestSummary(LiveSummary s, DateTime receivedAt)
    {
        LastIngestAt = receivedAt;
        NoDataSince = null;
        LastError = null;
        OfflineReason = null;
        EverConnected = true;
        LiveSource = LiveSource.Cloud;
        var now = s.Ts;
        LastSeen = now;
        if (s.Host is { } facts) ApplyFacts(facts);

        CpuPct = Math.Clamp(s.Cpu, 0, 100);
        CpuSeries.Append(now, CpuPct.Value);
        MemPct = Math.Clamp(s.Mem, 0, 1) * 100.0;
        MemSeries.Append(now, MemPct.Value);
        DiskMaxPct = Math.Clamp(s.Disk, 0, 1) * 100.0;
        DiskSeries.Append(now, DiskMaxPct.Value);

        RxMBps = Math.Max(0, s.Rx) / 1_048_576.0;
        TxMBps = Math.Max(0, s.Tx) / 1_048_576.0;
        RxSeries.Append(now, RxMBps.Value);
        TxSeries.Append(now, TxMBps.Value);
        NetSeries.Append(now, RxMBps.Value + TxMBps.Value);

        if (s.Procs is int procs) ProcCountSeries.Append(now, procs);
        if (s.Health is { } brief)
        {
            _healthInfo = brief.Info;
            MemPressured = HealthPressure(brief.Info, MacPressureCritical);
        }
        RebuildHealth(now);
        RecordWindows(now);
    }

    public void ApplyFacts(HostFacts f)
    {
        if (f.Os is not null) HostOs = f.Os;
        if (f.Sampler is not null) SamplerVersion = f.Sampler;
    }

    /// <summary>Takes the parts of one tab from a <c>detail</c> frame. The other parts are ignored.</summary>
    public void ApplyDetail(DetailTab tab, LiveDetail d)
    {
        var now = d.Ts;
        var rebuild = false;
        if ((tab is DetailTab.Processes or DetailTab.Disks or DetailTab.Health or DetailTab.Agents) && d.Procs is { } p)
        {
            LongProcs = _longProcTracker.Observe(p.Items, p.Skipped == true, now, LongProcRule, IgnoredProcs);
            ProcsSkippedTotal = p.Skipped == true ? p.Total : null;
            if (p.Skipped != true) Procs.Append(now, p.Root, p.Items);
            rebuild = true;
        }
        if (d.Agents is { } agents) ApplyAgents(agents, now);
        switch (tab)
        {
            case DetailTab.Ports when d.Ports is { } pl:
                Ports = pl;
                PortsAvailable = true;
                break;
            case DetailTab.Disks:
                if (d.Disks is { Count: > 0 } disks) Disk.AppendCapacity(now, disks);
                if (d.DiskIo is { } dio) Disk.AppendIo(now, dio.Devices);
                break;
            case DetailTab.Health when d.Health is { } h:
                _healthInfo = h;
                MemPressured = HealthPressure(h, MacPressureCritical);
                rebuild = true;
                break;
        }
        if (rebuild) RebuildHealth(now);
    }

    private void ApplyAgents(AgentList list, DateTime t)
    {
        Agents.Append(new AgentSeries.Snapshot(t, list));
        AgentsAvailable = true;
        if (LiveSource != LiveSource.Cloud)
            PublishOffenders(_agentTracker.Observe(list, t, Cores, MemTotal, AiRule));
        OnPropertyChanged(nameof(Agents));
    }

    private void PublishOffenders(IReadOnlyList<AgentOffender> found)
    {
        if (found.Count == 0 && AgentOffenders.Count == 0) return;
        var ids = found.Select(o => o.Id).ToHashSet();
        foreach (var id in _agentTraces.Keys.Where(id => !ids.Contains(id)).ToList()) _agentTraces.Remove(id);
        AgentOffenders = found.Select(o => _agentTraces.TryGetValue(o.Id, out var d) ? o with { Trace = d } : o).ToList();
    }

    /// <summary>Keeps the trace of an offender until the alert closes.</summary>
    public void SetTrace(string offenderId, AgentDetail detail)
    {
        var i = -1;
        for (var n = 0; n < AgentOffenders.Count; n++)
            if (AgentOffenders[n].Id == offenderId) { i = n; break; }
        if (i < 0) return;
        _agentTraces[offenderId] = detail;
        var next = AgentOffenders.ToList();
        next[i] = next[i] with { Trace = detail };
        AgentOffenders = next;
    }

    /// <summary>Pushes the global rule for AI sessions. Turning it off clears the offenders at once.</summary>
    public void ApplyAiSessionRule(AiSessionRule rule)
    {
        if (rule == AiRule) return;
        AiRule = rule;
        if (rule.Enabled) return;
        _agentTracker.Reset();
        PublishOffenders([]);
    }

    /// <summary>Follows a reachability event of the cloud.</summary>
    public void MarkReachable(bool reachable)
    {
        if (!reachable) { MarkOffline("Cloud lost the host"); return; }
        NoDataSince = null;
        LastError = null;
        OfflineReason = null;
        StaleBaseline = DateTime.UtcNow;
    }

    /// <summary>Sets <see cref="HealthScore"/> from the last values and adds a point to the score series.</summary>
    private void RefreshScore(DateTime now)
    {
        HealthScore = HealthScore.Evaluate(_healthInfo, _scoreDisks,
            CpuPct / 100, MemPct / 100, DiskMaxPct / 100,
            LongProcs, Thresholds, Muted, kernelCriticalOnly: MemPressureOverridden);
        HealthScoreSeries.Append(now, HealthScore.Score);
    }

    private void RebuildHealth(DateTime now)
    {
        Health = HealthStatus.Evaluate(_healthInfo, null, Thresholds, LongProcs, now, MemPressureOverridden);
        _scoreDisks = null;
        RefreshScore(now);
        _windows[AlertMetric.Health].Record(now, Health.AlertWindowLevel(Muted), AlertRules.For(AlertMetric.Health).SustainSeconds);
    }

    private void RecordWindows(DateTime now)
    {
        foreach (var (m, w) in _windows)
            if (m != AlertMetric.Health) w.Record(now, RawLevel(m), AlertRules.For(m).SustainSeconds);
    }

    /// <summary>Unsustained level of the latest sample. Drives the card colors.</summary>
    public HealthLevel RawLevel(AlertMetric m) => m switch
    {
        AlertMetric.Cpu => Level(CpuPct, Thresholds.CpuWarn, Thresholds.CpuCritical),
        AlertMetric.Mem => Level(MemPct, Thresholds.MemWarn, Thresholds.MemCritical),
        AlertMetric.Disk => Level(DiskMaxPct, Thresholds.DiskWarn, Thresholds.DiskCritical),
        _ => Health.Level,
    };

    /// <summary>Sustain-gated level that drives notifications.</summary>
    public HealthLevel AlertLevel(AlertMetric m)
    {
        if (Muted.Mutes(m)) return HealthLevel.Nominal;
        var rule = AlertRules.For(m);
        var sustained = _windows[m].Level(rule.SustainSeconds, AlertRules.Tolerance);
        return m switch
        {
            AlertMetric.Mem => MemPressured switch
            {
                true when RawLevel(m) >= HealthLevel.Warn => HealthLevel.Critical,
                false => sustained > HealthLevel.Warn ? HealthLevel.Warn : sustained,
                _ => sustained,
            },
            // Inodes run out like disk space: no sustain.
            AlertMetric.Health => (HealthLevel)Math.Max((int)sustained, (int)(Muted.Mutes(HealthSignal.Inodes) ? HealthLevel.Nominal : Health.TintOf(HealthSignal.Inodes))),
            _ => sustained,
        };
    }

    /// <summary>Worst sustained level of the host, with a warn for long processes when the rule notifies.</summary>
    public HealthLevel HostAlertLevel()
    {
        var level = Enum.GetValues<AlertMetric>().Max(AlertLevel);
        return LongProcs.Count > 0 && LongProcRule.Notifies && level < HealthLevel.Warn ? HealthLevel.Warn : level;
    }

    /// <summary>
    /// Push the effective long-running rule. The global ignore list applies also under a
    /// custom rule. Ignored names leave the list at once. Returns true on a change.
    /// </summary>
    public bool ApplyLongProc(Node node, LongProcRule global)
    {
        var rule = node.CustomLongProc ?? global;
        return ApplyLongProc(rule, rule.IgnoreSet(global.Ignore, node.IgnoredProcs));
    }

    /// <summary>Push a long-running rule and its lowercase ignore set. Returns true on a change.</summary>
    public bool ApplyLongProc(LongProcRule rule, IReadOnlySet<string> ignored)
    {
        if (rule == LongProcRule && ignored.SetEquals(IgnoredProcs)) return false;
        LongProcRule = rule;
        IgnoredProcs = ignored;
        if (!rule.Enabled) _longProcTracker.Reset();
        LongProcs = rule.Enabled
            ? LongProcs.Where(p => !ignored.Contains(p.Name.ToLowerInvariant())).ToList()
            : Array.Empty<LongProc>();
        return true;
    }

    /// <summary>
    /// Takes all rules from the cloud: thresholds, timing, mutes and the long-running rule.
    /// A muted long-running alert stops the tint only.
    /// </summary>
    public void ApplyCloudRules(RemoteEffectiveRules r)
    {
        Thresholds = r.Thresholds;
        AlertRules = r.Alerts;
        MemPressureOverridden = r.IsHostPair(ThresholdMetric.MemPressure);
        Muted = r.Muted;
        var rule = r.Muted.Contains(AlertSignal.Long) ? r.LongProc with { Notify = AlertNotify.Off } : r.LongProc;
        ApplyLongProc(rule, rule.IgnoreSet(r.Ignore));
    }

    /// <summary>Load stored process history and replay it, so a restart does not wait the sustain time again.</summary>
    public void HydrateProcs(IReadOnlyList<HistoryStore.ProcHistoryRow> rows)
    {
        Procs.Replace(rows.Select(r => new ProcSeries.Snapshot(r.T, r.Root, r.Items)));
        Procs.Hydrated = true;
        _longProcTracker.Reset();
        foreach (var r in rows)
            if (r.Items.Count > 0)
                LongProcs = _longProcTracker.Observe(r.Items, false, r.T, LongProcRule, IgnoredProcs);
    }

    /// <summary>Replay stored agent snapshots (oldest first) from a prior session.</summary>
    public void HydrateAgents(IEnumerable<HistoryStore.AgentHistoryRow> rows)
    {
        var snapshots = rows.Select(r => new AgentSeries.Snapshot(r.T, r.List)).ToList();
        Agents.Replace(snapshots);
        if (snapshots.Count > 0) AgentsAvailable = true;
        OnPropertyChanged(nameof(Agents));
    }

    /// <summary>A failed poll: the host is offline with this reason.</summary>
    public void MarkOffline(string reason)
    {
        ResetAlerts();
        LastError = reason;
        // The watchdog owns the reason text while no data arrives.
        if (NoDataSince == null) OfflineReason = reason;
    }

    /// <summary>Restart the stale check from <paramref name="now"/>, e.g. after a wake from sleep.</summary>
    public void ResetStaleBaseline(DateTime now) => StaleBaseline = now;

    /// <summary>
    /// Watchdog step: mark the host offline when no sample arrived for longer
    /// than <paramref name="limit"/>. Returns true when this call starts the no-data state.
    /// </summary>
    public bool CheckStale(DateTime now, TimeSpan limit)
    {
        if (LiveSource == LiveSource.Cloud) return false;
        if (!EverConnected) return false;
        var reference = LastIngestAt is DateTime l && l > StaleBaseline ? l : StaleBaseline;
        var age = now - reference;
        if (age <= limit) return false;
        var reason = $"no data for {ShortDuration.Text(age)}";
        if (LastError is { Length: > 0 } err) reason += $" ({err})";
        OfflineReason = reason;
        if (NoDataSince != null) return false;
        NoDataSince = now;
        ResetAlerts();
        return true;
    }

    /// <summary>Drop sustain history, e.g. after the host was unreachable.</summary>
    public void ResetAlerts()
    {
        foreach (var w in _windows.Values) w.Reset();
        _lastSwapUsed = null;
        _longProcTracker.Reset();
        LongProcs = Array.Empty<LongProc>();
        _agentTracker.Reset();
        PublishOffenders([]);
    }

    private static HealthLevel Level(double? pct, double warn, double critical)
    {
        if (pct is not double v) return HealthLevel.Nominal;
        var f = v / 100.0;
        return f >= critical ? HealthLevel.Critical : f >= warn ? HealthLevel.Warn : HealthLevel.Nominal;
    }

    private double MacPressureCritical => Thresholds.HealthOrDefault.MacMemPressure.Critical;

    private static bool? MemPressureOf(Sample s, double macCritical, long? prevSwapUsed, double? elapsed)
    {
        if (HealthPressure(s.Health, macCritical) is bool p) return p;
        if (s.Swap.Total > 0 && prevSwapUsed is long prev && elapsed is double dt && dt > 0)
            return (s.Swap.Used - prev) / dt >= SwapGrowthPressuredBps;
        return null;
    }

    private static bool? HealthPressure(HealthInfo? h, double macCritical)
    {
        if (h?.Psi is { } psi) return psi.MemFull >= PsiMemFullPressured || psi.MemSome >= PsiMemSomePressured;
        if (h?.MemPressurePct is int pct) return pct >= macCritical;
        if (h?.MemPressure is int mp) return mp == 4;
        return null;
    }
}
