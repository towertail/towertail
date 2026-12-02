using System.Globalization;

namespace Towertail.WinUI.State;

// The rows of the Agents tab. Pure values: no UI types.

public enum AgentGrouping { Driver, Session }

public enum AgentRowKind { Driver, Session, Process, Idle }

/// <summary>The id stays the same from one sample to the next, so the open state and the selection stay.</summary>
public readonly record struct AgentRowId(string Raw)
{
    public static AgentRowId Idle => new("idle");

    public static AgentRowId Driver(string kind, int? pid) => new($"d:{kind}:{pid ?? 0}");

    public static AgentRowId Session(AgentKey key) => new($"s:{key.Pid}:{Epoch(key.Start)}");

    public static AgentRowId Process(int pid, DateTime? start) => new($"p:{pid}:{(start is DateTime t ? Epoch(t) : 0)}");

    private static long Epoch(DateTime t) => (long)(t.ToUniversalTime() - DateTime.UnixEpoch).TotalSeconds;
}

public sealed record AgentNode(
    AgentRowId Id,
    AgentRowKind Kind,
    string Title,
    string Subtitle,
    int? Pid,
    DateTime? Started,
    double OwnCpu,
    long OwnRss,
    IReadOnlyList<AgentNode> Children,
    // Sums of the node and all nodes under it. A session counts its own
    // processes (from the item) and its sub-agents, not the visible rows.
    double Cpu,
    long Rss,
    int Procs,
    int Sessions,
    AgentItem? Item = null,
    AgentIdleItem? IdleItem = null,
    ProcSample? Proc = null,
    AgentDriver? Driver = null,
    AgentOver? Over = null)
{
    public bool IsSubAgent { get; init; }

    /// <summary>The process row under the node with the most own CPU.</summary>
    public AgentNode? Heaviest
    {
        get
        {
            AgentNode? best = null;
            void Walk(AgentNode n)
            {
                if (n.Kind == AgentRowKind.Process && n.OwnCpu > (best?.OwnCpu ?? -1)) best = n;
                foreach (var c in n.Children) Walk(c);
            }
            foreach (var c in Children) Walk(c);
            return best;
        }
    }

    /// <summary>Rows under the node. A session counts at least its processes.</summary>
    public int DescendantCount
    {
        get
        {
            static int Count(AgentNode n) => n.Children.Sum(c => 1 + Count(c));
            var visible = Count(this);
            return Kind == AgentRowKind.Session ? Math.Max(visible, Procs - 1) : visible;
        }
    }

    internal bool Matches(string q)
    {
        var parts = new List<string?> { Title, Pid?.ToString(), Item?.Kind, IdleItem?.Kind, IdleItem?.Driver, Proc?.Name, Proc?.Cmd };
        if (Item is { } item)
        {
            parts.AddRange([item.AgentName, item.Cwd, item.Repo, item.Session?.Id]);
            foreach (var d in item.Drivers ?? []) parts.AddRange([d.DisplayName, d.Label]);
        }
        if (IdleItem is { } idle)
            parts.AddRange([AgentNames.Agent(idle.Kind), idle.Driver is null ? null : AgentNames.Driver(idle.Driver)]);
        if (Driver is { } driver) parts.AddRange([driver.DisplayName, driver.Label]);
        return parts.Any(p => p?.Contains(q, StringComparison.OrdinalIgnoreCase) == true);
    }
}

public sealed record AgentVisibleRow(AgentNode Node, int Depth, bool IsOpen)
{
    public AgentRowId Id => Node.Id;
}

/// <param name="OtherCpu">CPU of the other processes, in the unit of <c>Cpu</c> (100 is one core).</param>
public sealed record AgentSummary(double Cpu, long Rss, int Procs, int Sessions, int Active, int OverCount, double OtherCpu);

public sealed class AgentTree
{
    public IReadOnlyList<AgentNode> Roots { get; }
    public AgentSummary Summary { get; }

    private readonly Dictionary<AgentRowId, AgentNode> _index = new();
    private readonly Dictionary<AgentRowId, AgentRowId> _parents = new();
    private readonly Source _source;

