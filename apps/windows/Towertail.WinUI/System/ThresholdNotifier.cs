using System.Globalization;
using Towertail.WinUI.State;

namespace Towertail.WinUI.SystemServices;

/// <summary>Receives one toast.</summary>
public interface INotificationSink
{
    /// <param name="focus">The session that a tap selects in the Agents tab. Null for other toasts.</param>
    void Notify(string title, string body, Guid hostId, string metric, AgentFocus? focus = null);
}

/// <summary>
/// Per-(host, metric) finite state machine over the sustain-gated alert level, with per-rule
/// notify gates, debounce, and snooze. Mirrors ThresholdNotifier.swift.
/// </summary>
public sealed class ThresholdNotifier
{
    public enum Severity { Nominal, Warn, Critical }
    public enum Metric { Cpu, Mem, Disk, Health, NoData, LongProc, AiSession }

    private readonly ServerSettings _settings;
    private readonly NodeStore _nodes;
    private readonly Dictionary<(Guid, Metric), Severity> _state = new();
    private readonly Dictionary<(Guid, Metric), DateTime> _lastNotified = new();
    private readonly object _lock = new();
    /// <summary>Hosts in the no-data state, so each episode notifies one time.</summary>
    private readonly HashSet<Guid> _noDataActive = new();
    /// <summary>Keys flagged at the last evaluation, so each process notifies one time.</summary>
    private readonly Dictionary<Guid, HashSet<LongProcKey>> _longProcSeen = new();
    private readonly Dictionary<(Guid, LongProcKey), DateTime> _longProcFired = new();
    /// <summary>The same for AI session offenders. The key is the host and <see cref="AgentOffender.Id"/>.</summary>
    private readonly Dictionary<Guid, HashSet<string>> _agentSeen = new();
    private readonly Dictionary<(Guid, string), DateTime> _agentFired = new();

    public event EventHandler<NotifyPayload>? Raised;

    public ThresholdNotifier(ServerSettings settings, NodeStore nodes)
    {
        _settings = settings;
        _nodes = nodes;
    }

    /// <summary>Sends each raised notification to the sink as a toast.</summary>
    public void Forward(INotificationSink sink)
        => Raised += (_, p) => sink.Notify(p.Title(_nodes.ById(p.NodeId)?.DisplayName ?? ""), p.Text, p.NodeId, p.Tab, p.Focus);

    /// <summary>
    /// Fires on escalation of the sustain-gated alert level. A downgrade only updates
    /// state, so the next escalation can fire again.
    /// </summary>
    public void Evaluate(ServerViewModel vm)
    {
        var node = vm.Node;
        if (vm.CpuPct is double cpu) Check(node, vm, Metric.Cpu, AlertMetric.Cpu, cpu / 100.0);
        if (vm.MemPct is double mem) Check(node, vm, Metric.Mem, AlertMetric.Mem, mem / 100.0);
        if (vm.DiskMaxPct is double disk) Check(node, vm, Metric.Disk, AlertMetric.Disk, disk / 100.0);
        Check(node, vm, Metric.Health, AlertMetric.Health, (double)vm.Health.Level, vm.Health.BodyExcept(vm.Muted));
    }

    private void Check(Node node, ServerViewModel vm, Metric m, AlertMetric am, double value, string? body = null)
    {
        var level = vm.AlertLevel(am);
        var sev = level switch
        {
            HealthLevel.Critical => Severity.Critical,
            HealthLevel.Warn => Severity.Warn,
            _ => Severity.Nominal,
        };
        Severity prior;
        lock (_lock)
        {
            prior = _state.GetValueOrDefault((node.Id, m), Severity.Nominal);
            _state[(node.Id, m)] = sev;
        }
        if (sev <= prior) return;

        if (!vm.AlertRules.For(am).Allows(level)) return;
        if (node.IsSnoozed) return;
        if (!_settings.NotificationsEnabled) return;
        if (sev == Severity.Warn && !(_settings.NotifyWarn && node.NotifyOnWarn)) return;
        if (sev == Severity.Critical && !(_settings.NotifyCritical && node.NotifyOnCritical)) return;

        lock (_lock)
        {
            var last = _lastNotified.GetValueOrDefault((node.Id, m), DateTime.MinValue);
            if ((DateTime.UtcNow - last).TotalSeconds < _settings.NotifyDebounceSeconds) return;
            _lastNotified[(node.Id, m)] = DateTime.UtcNow;
        }

        Raised?.Invoke(this, new NotifyPayload(node.Id, m, sev, value, body));
    }

