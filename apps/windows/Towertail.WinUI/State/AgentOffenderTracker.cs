using System.Globalization;
using Towertail.WinUI.SystemServices;

namespace Towertail.WinUI.State;

/// <summary>The four limits of <see cref="AiSessionRule"/>.</summary>
public enum AiSessionLimitKind { SessionCpu, SessionHostShare, SessionMemory, AllAi }

public static class AiSessionLimitKinds
{
    /// <summary>The limit names of the server <c>AgentOver</c>.</summary>
    public static AiSessionLimitKind? FromWire(string limit) => limit switch
    {
        "sessionCpu" => AiSessionLimitKind.SessionCpu,
        "sessionHost" => AiSessionLimitKind.SessionHostShare,
        "sessionMem" => AiSessionLimitKind.SessionMemory,
        "totalCpu" => AiSessionLimitKind.AllAi,
        _ => null,
    };

    public static string Wire(this AiSessionLimitKind kind) => kind switch
    {
        AiSessionLimitKind.SessionCpu => "sessionCpu",
        AiSessionLimitKind.SessionHostShare => "sessionHost",
        AiSessionLimitKind.SessionMemory => "sessionMem",
        _ => "totalCpu",
    };

    /// <summary>"Session CPU ≥ 50% of host for 2 min".</summary>
    public static string RuleText(this AiSessionLimitKind kind, AiSessionRule rule)
    {
        var l = rule.Limit(kind);
        var pct = (long)Math.Round(l.Pct, MidpointRounding.AwayFromZero);
        var time = AlertText.Sustain(l.SustainSeconds);
        return kind switch
        {
            AiSessionLimitKind.SessionCpu => $"Session CPU ≥ {pct}% for {time}",
            AiSessionLimitKind.SessionHostShare => $"Session CPU ≥ {pct}% of host for {time}",
            AiSessionLimitKind.SessionMemory => $"Session memory ≥ {pct}% of host for {time}",
            _ => $"All AI sessions ≥ {pct}% of host CPU for {time}",
        };
    }
}

/// <summary>One AI session (or all sessions) over one limit for the sustain time.</summary>
/// <param name="Key">Null for the "all AI" limit.</param>
/// <param name="Value">In the unit of the limit: percent of one core, or percent of the host.</param>
/// <param name="CpuPct">Latest CPU (top convention) of the session, or of all sessions.</param>
/// <param name="Trace">The detail that was read when the alert opened.</param>
public sealed record AgentOffender(
    AgentKey? Key, AiSessionLimitKind Limit, bool Critical, DateTime Since, double Value, string Title, string Agent,
    string? Driver, double CpuPct = 0, long Rss = 0, AgentTop? Top = null, AgentDetail? Trace = null)
{
    public string Id => MakeId(Key, Limit);

    public static string MakeId(AgentKey? key, AiSessionLimitKind limit)
        => key is { } k
            ? $"{k.Pid}:{(long)(k.Start.ToUniversalTime() - DateTime.UnixEpoch).TotalSeconds}:{limit}"
            : $"all:{limit}";

    public HealthLevel Level => Critical ? HealthLevel.Critical : HealthLevel.Warn;

    /// <summary>The over-limit row of the Agents tab. The "all AI" limit has no session row.</summary>
    public AgentOver? AsOver
        => Key is { } k ? new AgentOver(k.Pid, k.Start, Limit.Wire(), Critical ? "critical" : "warn", Since) : null;

    /// <summary>The path from the driver to the heaviest process, with usage. Null without a trace.</summary>
    public string? TraceText
    {
        get
        {
            if (Trace?.Agent is not { } agent) return null;
            var list = new AgentList(1, 1, agent.CpuPct, agent.Rss, agent.Procs, new AgentIdle(0, 0, 0), [agent]);
            var tree = AgentTree.Build(list, [], AgentGrouping.Driver).WithDetail(Trace.Key, Trace);
            var session = AgentRowId.Session(Trace.Key);
            return tree.TraceText(tree.Find(session)?.Heaviest?.Id ?? session);
        }
    }

    /// <summary>The last two names on the path to the heaviest process, "swift-test › swiftpm-testing-helper".</summary>
    public string? HeaviestPath
    {
        get
        {
            if (Trace is null) return Top?.Name;
            var rows = new Dictionary<int, ProcSample>();
            foreach (var p in Trace.Tree) rows.TryAdd(p.Pid, p);
            var hot = Trace.Tree.MaxBy(p => p.CpuPct);
            if (hot is null) return Top?.Name;
            var names = new List<string> { hot.Name };
            var next = hot.Ppid;
            while (next is int pid && pid != Trace.Pid && rows.TryGetValue(pid, out var row) && names.Count < 2)
            {
                names.Insert(0, row.Name);
                next = row.Ppid;
            }
            return string.Join(" › ", names);
        }
    }

    /// <summary>CPU of the heaviest process, from the trace or the <c>Top</c> of the item.</summary>
    public double? HeaviestCpu => Trace is { Tree.Count: > 0 } t ? t.Tree.Max(p => p.CpuPct) : Top?.CpuPct;
}

/// <summary>
/// Follows the AI sessions of one local or SSH host with the window rules of the long-running
/// processes. Each (session, limit) pair has its own window.
/// </summary>
public sealed class AgentOffenderTracker
{
    private readonly record struct WindowKey(AgentKey? Agent, AiSessionLimitKind Limit);

    private sealed class Entry
    {
        public required HighWindow Window;
        public required AgentOffender Offender;
        /// <summary>False when the latest sample did not list the session.</summary>
        public bool Present = true;
    }