    private sealed record Source(
        AgentList List,
        IReadOnlyList<ProcSample> Procs,
        AgentGrouping Grouping,
        IReadOnlyDictionary<AgentKey, AgentOver> Offenders,
        double? HostCpuPct,
        int? Cores,
        IReadOnlyDictionary<AgentKey, AgentDetail> Details);

    /// <param name="offenders">The over-limit sessions. A cloud host takes them from <c>list.Over</c>.</param>
    /// <param name="hostCpuPct">The CPU of the host, from 0 to 100.</param>
    public static AgentTree Build(AgentList list, IReadOnlyList<ProcSample> procs, AgentGrouping grouping,
        IReadOnlyDictionary<AgentKey, AgentOver>? offenders = null, double? hostCpuPct = null, int? cores = null)
        => new(new Source(list, procs, grouping, offenders ?? new Dictionary<AgentKey, AgentOver>(),
            hostCpuPct, cores, new Dictionary<AgentKey, AgentDetail>()));

    private AgentTree(Source source) : this(new Builder(source).Roots(), source) { }

    private AgentTree(IReadOnlyList<AgentNode> roots, Source source) : this(roots, source, SummaryOf(roots, source)) { }

    private AgentTree(IReadOnlyList<AgentNode> roots, Source source, AgentSummary summary)
    {
        Roots = roots;
        Summary = summary;
        _source = source;
        IndexRoots(roots);
    }

    private void IndexRoots(IReadOnlyList<AgentNode> roots)
    {
        void Link(AgentNode n, AgentRowId? parent)
        {
            _index.TryAdd(n.Id, n);
            if (parent is AgentRowId p) _parents.TryAdd(n.Id, p);
            foreach (var c in n.Children) Link(c, n.Id);
        }
        foreach (var r in roots) Link(r, null);
    }

    // Queries

    public AgentNode? Find(AgentRowId id) => _index.GetValueOrDefault(id);

    public AgentRowId? ParentOf(AgentRowId id) => _parents.TryGetValue(id, out var p) ? p : null;

    /// <summary>The nodes from the root to the node.</summary>
    public IReadOnlyList<AgentNode> PathTo(AgentRowId id)
    {
        var path = new List<AgentNode>();
        AgentRowId? cur = id;
        while (cur is AgentRowId c && _index.TryGetValue(c, out var n) && path.Count < 64)
        {
            path.Insert(0, n);
            cur = ParentOf(c);
        }
        return path;
    }

    /// <summary>The session row itself, or the session row that holds the node.</summary>
    public AgentNode? SessionOf(AgentRowId id) => PathTo(id).LastOrDefault(n => n.Kind == AgentRowKind.Session);

    /// <summary>The first session row over the limit, in row order.</summary>
    public AgentNode? FirstOver()
    {
        static AgentNode? Find(AgentNode n)
        {
            if (n.Over is not null) return n;
            foreach (var c in n.Children)
                if (Find(c) is { } f) return f;
            return null;
        }
        foreach (var r in Roots)
            if (Find(r) is { } f) return f;
        return null;
    }

    /// <summary>All driver rows open.</summary>
    public IReadOnlySet<AgentRowId> DefaultExpanded()
        => Roots.Where(r => r.Kind == AgentRowKind.Driver).Select(r => r.Id).ToHashSet();

    /// <summary>The rows that "Expand all" opens. The idle row stays closed.</summary>
    public IReadOnlySet<AgentRowId> ExpandableIds()
        => _index.Values.Where(n => n.Children.Count > 0 && n.Kind != AgentRowKind.Idle).Select(n => n.Id).ToHashSet();

    public IReadOnlyList<AgentVisibleRow> VisibleRows(IReadOnlySet<AgentRowId> expanded, bool filterActive)
    {
        var rows = new List<AgentVisibleRow>();
        void Walk(AgentNode n, int depth)
        {
            var open = n.Children.Count > 0 && (filterActive || expanded.Contains(n.Id));
            rows.Add(new AgentVisibleRow(n, depth, open));
            if (open)
                foreach (var c in n.Children) Walk(c, depth + 1);
        }
        foreach (var r in Roots) Walk(r, 0);
        return rows;
    }

