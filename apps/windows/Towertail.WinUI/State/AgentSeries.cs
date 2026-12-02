namespace Towertail.WinUI.State;

/// <summary>
/// A time window of <c>agents</c> blocks, like <see cref="ProcSeries"/>. The sampler sends
/// the full context on each sample, so the series stores each block as sent.
/// </summary>
public sealed class AgentSeries
{
    public sealed record Snapshot(DateTime T, AgentList List);

    private readonly List<Snapshot> _snapshots = new();
    private readonly object _lock = new();
    private readonly TimeSpan _retention;

    public AgentSeries(TimeSpan? retention = null) => _retention = retention ?? ProcSeries.Retention;

    public int Count { get { lock (_lock) return _snapshots.Count; } }

    public Snapshot? Latest
    {
        get
        {
            lock (_lock) return _snapshots.Count == 0 ? null : _snapshots[^1];
        }
    }

    public void Append(Snapshot s)
    {
        lock (_lock)
        {
            _snapshots.Add(s);
            TrimLocked();
        }
    }

    /// <summary>Replaces the buffer in one step (oldest first).</summary>
    public void Replace(IEnumerable<Snapshot> snapshots)
    {
        lock (_lock)
        {
            _snapshots.Clear();
            _snapshots.AddRange(snapshots);
            TrimLocked();
        }
    }

    /// <summary>The newest snapshot not after <paramref name="t"/>, else the oldest.</summary>
    public Snapshot? At(DateTime t)
    {
        lock (_lock) return AtLocked(t);
    }

    /// <summary><c>agents.cpu_pct</c> of the snapshots inside the range, oldest first.</summary>
    public IReadOnlyList<TimedValue> CpuPoints(DateTime from, DateTime to)
    {
        lock (_lock)
            return _snapshots.Where(s => s.T >= from && s.T <= to)
                .Select(s => new TimedValue(s.T, s.List.CpuPct)).ToList();
    }

    /// <summary>
    /// Agent pid to label, from the items and the idle items of the snapshot at
    /// <paramref name="at"/>, or of the latest snapshot.
    /// </summary>
    public IReadOnlyDictionary<int, AgentLabel> Labels(DateTime? at = null)
    {
        Snapshot? snap;
        lock (_lock) snap = at is DateTime t ? AtLocked(t) : _snapshots.Count == 0 ? null : _snapshots[^1];
        var map = new Dictionary<int, AgentLabel>();
        if (snap is null) return map;
        foreach (var i in snap.List.Items)
            map[i.Pid] = new AgentLabel(i.Key, i.DisplayTitle, i.AgentName, i.PrimaryDriver?.Kind);
        foreach (var i in snap.List.Idle.Items ?? [])
            map[i.Pid] = new AgentLabel(i.Key, TitleOf(i), AgentNames.Agent(i.Kind), i.Driver);
        return map;
    }

    public static string TitleOf(AgentIdleItem i)
        => !string.IsNullOrEmpty(i.Session?.Title) ? i.Session.Title : $"{i.Kind} {i.Pid}";

    private Snapshot? AtLocked(DateTime t)
    {
        if (_snapshots.Count == 0) return null;
        Snapshot? best = null;
        foreach (var s in _snapshots)
        {
            if (s.T <= t) best = s;
            else break;
        }
        return best ?? _snapshots[0];
    }

    private void TrimLocked()
    {
        var cutoff = DateTime.UtcNow - _retention;
        var keep = 0;
        while (keep < _snapshots.Count && _snapshots[keep].T < cutoff) keep++;
        if (keep > 0) _snapshots.RemoveRange(0, keep);
    }
}
