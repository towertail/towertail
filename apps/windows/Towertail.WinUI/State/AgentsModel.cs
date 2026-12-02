using System.ComponentModel;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.SystemServices;

namespace Towertail.WinUI.State;

/// <summary>The detail read of one session.</summary>
public abstract record AgentDetailState
{
    public sealed record Loading : AgentDetailState;
    public sealed record Loaded(AgentDetail Detail) : AgentDetailState;
    public sealed record Failed(string Message) : AgentDetailState;
}

/// <summary>
/// State of the Agents tab: grouping, filter, open rows and the selected row.
/// One model for each window, so the open state stays when the user changes tabs.
/// </summary>
public sealed class AgentsModel : INotifyPropertyChanged
{
    private static readonly AgentList EmptyList = new(0, 0, 0, 0, 0, new AgentIdle(0, 0, 0), Array.Empty<AgentItem>());

    private readonly HashSet<AgentRowId> _expanded = new();
    private readonly HashSet<AgentRowId> _knownDrivers = new();
    private readonly Dictionary<AgentKey, AgentDetailState> _details = new();
    private AgentGrouping _grouping = AgentGrouping.Driver;
    private string _filter = "";
    private AgentRowId? _selected;
    private AgentRowId? _confirmStop;
    private string? _stopResult;
    private bool _stopFailed;
    private string? _notice;
    private AgentKey? _pendingFocus;
    private bool _seeded;
    private bool _stopping;

    /// <summary>The host client. Null when the app cannot read the detail or stop on this host.</summary>
    public IAgentHostClient? Client { get; private set; }

    /// <summary>Time between two reads of the detail of the followed session.</summary>
    public TimeSpan DetailRefresh { get; set; } = TimeSpan.FromSeconds(15);

    public event PropertyChangedEventHandler? PropertyChanged;

    public AgentGrouping Grouping
    {
        get => _grouping;
        set => Set(ref _grouping, value);
    }

    public string Filter
    {
        get => _filter;
        set => Set(ref _filter, value ?? "");
    }

    public bool FilterActive => _filter.Trim().Length > 0;

    public IReadOnlySet<AgentRowId> Expanded => _expanded;

    public AgentRowId? Selected => _selected;

    /// <summary>The row with the open stop confirm.</summary>
    public AgentRowId? ConfirmStop
    {
        get => _confirmStop;
        set => Set(ref _confirmStop, value);
    }

    public IReadOnlyDictionary<AgentKey, AgentDetailState> Details => _details;

    /// <summary>"Stopped 3 processes", "Stop sent to 3 processes", or the error text. For the selected row.</summary>
    public string? StopResult => _stopResult;

    /// <summary>True when <see cref="StopResult"/> is an error text.</summary>
    public bool StopFailed => _stopFailed;

    /// <summary>Short text for the toast. The view clears it after 2 s.</summary>
    public string? Notice => _notice;

    // Tree

    /// <summary>
    /// The tree of the sample at <paramref name="at"/>, or of the newest sample. The filter is not applied.
    /// A past sample has no detail.
    /// </summary>
    public AgentTree Tree(ServerViewModel vm, DateTime? at, IReadOnlyDictionary<AgentKey, AgentOver>? local = null)
    {
        local ??= LocalOver(vm.AgentOffenders);
        var snap = at is DateTime t ? vm.Agents.At(t) : vm.Agents.Latest;
        var procs = (at is DateTime t2 ? vm.Procs.At(t2) : vm.Procs.Latest)?.Items ?? Array.Empty<ProcSample>();
        var list = snap?.List ?? EmptyList;
        var host = at is DateTime t3 ? NearestCpu(vm, t3) : vm.CpuSeries.Latest;
        var tree = AgentTree.Build(list, procs, _grouping, Offenders(list, at is null ? local : null), host, vm.Cores);
        if (at is null)
            foreach (var (key, state) in _details)
                if (state is AgentDetailState.Loaded l) tree = tree.WithDetail(key, l.Detail);
        return tree;
    }