    // Changes

    /// <summary>Puts the rows of <c>detail.Tree</c> under the session row, also an idle one.</summary>
    public AgentTree WithDetail(AgentKey key, AgentDetail detail)
    {
        var details = new Dictionary<AgentKey, AgentDetail>(_source.Details) { [key] = detail };
        return new AgentTree(_source with { Details = details });
    }

    /// <summary>Keeps the nodes that match and their ancestors. Sums stay as they are.</summary>
    public AgentTree Filtered(string text)
    {
        var q = text.Trim();
        if (q.Length == 0) return this;
        AgentNode? Prune(AgentNode n)
        {
            var kids = n.Children.Select(Prune).OfType<AgentNode>().ToList();
            return n.Matches(q) || kids.Count > 0 ? n with { Children = kids } : null;
        }
        return new AgentTree(Roots.Select(Prune).OfType<AgentNode>().ToList(), _source, Summary);
    }

    // Text

    /// <summary>The path with usage, for "Copy trace".</summary>
    public string TraceText(AgentRowId id)
        => string.Join(" > ", PathTo(id).Select(n => n.Kind switch
        {
            AgentRowKind.Driver => n.Driver is { Label.Length: > 0 } d ? $"{n.Title} ({d.Label})" : n.Title,
            AgentRowKind.Session =>
                $"{AgentNames.Agent(n.Item?.Kind ?? n.IdleItem?.Kind ?? "")} {n.Pid ?? 0} \"{n.Title}\" {AgentText.Cpu(n.Cpu)}",
            AgentRowKind.Process => $"{n.Title} {n.Pid ?? 0} {AgentText.Cpu(n.OwnCpu)}",
            _ => n.Title,
        }));

    private static AgentSummary SummaryOf(IReadOnlyList<AgentNode> roots, Source source)
    {
        var list = source.List;
        var over = 0;
        void Walk(AgentNode n)
        {
            if (n.Over is not null) over++;
            foreach (var c in n.Children) Walk(c);
        }
        foreach (var r in roots) Walk(r);
        var other = source.HostCpuPct is double pct && source.Cores is int cores
            ? Math.Max(0, pct * cores - list.CpuPct)
            : 0;
        return new AgentSummary(list.CpuPct, list.Rss, list.Procs, list.Total, list.Active, over, other);
    }

    private sealed class Builder
    {
        private static readonly IComparer<AgentNode> ByCpu = Comparer<AgentNode>.Create((a, b) =>
        {
            if (a.Cpu != b.Cpu) return b.Cpu.CompareTo(a.Cpu);
            var t = string.CompareOrdinal(a.Title, b.Title);
            return t != 0 ? t : string.CompareOrdinal(a.Id.Raw, b.Id.Raw);
        });

        private readonly Source _s;
        private readonly IReadOnlyList<AgentItem> _items;
        private readonly Dictionary<int, AgentItem> _byPid = new();
        private readonly Dictionary<int, List<ProcSample>> _rowsByAgent = new();
        private readonly Dictionary<int, List<AgentItem>> _subs = new();
        private readonly HashSet<AgentKey> _subKeys = new();
        private readonly HashSet<int> _agentPids;

        public Builder(Source s)
        {
            _s = s;
            _items = s.List.Items;
            foreach (var i in _items) _byPid.TryAdd(i.Pid, i);
            _agentPids = _items.Select(i => i.Pid).Concat((s.List.Idle.Items ?? []).Select(i => i.Pid)).ToHashSet();
            foreach (var r in s.Procs)
                if (r.AgentPid is int ap)
                {
                    if (!_rowsByAgent.TryGetValue(ap, out var rows)) _rowsByAgent[ap] = rows = new();
                    rows.Add(r);
                }
            foreach (var i in _items)
            {
                if (ParentItem(i) is not { } p || !IsSub(i)) continue;
                if (!_subs.TryGetValue(p.Pid, out var kids)) _subs[p.Pid] = kids = new();
                kids.Add(i);
                _subKeys.Add(i.Key);
            }
        }

