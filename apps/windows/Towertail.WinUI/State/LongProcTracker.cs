namespace Towertail.WinUI.State;

/// <summary>Identity of one process across samples. A reused PID with a new start time is a new key.</summary>
public readonly record struct LongProcKey(int Pid, long? StartTicks, string? Name)
{
    public static LongProcKey Of(ProcSample p)
        => new(p.Pid, p.StartTs?.ToUniversalTime().Ticks, p.StartTs is null ? p.Name : null);
}

/// <summary>A process that stayed over the CPU limit for the sustain time.</summary>
public sealed record LongProc(LongProcKey Key, int Pid, string Name, string? Cmd, double CpuPct, DateTime HighSince, DateTime? StartTs)
{
    /// <summary>Name cut at 24 characters, the same as the notification labels.</summary>
    public string ShortName
    {
        get
        {
            var n = string.IsNullOrEmpty(Name) ? $"pid {Pid}" : Name;
            return n.Length > 24 ? n[..23] + "…" : n;
        }
    }

    public TimeSpan HighFor(DateTime now) => now - HighSince;
}

/// <summary>
/// Follows each process of one host over time. It stores only level changes, so a 24 h
/// window stays small. Mirrors LongProcTracker.swift and the server tracker.
/// </summary>
public sealed class LongProcTracker
{
    private sealed class Entry
    {
        public required ProcSample Proc;
        public required HighWindow Window;
        /// <summary>False when the latest sample did not list the key. Such a key keeps its history but is not reported.</summary>
        public bool Present = true;
    }

    private readonly Dictionary<LongProcKey, Entry> _entries = new();

    public int TrackedCount => _entries.Count;
    public int ChangePointCount => _entries.Values.Sum(e => e.Window.ChangeCount);

    public void Reset() => _entries.Clear();

    /// <summary>Feeds one sample. <c>items == null</c> or <paramref name="skipped"/> records nothing, so the last level holds.</summary>
    public IReadOnlyList<LongProc> Observe(IReadOnlyList<ProcSample>? items, bool skipped, DateTime at, LongProcRule rule, IReadOnlySet<string> ignored)
    {
        if (!rule.Enabled)
        {
            _entries.Clear();
            return Array.Empty<LongProc>();
        }
        if (items is null || skipped) return Flagged();
        if (_entries.Count > 0 && at < _entries.Values.Max(e => e.Window.LastAt)) _entries.Clear();

        var seen = new HashSet<LongProcKey>();
        foreach (var p in items)
        {
            if (ignored.Contains(p.Name.ToLowerInvariant())) continue;
            var key = LongProcKey.Of(p);
            if (!seen.Add(key)) continue;
            var high = p.CpuPct >= rule.CpuPct;
            if (_entries.TryGetValue(key, out var e))
            {
                e.Proc = p;
                e.Present = true;
                Record(e, high, at, rule);
            }
            else if (high)
            {
                e = new Entry { Proc = p, Window = new HighWindow(at) };
                Record(e, true, at, rule);
                _entries[key] = e;
            }
        }
        foreach (var (key, e) in _entries.ToList())
        {
            if (seen.Contains(key)) continue;
            if (ignored.Contains(e.Proc.Name.ToLowerInvariant()))
            {
                _entries.Remove(key);
                continue;
            }
            e.Present = false;
            Record(e, false, at, rule);
        }
        foreach (var (key, e) in _entries.ToList())
            if (!e.Window.HasHigh) _entries.Remove(key);
        return Flagged();
    }

    public IReadOnlyList<LongProc> Flagged()
        => _entries
            .Where(kv => kv.Value is { Window: { Flagged: true, HighSince: not null }, Present: true })
            .Select(kv => new LongProc(kv.Key, kv.Value.Proc.Pid, kv.Value.Proc.Name, kv.Value.Proc.Cmd,
                kv.Value.Proc.CpuPct, kv.Value.Window.HighSince!.Value, kv.Value.Proc.StartTs))
            .OrderByDescending(p => p.CpuPct)
            .ToList();

    private static void Record(Entry e, bool high, DateTime t, LongProcRule rule)
        => e.Window.Record(high, t, rule.SustainSeconds);
}
