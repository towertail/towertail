namespace Towertail.WinUI.State;

/// <summary>
/// One process group in the offenders table. A cloud series has its own start and step.
/// <see cref="Variant"/> tells apart two rows of one key (a split by repository).
/// <see cref="Session"/> is the AI session of the newest row. A cloud row has none: rollups have no session.
/// </summary>
public sealed record Offender(ProcessRef Ref, double Avg, double Peak, long RssMax, TimeSpan HighFor, IReadOnlyList<double> Series,
    DateTime? SeriesFrom = null, TimeSpan? SeriesStep = null, string Variant = "",
    AgentLabel? Session = null)
{
    public string Id => Ref.Key + Variant;

    /// <summary>The time of point <paramref name="i"/> of <see cref="Series"/> in a window.</summary>
    public DateTime TimeOf(int i, (DateTime From, DateTime To) window)
        => SeriesFrom is { } from && SeriesStep is { } step
            ? from + i * step
            : window.From + TimeSpan.FromSeconds(i * (window.To - window.From).TotalSeconds / Math.Max(Series.Count, 1));

    /// <summary>The row of a cloud answer. The time at 50 % CPU or more counts the points of the series.</summary>
    public static Offender FromRemote(Backend.RemoteOffender r, Backend.RemoteOffenders response)
    {
        TimeSpan? step = response.SeriesStepS is int s ? TimeSpan.FromSeconds(s) : null;
        var cpu = (IReadOnlyList<double>?)r.Series?.Cpu ?? Array.Empty<double>();
        var high = cpu.Count(v => v >= OffenderRanking.HighCpu) * (step ?? TimeSpan.Zero);
        return new Offender(new ProcessRef(r.Key, null, r.Name, r.Cmd), r.CpuPctAvg, r.CpuPctMax,
            (long)Math.Min(r.RssMax, long.MaxValue), high, cpu, response.SeriesFrom, step, r.Repo ?? "");
    }
}

/// <summary>
/// Ranks the processes of a window. Groups the PIDs of one command, averages over all
/// snapshots of the window and keeps <c>points</c> values for the sparkline.
/// </summary>
public sealed class OffenderRanking
{
    public const double HighCpu = 50;

    private sealed class Acc
    {
        public required ProcessRef Ref;
        public double Sum, Peak, IoSum;
        public long RssMax;
        public double HighSeconds;
        public int? AgentPid;
        public readonly Dictionary<int, double> PerBucket = new();
    }

    private readonly IReadOnlyList<Offender> _offenders;

    public OffenderRanking(IEnumerable<ProcSeries.Snapshot> snapshots, (DateTime From, DateTime To) window, ProcSort by, int points = 60,
        IReadOnlyDictionary<int, AgentLabel>? sessions = null)
    {
        var snaps = snapshots.Where(s => s.T >= window.From && s.T <= window.To).OrderBy(s => s.T).ToList();
        if (snaps.Count == 0 || points <= 0)
        {
            _offenders = Array.Empty<Offender>();
            return;
        }
        var step = (window.To - window.From).TotalSeconds / points;
        var groups = new Dictionary<string, Acc>();
        for (var i = 0; i < snaps.Count; i++)
        {
            var snap = snaps[i];
            var dt = i + 1 < snaps.Count ? (snaps[i + 1].T - snap.T).TotalSeconds
                : i > 0 ? (snap.T - snaps[i - 1].T).TotalSeconds : 0;
            var bucket = step > 0 ? Math.Min(points - 1, (int)((snap.T - window.From).TotalSeconds / step)) : 0;
            var perGroup = new Dictionary<string, (double Cpu, long Rss, double Io, ProcessRef Ref, int? Agent, double AgentCpu)>();
            foreach (var p in snap.Items)
            {
                var r = ProcessRef.Local(p);
                perGroup.TryGetValue(r.Key, out var g);
                // The heaviest row of the group that has a session.
                var heavier = p.AgentPid is not null && (g.Agent is null || p.CpuPct >= g.AgentCpu);
                perGroup[r.Key] = (g.Cpu + p.CpuPct, g.Rss + p.Rss,
                    g.Io + Math.Max(p.ReadBps ?? 0, 0) + Math.Max(p.WriteBps ?? 0, 0), g.Ref ?? r,
                    heavier ? p.AgentPid : g.Agent, heavier ? p.CpuPct : g.AgentCpu);
            }
            foreach (var (key, g) in perGroup)
            {
                if (!groups.TryGetValue(key, out var acc)) groups[key] = acc = new Acc { Ref = g.Ref };
                acc.Sum += g.Cpu;
                acc.IoSum += g.Io;
                acc.Peak = Math.Max(acc.Peak, g.Cpu);
                acc.RssMax = Math.Max(acc.RssMax, g.Rss);
                if (g.Cpu >= HighCpu) acc.HighSeconds += dt;
                acc.PerBucket[bucket] = Math.Max(acc.PerBucket.GetValueOrDefault(bucket), g.Cpu);
                // A later snapshot replaces the session.
                acc.AgentPid = g.Agent ?? acc.AgentPid;
            }
        }
        double n = snaps.Count;
        _offenders = groups.Values
            .Select(a =>
            {
                var avg = a.Sum / n;
                var key = by switch { ProcSort.Cpu => avg, ProcSort.Rss => (double)a.RssMax, _ => a.IoSum / n };
                var series = Enumerable.Range(0, points).Select(b => a.PerBucket.GetValueOrDefault(b)).ToList();
                return (Offender: new Offender(a.Ref, avg, a.Peak, a.RssMax, TimeSpan.FromSeconds(a.HighSeconds), series,
                    Session: AgentLabels.For(a.AgentPid, sessions)), Key: key);
            })
            .OrderByDescending(x => x.Key)
            .ThenBy(x => x.Offender.Ref.Key, StringComparer.Ordinal)
            .Select(x => x.Offender)
            .ToList();
    }

    public IReadOnlyList<Offender> Top(int n) => _offenders.Take(n).ToList();
}