    /// <summary>One critical notification when a host enters the no-data state.</summary>
    public void EvaluateNoData(ServerViewModel vm, DateTime now)
    {
        var node = vm.Node;
        if (vm.NoDataSince is not DateTime since)
        {
            lock (_lock) _noDataActive.Remove(node.Id);
            return;
        }
        lock (_lock)
            if (!_noDataActive.Add(node.Id)) return;
        if (!_settings.NotificationsEnabled || !_settings.NotifyCritical || !node.NotifyOnCritical) return;
        if (node.IsSnoozed) return;
        lock (_lock)
        {
            var last = _lastNotified.GetValueOrDefault((node.Id, Metric.NoData), DateTime.MinValue);
            if ((now - last).TotalSeconds < _settings.NotifyDebounceSeconds) return;
            _lastNotified[(node.Id, Metric.NoData)] = now;
        }
        var age = since - (vm.LastIngestAt ?? vm.StaleBaseline);
        Raised?.Invoke(this, new NotifyPayload(node.Id, Metric.NoData, Severity.Critical, age.TotalSeconds, NoDataBody(vm, since)));
    }

    /// <summary>One warn notification for each newly flagged long-running process.</summary>
    public void EvaluateLongProcs(ServerViewModel vm, DateTime? at = null)
    {
        var now = at ?? DateTime.UtcNow;
        var node = vm.Node;
        var current = vm.LongProcs.Select(p => p.Key).ToHashSet();
        List<LongProc> fresh;
        lock (_lock)
        {
            var previous = _longProcSeen.GetValueOrDefault(node.Id) ?? new HashSet<LongProcKey>();
            _longProcSeen[node.Id] = current;
            foreach (var key in _longProcFired.Keys.ToList())
                if (key.Item1 == node.Id && !current.Contains(key.Item2)
                    && (now - _longProcFired[key]).TotalSeconds >= _settings.NotifyDebounceSeconds)
                    _longProcFired.Remove(key);
            fresh = vm.LongProcs.Where(p => !previous.Contains(p.Key)).ToList();
        }
        if (fresh.Count == 0 || !vm.LongProcRule.Notifies) return;
        if (!_settings.NotificationsEnabled || !_settings.NotifyWarn || !node.NotifyOnWarn) return;
        if (node.IsSnoozed) return;
        foreach (var p in fresh)
        {
            lock (_lock)
            {
                if (_longProcFired.TryGetValue((node.Id, p.Key), out var last)
                    && (now - last).TotalSeconds < _settings.NotifyDebounceSeconds)
                    continue;
                _longProcFired[(node.Id, p.Key)] = now;
            }
            Raised?.Invoke(this, new NotifyPayload(node.Id, Metric.LongProc, Severity.Warn, p.CpuPct, LongProcBody(p, now)));
        }
    }

    /// <summary>One notification for each new AI session offender. The rule level picks warn or critical.</summary>
    public void EvaluateAgents(ServerViewModel vm, DateTime? at = null)
    {
        var now = at ?? DateTime.UtcNow;
        var node = vm.Node;
        var offenders = vm.AgentOffenders;
        var current = offenders.Select(o => o.Id).ToHashSet();
        List<AgentOffender> fresh;
        lock (_lock)
        {
            var previous = _agentSeen.GetValueOrDefault(node.Id) ?? new HashSet<string>();
            _agentSeen[node.Id] = current;
            foreach (var key in _agentFired.Keys.ToList())
                if (key.Item1 == node.Id && !current.Contains(key.Item2)
                    && (now - _agentFired[key]).TotalSeconds >= _settings.NotifyDebounceSeconds)
                    _agentFired.Remove(key);
            fresh = offenders.Where(o => !previous.Contains(o.Id)).ToList();
        }
        if (fresh.Count == 0 || !_settings.NotificationsEnabled || node.IsSnoozed) return;
        foreach (var o in fresh)
        {
            if (!vm.AiRule.Allows(o.Critical)) continue;
            var allowed = o.Critical
                ? _settings.NotifyCritical && node.NotifyOnCritical
                : _settings.NotifyWarn && node.NotifyOnWarn;
            if (!allowed) continue;
            lock (_lock)
            {
                if (_agentFired.TryGetValue((node.Id, o.Id), out var last)
                    && (now - last).TotalSeconds < _settings.NotifyDebounceSeconds)
                    continue;
                _agentFired[(node.Id, o.Id)] = now;
            }
            Raised?.Invoke(this, new NotifyPayload(node.Id, Metric.AiSession, o.Critical ? Severity.Critical : Severity.Warn,
                o.Value, AgentBody(o, now), new AgentFocus(o.Key)));
        }
    }