    private static double? NearestCpu(ServerViewModel vm, DateTime t)
    {
        double? best = null;
        foreach (var p in vm.CpuSeries.Points)
        {
            if (p.T > t) break;
            best = p.Value;
        }
        return best ?? vm.CpuSeries.Points.FirstOrDefault().Value;
    }

    /// <summary>The tree with the filter applied. The keys and the rows use it.</summary>
    public AgentTree Shown(AgentTree tree) => tree.Filtered(_filter);

    public IReadOnlyList<AgentVisibleRow> Rows(AgentTree shown) => shown.VisibleRows(_expanded, FilterActive);

    /// <summary>
    /// Over-limit rows by session key: the lease rows of a cloud host, then the local ones.
    /// A critical limit wins over a warn limit.
    /// </summary>
    public static IReadOnlyDictionary<AgentKey, AgentOver> Offenders(AgentList list, IReadOnlyDictionary<AgentKey, AgentOver>? local = null)
    {
        var map = new Dictionary<AgentKey, AgentOver>();
        foreach (var o in list.Over ?? [])
        {
            if (o.Pid <= 0) continue;
            var item = list.Items.FirstOrDefault(i => i.Pid == o.Pid && (o.StartTs is null || i.StartTs == o.StartTs));
            if (item is not null) map[item.Key] = o;
        }
        foreach (var (key, over) in local ?? new Dictionary<AgentKey, AgentOver>())
            if (!map.TryGetValue(key, out var old) || old.Level != "critical" || over.Level == "critical")
                map[key] = over;
        return map;
    }

    /// <summary>The over-limit rows of the offenders of a local or SSH host. The "all AI" limit has no row.</summary>
    public static IReadOnlyDictionary<AgentKey, AgentOver> LocalOver(IReadOnlyList<AgentOffender> offenders)
    {
        var map = new Dictionary<AgentKey, AgentOver>();
        foreach (var o in offenders)
            if (o.Key is { } key && o.AsOver is { } over && (!map.TryGetValue(key, out var old) || (o.Critical && old.Level != "critical")))
                map[key] = over;
        return map;
    }

    /// <summary>The count on the tab label.</summary>
    public static int OverCount(ServerViewModel vm, IReadOnlyDictionary<AgentKey, AgentOver>? local = null)
        => vm.Agents.Latest is { } s ? Offenders(s.List, local ?? LocalOver(vm.AgentOffenders)).Count : 0;

    /// <summary>Opens each new driver row once, and selects the first over-limit session on the first call.</summary>
    public void Sync(AgentTree tree)
    {
        var fresh = tree.DefaultExpanded().Where(id => !_knownDrivers.Contains(id)).ToList();
        foreach (var id in fresh)
        {
            _knownDrivers.Add(id);
            _expanded.Add(id);
        }
        if (fresh.Count > 0) Raise(nameof(Expanded));
        if (tree.Roots.Count == 0) return;
        if (_pendingFocus is AgentKey key && tree.Find(AgentRowId.Session(key)) is not null)
        {
            _pendingFocus = null;
            _seeded = true;
            Select(AgentRowId.Session(key), true, tree);
        }
        if (_seeded) return;
        _seeded = true;
        if (_selected is null && tree.FirstOver() is { } over) Select(over.Id, true, tree);
    }

    // Open and select

    public void Toggle(AgentRowId id)
    {
        if (!_expanded.Remove(id)) _expanded.Add(id);
        Raise(nameof(Expanded));
    }

    public void ExpandAll(AgentTree tree)
    {
        _expanded.UnionWith(tree.ExpandableIds());
        Raise(nameof(Expanded));
    }

    public void CollapseAll()
    {
        _expanded.Clear();
        Raise(nameof(Expanded));
    }