        private AgentItem? ParentItem(AgentItem i)
            => i.ParentPid is int p && p != 0 && p != i.Pid ? _byPid.GetValueOrDefault(p) : null;

        /// <summary>A loop of parents makes top rows.</summary>
        private bool IsSub(AgentItem i)
        {
            var cur = ParentItem(i);
            for (var steps = 0; cur is not null && steps <= _items.Count; steps++)
            {
                if (cur.Key == i.Key) return false;
                cur = ParentItem(cur);
            }
            return ParentItem(i) is not null;
        }

        public IReadOnlyList<AgentNode> Roots()
        {
            var sessions = _items.Where(i => !_subKeys.Contains(i.Key)).Select(Session).ToList();
            List<AgentNode> roots;
            if (_s.Grouping == AgentGrouping.Session)
                roots = sessions.Order(ByCpu).ToList();
            else
            {
                var groups = new Dictionary<AgentRowId, List<AgentNode>>();
                var order = new List<AgentRowId>();
                foreach (var s in sessions)
                {
                    var d = s.Item?.PrimaryDriver;
                    var id = AgentRowId.Driver(d?.Kind ?? "none", d?.Pid);
                    if (!groups.TryGetValue(id, out var g))
                    {
                        groups[id] = g = new();
                        order.Add(id);
                    }
                    g.Add(s);
                }
                roots = order.Select(id => DriverNode(id, groups[id])).Order(ByCpu).ToList();
            }
            var idle = _s.List.Idle;
            if (idle.Count > 0 || (idle.Items ?? []).Count > 0) roots.Add(IdleNode(idle));
            return roots;
        }

        private AgentNode Session(AgentItem i)
        {
            var subNodes = (_subs.GetValueOrDefault(i.Pid) ?? []).Select(Session).ToList();
            IReadOnlyList<ProcSample> rows = _s.Details.TryGetValue(i.Key, out var d)
                ? d.Tree
                : _rowsByAgent.GetValueOrDefault(i.Pid) ?? new List<ProcSample>();
            var kids = subNodes.Concat(ProcNodes(rows, i.Pid)).Order(ByCpu).ToList();
            var driver = i.PrimaryDriver;
            var isSub = _subKeys.Contains(i.Key);
            var parts = new List<string>();
            if (isSub) parts.Add("sub-agent");
            parts.Add(i.AgentName);
            if (_s.Grouping == AgentGrouping.Session && driver is not null) parts.Add(driver.DisplayName);
            if (i.Session?.Status == "idle") parts.Add("idle");
            return new AgentNode(
                AgentRowId.Session(i.Key), AgentRowKind.Session, i.DisplayTitle, string.Join(" · ", parts),
                i.Pid, i.StartTs, i.CpuPct, i.Rss, kids,
                i.CpuPct + subNodes.Sum(n => n.Cpu), i.Rss + subNodes.Sum(n => n.Rss),
                i.Procs + subNodes.Sum(n => n.Procs), 1 + subNodes.Sum(n => n.Sessions),
                Item: i, Driver: driver, Over: _s.Offenders.GetValueOrDefault(i.Key))
            { IsSubAgent = isSub };
        }

        private AgentNode IdleSession(AgentIdleItem i)
        {
            var isSub = (i.ParentPid ?? 0) != 0 && _agentPids.Contains(i.ParentPid!.Value);
            var subtitle = string.Join(" · ", new[]
            {
                isSub ? "sub-agent" : "", AgentNames.Agent(i.Kind), i.Driver is null ? "" : AgentNames.Driver(i.Driver),
            }.Where(p => p.Length > 0));
            IReadOnlyList<ProcSample> rows = _s.Details.TryGetValue(i.Key, out var d) ? d.Tree : Array.Empty<ProcSample>();
            return new AgentNode(
                AgentRowId.Session(i.Key), AgentRowKind.Session, AgentSeries.TitleOf(i), subtitle, i.Pid, i.StartTs,
                i.CpuPct, i.Rss, ProcNodes(rows, i.Pid).Order(ByCpu).ToList(),
                i.CpuPct, i.Rss, 1, 1, IdleItem: i)
            { IsSubAgent = isSub };
        }