    /// <summary>"Slack thread" (Claude Code in Orca) uses 4.8 cores for 6m. swift-test › swiftpm-testing-helper 481%.</summary>
    /// <remarks>Before the trace is read, the path is the <c>top</c> process of the session.</remarks>
    public static string AgentBody(AgentOffender o, DateTime now)
    {
        var time = ShortDuration.Text(now - o.Since);
        var cores = $"{(o.CpuPct / 100).ToString("0.0", CultureInfo.InvariantCulture)} cores";
        string s;
        if (o.Key is null) s = $"All AI sessions use {cores} for {time}.";
        else
        {
            var title = o.Title.Length > 40 ? o.Title[..39] + "…" : o.Title;
            var place = o.Driver is { } d ? $" in {AgentNames.Driver(d)}" : "";
            var uses = o.Limit == AiSessionLimitKind.SessionMemory ? $"{DiskSize.Format(o.Rss)} of memory" : cores;
            s = $"\"{title}\" ({o.Agent}{place}) uses {uses} for {time}.";
        }
        if (o.HeaviestPath is { } path && o.HeaviestCpu is double cpu)
            s += $" {path} {Math.Round(cpu):0}%.";
        return s;
    }

    /// <summary>"OrbStack Helper (pid 812) at 85% CPU for 32m. Started 3d ago."</summary>
    public static string LongProcBody(LongProc p, DateTime now)
    {
        var s = $"{p.ShortName} (pid {p.Pid}) at {Math.Round(p.CpuPct):0}% CPU for {ShortDuration.Text(p.HighFor(now))}.";
        if (p.StartTs is DateTime start) s += $" Started {ShortDuration.Age(now - start.ToUniversalTime())} ago.";
        return s;
    }

    /// <summary>"No sample for 3m. Last error: timeout."</summary>
    public static string NoDataBody(ServerViewModel vm, DateTime since)
    {
        var s = $"No sample for {ShortDuration.Text(since - (vm.LastIngestAt ?? vm.StaleBaseline))}.";
        if (vm.LastError is { Length: > 0 } err) s += $" Last error: {err}.";
        return s;
    }

    public sealed record NotifyPayload(Guid NodeId, Metric Metric, Severity Severity, double Value, string? Body = null, AgentFocus? Focus = null)
    {
        /// <summary>"web1: CPU Critical", "web1: no data", "web1: long-running process".</summary>
        public string Title(string host) => Metric switch
        {
            Metric.NoData => $"{host}: no data",
            Metric.LongProc => $"{host}: long-running process",
            Metric.AiSession => $"{host}: AI session over limit",
            _ => $"{host}: {Metric.ToString().ToUpperInvariant()} {(Severity == Severity.Critical ? "Critical" : "Warning")}",
        };

        public string Text => !string.IsNullOrEmpty(Body) ? Body : Metric switch
        {
            Metric.Cpu => $"CPU at {Math.Round(Value * 100):0}%",
            Metric.Mem => $"Memory at {Math.Round(Value * 100):0}%",
            Metric.Disk => $"Disk at {Math.Round(Value * 100):0}%",
            _ => "Threshold crossed",
        };

        /// <summary>The full-view tab that a tap opens. No-data and long processes open the CPU tab.</summary>
        public string Tab => Metric switch
        {
            Metric.Mem => "mem",
            Metric.Disk => "disk",
            Metric.Health => "health",
            Metric.AiSession => "ai_session",
            _ => "cpu",
        };
    }
}