    /// <summary><paramref name="reveal"/> opens all ancestors (path links, "Heaviest" link).</summary>
    public void Select(AgentRowId? id, bool reveal = false, AgentTree? tree = null)
    {
        _selected = id;
        if (_confirmStop != id) _confirmStop = null;
        _stopResult = null;
        _stopFailed = false;
        if (reveal && id is AgentRowId r && tree is not null)
            foreach (var n in tree.PathTo(r).SkipLast(1)) _expanded.Add(n.Id);
        Raise(nameof(Selected));
    }

    /// <summary>Selects the session when its row exists, for example after a notification tap. The next <see cref="Sync"/> does it.</summary>
    public void SelectSession(AgentKey key)
    {
        _pendingFocus = key;
        Raise(nameof(Selected));
    }

    // Keys

    public void MoveDown(IReadOnlyList<AgentVisibleRow> rows)
    {
        if (rows.Count == 0) return;
        var i = IndexOf(rows);
        Select(rows[i < 0 ? 0 : Math.Min(i + 1, rows.Count - 1)].Id);
    }

    public void MoveUp(IReadOnlyList<AgentVisibleRow> rows)
    {
        if (rows.Count == 0) return;
        var i = IndexOf(rows);
        Select(rows[i < 0 ? 0 : Math.Max(i - 1, 0)].Id);
    }

    private int IndexOf(IReadOnlyList<AgentVisibleRow> rows)
    {
        for (var i = 0; i < rows.Count; i++)
            if (rows[i].Id == _selected) return i;
        return -1;
    }

    /// <summary>Right: opens a closed row, or goes to the first child.</summary>
    public void OpenOrDescend(AgentTree tree)
    {
        if (_selected is not AgentRowId id || tree.Find(id) is not { } node || node.Children.Count == 0) return;
        if (FilterActive || _expanded.Contains(id)) Select(node.Children[0].Id);
        else
        {
            _expanded.Add(id);
            Raise(nameof(Expanded));
        }
    }

    /// <summary>Left: closes an open row, or goes to the parent.</summary>
    public void CloseOrAscend(AgentTree tree)
    {
        if (_selected is not AgentRowId id) return;
        if (!FilterActive && _expanded.Contains(id) && tree.Find(id)?.Children.Count > 0)
        {
            _expanded.Remove(id);
            Raise(nameof(Expanded));
        }
        else if (tree.ParentOf(id) is AgentRowId parent) Select(parent);
    }

    /// <summary>Enter and Space.</summary>
    public void ToggleSelected(AgentTree tree)
    {
        if (FilterActive || _selected is not AgentRowId id || tree.Find(id)?.Children.Count is not > 0) return;
        Toggle(id);
    }

    // Host client, detail and stop

    /// <summary>Sets the client of the host. It drops the detail and the confirm.</summary>
    public void Attach(IAgentHostClient? client)
    {
        Client = client;
        _details.Clear();
        _confirmStop = null;
        _stopResult = null;
        _stopFailed = false;
        Raise(nameof(Client));
        Raise(nameof(Details));
    }

    public bool CanStop => Client is not null;

    /// <summary>True while a stop runs.</summary>
    public bool Stopping => _stopping;