        private AgentNode IdleNode(AgentIdle idle)
        {
            var n = idle.Count;
            return new AgentNode(
                AgentRowId.Idle, AgentRowKind.Idle, $"{n} idle {(n == 1 ? "session" : "sessions")}",
                $"{AgentText.Cpu(idle.CpuPct)} CPU in all", null, null, idle.CpuPct, idle.Rss,
                (idle.Items ?? []).Select(IdleSession).Order(ByCpu).ToList(),
                idle.CpuPct, idle.Rss, n, n);
        }

        private static AgentNode DriverNode(AgentRowId id, List<AgentNode> sessions)
        {
            var d = sessions.FirstOrDefault()?.Driver;
            var count = sessions.Sum(s => s.Sessions);
            return new AgentNode(
                id, AgentRowKind.Driver, d is null ? "Detached" : AgentNames.Driver(d.Kind),
                $"{d?.ShortLabel ?? "no driver"} · {count} {(count == 1 ? "session" : "sessions")}",
                d?.Pid, d?.StartTs, 0, 0, sessions.Order(ByCpu).ToList(),
                sessions.Sum(s => s.Cpu), sessions.Sum(s => s.Rss), sessions.Sum(s => s.Procs), count,
                Driver: d);
        }

        /// <summary>
        /// The process rows of one agent. The agent process is the session row, so it has no node.
        /// A row under another agent is not owned.
        /// </summary>
        private List<AgentNode> ProcNodes(IReadOnlyList<ProcSample> rows, int root)
        {
            var rowByPid = new Dictionary<int, ProcSample>();
            foreach (var r in rows) rowByPid.TryAdd(r.Pid, r);

            bool Owned(ProcSample r)
            {
                ProcSample? cur = r;
                for (var n = 0; n < 64; n++)
                {
                    if (cur is null || cur.Pid == root) return true;
                    if (_agentPids.Contains(cur.Pid)) return false;
                    cur = cur.Ppid is int pp ? rowByPid.GetValueOrDefault(pp) : null;
                }
                return true;
            }

            var mine = rows.Where(r => r.Pid != root && Owned(r)).ToList();
            var ids = mine.Select(r => r.Pid).ToHashSet();
            var kidsOf = new Dictionary<int, List<ProcSample>>();
            var tops = new List<ProcSample>();
            foreach (var r in mine)
            {
                if (r.Ppid is int p && p != root && p != r.Pid && ids.Contains(p))
                {
                    if (!kidsOf.TryGetValue(p, out var list)) kidsOf[p] = list = new();
                    list.Add(r);
                }
                else tops.Add(r);
            }

            var seen = new HashSet<int>();
            AgentNode Node(ProcSample r)
            {
                seen.Add(r.Pid);
                var kids = (kidsOf.GetValueOrDefault(r.Pid) ?? []).Where(k => !seen.Contains(k.Pid))
                    .Select(Node).Order(ByCpu).ToList();
                return new AgentNode(
                    AgentRowId.Process(r.Pid, r.StartTs), AgentRowKind.Process, r.Name, $"pid {r.Pid}",
                    r.Pid, r.StartTs, r.CpuPct, r.Rss, kids,
                    r.CpuPct + kids.Sum(k => k.Cpu), r.Rss + kids.Sum(k => k.Rss), 1 + kids.Sum(k => k.Procs), 0,
                    Proc: r);
            }

            var nodes = tops.Select(Node).ToList();
            // Rows in a parent loop have no top row. They go under the agent.
            foreach (var r in mine)
                if (!seen.Contains(r.Pid)) nodes.Add(Node(r));
            return nodes;
        }
    }
}

/// <summary>Short texts of the Agents tab.</summary>
public static class AgentText
{
    /// <summary>"482%", "36.2%". 100% is one core.</summary>
    public static string Cpu(double v)
        => v >= 100 ? v.ToString("F0", CultureInfo.InvariantCulture) + "%" : v.ToString("F1", CultureInfo.InvariantCulture) + "%";
}