    private sealed record Subject(AgentKey? Key, string Title, string Agent, string? Driver, double CpuPct, long Rss, AgentTop? Top);

    private readonly Dictionary<WindowKey, Entry> _entries = new();

    public void Reset() => _entries.Clear();

    /// <summary>
    /// Feeds one sample. A session that is not in the list goes low. <paramref name="cores"/> and
    /// <paramref name="memTotal"/> size the host limits: without them these limits stay low.
    /// </summary>
    public IReadOnlyList<AgentOffender> Observe(AgentList list, DateTime t, int? cores, long? memTotal, AiSessionRule rule)
    {
        if (!rule.Enabled)
        {
            _entries.Clear();
            return [];
        }
        if (_entries.Count > 0 && t < _entries.Values.Max(e => e.Window.LastAt)) _entries.Clear();

        var subjects = list.Items
            .Select(i => new Subject(i.Key, i.DisplayTitle, i.AgentName, i.PrimaryDriver?.Kind, i.CpuPct, i.Rss, i.Top))
            .Concat((list.Idle.Items ?? [])
                .Select(i => new Subject(i.Key, AgentSeries.TitleOf(i), AgentNames.Agent(i.Kind), i.Driver, i.CpuPct, i.Rss, null)));
        var seen = new HashSet<WindowKey>();
        foreach (var s in subjects)
            foreach (var kind in new[] { AiSessionLimitKind.SessionCpu, AiSessionLimitKind.SessionHostShare, AiSessionLimitKind.SessionMemory })
                Feed(kind, s, t, cores, memTotal, rule, seen);
        Feed(AiSessionLimitKind.AllAi, new Subject(null, "All AI sessions", "", null, list.CpuPct, list.Rss, null), t, cores, memTotal, rule, seen);

        foreach (var (key, e) in _entries.ToList())
        {
            if (seen.Contains(key)) continue;
            e.Present = false;
            e.Window.Record(false, t, rule.Limit(key.Limit).SustainSeconds);
        }
        foreach (var (key, e) in _entries.ToList())
            if (!e.Window.HasHigh) _entries.Remove(key);
        return Flagged();
    }

    public IReadOnlyList<AgentOffender> Flagged()
        => _entries.Values
            .Where(e => e is { Present: true, Window: { Flagged: true, HighSince: not null } })
            .Select(e => e.Offender with { Since = e.Window.HighSince!.Value })
            .OrderByDescending(o => o.Critical)
            .ThenByDescending(o => o.Value)
            .ThenBy(o => o.Id, StringComparer.Ordinal)
            .ToList();

    private void Feed(AiSessionLimitKind kind, Subject s, DateTime t, int? cores, long? memTotal, AiSessionRule rule, HashSet<WindowKey> seen)
    {
        var limit = rule.Limit(kind);
        if (!limit.Enabled) return;
        double? value = kind switch
        {
            AiSessionLimitKind.SessionCpu => s.CpuPct,
            AiSessionLimitKind.SessionMemory => memTotal is > 0 ? (double)s.Rss / memTotal.Value * 100 : null,
            _ => cores is > 0 ? s.CpuPct / cores.Value : null,
        };
        var key = new WindowKey(s.Key, kind);
        var high = value is double v && v >= limit.Pct;
        seen.Add(key);
        var offender = MakeOffender(kind, s, limit, value ?? 0, t);
        if (!_entries.TryGetValue(key, out var e))
        {
            if (!high) return;
            e = new Entry { Window = new HighWindow(t), Offender = offender };
            _entries[key] = e;
        }
        e.Offender = offender;
        e.Present = true;
        e.Window.Record(high, t, limit.SustainSeconds);
    }

    private static AgentOffender MakeOffender(AiSessionLimitKind kind, Subject s, AiSessionLimit limit, double value, DateTime since)
        => new(s.Key, kind, limit.Critical, since, value, s.Title, s.Agent, s.Driver, s.CpuPct, s.Rss, s.Top);
}

/// <summary>Reads the detail of each new offender one time, for the trace of its alert.</summary>
public sealed class AgentTraceRecorder(Func<Guid, IAgentHostClient?> clientFor, Func<Action, Task>? marshal = null, Logger? log = null)
{
    private readonly HashSet<(Guid Host, string Offender)> _requested = new();
    private readonly object _lock = new();

    /// <summary>Starts a read for each offender that has no trace yet. A closed alert can read again.</summary>
    public void Sync(Guid host, ServerViewModel vm)
    {
        var offenders = vm.AgentOffenders;
        var ids = offenders.Select(o => o.Id).ToHashSet();
        lock (_lock) _requested.RemoveWhere(r => r.Host == host && !ids.Contains(r.Offender));
        foreach (var o in offenders)
            if (o.Trace is null)
                _ = CaptureAsync(host, o, vm, CancellationToken.None);
    }

    /// <summary>The trace stays if the session ends later: a failed read changes nothing.</summary>
    public async Task CaptureAsync(Guid host, AgentOffender offender, ServerViewModel vm, CancellationToken ct)
    {
        if (offender.Trace is not null || offender.Key is not { } key) return;
        lock (_lock)
            if (!_requested.Add((host, offender.Id))) return;
        if (clientFor(host) is not { } client) return;
        try
        {
            var detail = await client.DetailAsync(key, ct).ConfigureAwait(false);
            void Apply() => vm.SetTrace(offender.Id, detail);
            if (marshal is null) Apply();
            else await marshal(Apply).ConfigureAwait(false);
        }
        catch (OperationCanceledException) { }
        catch (Exception ex)
        {
            log?.Warning($"agents: trace failed host={vm.Node.DisplayName}: {ex.Message}");
        }
    }
}