    /// <summary>
    /// Reads the detail of the session one time. Returns false when the read fails: the state is then
    /// <see cref="AgentDetailState.Failed"/>.
    /// </summary>
    public async Task<bool> LoadDetailAsync(AgentKey key, CancellationToken ct = default)
    {
        if (Client is not { } client) return false;
        if (!_details.ContainsKey(key)) SetDetail(key, new AgentDetailState.Loading());
        try
        {
            var detail = await client.DetailAsync(key, ct);
            if (ct.IsCancellationRequested) return false;
            SetDetail(key, new AgentDetailState.Loaded(detail));
            return true;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { return false; }
        catch (Exception ex)
        {
            SetDetail(key, new AgentDetailState.Failed(ex.Message));
            return false;
        }
    }

    /// <summary>Reads the detail now and again each <see cref="DetailRefresh"/>, until the token ends or a read fails.</summary>
    public async Task FollowAsync(AgentKey key, CancellationToken ct)
    {
        if (Client is null) return;
        foreach (var other in _details.Keys.Where(k => k != key).ToList()) _details.Remove(other);
        while (await LoadDetailAsync(key, ct))
        {
            try { await Task.Delay(DetailRefresh, ct); }
            catch (OperationCanceledException) { return; }
        }
    }

    /// <summary>The process or session of the row. Null for a row with no pid or start time: the stop needs the start check.</summary>
    public static TreeStopTarget? StopTarget(AgentRowId id, AgentTree tree)
        => tree.Find(id) is { } n && StopCount(n) is int count
            ? new TreeStopTarget(n.Pid!.Value, n.Started!.Value, n.Title, count)
            : null;

    public string StopPreview(TreeStopTarget target) => Client?.StopPreview(target) ?? "";

    /// <summary>Stops the row and all rows under it. A good stop selects the parent row.</summary>
    public async Task StopAsync(AgentRowId id, AgentTree tree, CancellationToken ct = default, Logger? log = null)
    {
        if (Client is not { } client || _stopping || StopTarget(id, tree) is not { } target) return;
        _stopping = true;
        Raise(nameof(Stopping));
        TreeStopOutcome outcome;
        try { outcome = await ProcessKiller.StopTreeAsync(target, client, ct, log); }
        catch (OperationCanceledException) { outcome = new TreeStopOutcome.Failure("The stop did not finish."); }
        _stopping = false;
        Raise(nameof(Stopping));
        ApplyStop(id, tree, StopText(target.Name, outcome), outcome is not TreeStopOutcome.Failure);
    }

    public static string StopText(string name, TreeStopOutcome outcome) => outcome switch
    {
        TreeStopOutcome.Stopped { Count: 0 } => $"{name} had already ended.",
        TreeStopOutcome.Stopped s => $"Stopped {Processes(s.Count)}.",
        TreeStopOutcome.Sent s => $"Stop sent to {Processes(s.Count)}.",
        TreeStopOutcome.Failure f => f.Message,
        _ => "",
    };

    public static string Processes(int n) => $"{n} {(n == 1 ? "process" : "processes")}";

    /// <summary>The session that owns the row. Its detail feeds the process rows.</summary>
    public static AgentKey? DetailKey(AgentRowId? id, AgentTree tree)
        => id is AgentRowId r && tree.SessionOf(r) is { } s ? s.Item?.Key ?? s.IdleItem?.Key : null;

    public void SetDetail(AgentKey key, AgentDetailState? state)
    {
        if (state is null) _details.Remove(key);
        else _details[key] = state;
        Raise(nameof(Details));
    }

    /// <summary>The processes that a stop of the row ends, with the row. Null for a row with no pid or start time.</summary>
    public static int? StopCount(AgentNode node)
        => node.Kind is AgentRowKind.Session or AgentRowKind.Process && node.Pid is not null && node.Started is not null
            ? 1 + node.DescendantCount
            : null;

    /// <summary>A good stop selects the parent row. The text stays for the row.</summary>
    public void ApplyStop(AgentRowId id, AgentTree tree, string text, bool ok)
    {
        _confirmStop = null;
        if (!ok)
        {
            _stopResult = text;
            _stopFailed = true;
            Raise(nameof(StopResult));
            return;
        }
        if (DetailKey(id, tree) is AgentKey key) _details.Remove(key);
        Select(tree.ParentOf(id));
        _stopResult = text;
        _stopFailed = false;
        _notice = text;
        Raise(nameof(StopResult));
        Raise(nameof(Notice));
    }

    // Copy

    /// <summary>The text for the clipboard. The view copies it.</summary>
    public string TraceFor(AgentRowId id, AgentTree tree) => tree.TraceText(id);

    public void SetNotice(string? text)
    {
        _notice = text;
        Raise(nameof(Notice));
    }

    private void Set<T>(ref T field, T value, [System.Runtime.CompilerServices.CallerMemberName] string? name = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return;
        field = value;
        Raise(name!);
    }

    private void Raise(string name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}
