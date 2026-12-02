using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Shapes;
using Towertail.WinUI.Design;
using Towertail.WinUI.State;
using Towertail.WinUI.SystemServices;

namespace Towertail.WinUI.FullView;

/// <summary>The Alerts tab: why the host is at its level now. Cloud hosts keep their alerts in the cloud.</summary>
public sealed class AlertsTab : UserControl
{
    private readonly StackPanel _rows = new() { Spacing = 10, Padding = new Thickness(16, 12, 16, 12) };
    private ServerViewModel? _vm;
    private Action<AgentKey?>? _openAgents;
    private bool _queued;
    private int _count;

    public AlertsTab()
    {
        Content = WB.Card(new ScrollViewer { Content = _rows, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
    }

    /// <param name="openAgents">Opens the Agents tab and selects the session. The key is null for the all-sessions limit.</param>
    public void Bind(ServerViewModel vm, Action<AgentKey?>? openAgents = null)
    {
        _vm = vm;
        _openAgents = openAgents;
        vm.PropertyChanged += (_, a) =>
        {
            if (a.PropertyName is nameof(ServerViewModel.LastSeen) or nameof(ServerViewModel.Health) or nameof(ServerViewModel.HealthScore)
                or nameof(ServerViewModel.AgentOffenders))
                Queue();
        };
        Loaded += (_, _) => Refresh();
        Refresh();
    }

    private void Queue()
    {
        if (_queued) return;
        _queued = true;
        DispatcherQueue.TryEnqueue(() => { _queued = false; Refresh(); });
    }

    private void Refresh()
    {
        if (_vm is null) return;
        if (!IsLoaded) return;
        _rows.Children.Clear();
        if (_vm.Node.IsCloud)
        {
            _rows.Children.Add(WB.Text("Alerts of this host come from the cloud. Open the cloud dashboard to see them.", 13, false, WB.Muted));
            return;
        }
        var dark = WB.IsDark(this);
        _count = 0;
        void Add(HealthLevel level, string title, string text)
        {
            _count++;
            var row = new Grid { ColumnSpacing = 12 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(160) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var dot = new Ellipse { Width = 10, Height = 10, Fill = WB.Brush(WB.Level(level, dark)), VerticalAlignment = VerticalAlignment.Center };
            var t = WB.Text(title, 13, false, null, true);
            var d = WB.Text(text, 12, true, WB.Muted);
            d.TextWrapping = TextWrapping.Wrap;
            Grid.SetColumn(t, 1);
            Grid.SetColumn(d, 2);
            row.Children.Add(dot);
            row.Children.Add(t);
            row.Children.Add(d);
            _rows.Children.Add(row);
        }

        var limits = _vm.Thresholds;
        foreach (var (m, tm, value) in new[]
        {
            (AlertMetric.Cpu, ThresholdMetric.Cpu, _vm.CpuPct), (AlertMetric.Mem, ThresholdMetric.Mem, _vm.MemPct), (AlertMetric.Disk, ThresholdMetric.Disk, _vm.DiskMaxPct),
        })
        {
            var raw = _vm.RawLevel(m);
            if (raw == HealthLevel.Nominal || _vm.Muted.Mutes(m)) continue;
            var pair = limits.Get(tm);
            var sustained = _vm.AlertLevel(m);
            Add(raw, tm.Title(), $"{value:0}% now · warn {pair.Warn:P0} · critical {pair.Critical:P0}"
                + (sustained == HealthLevel.Nominal ? $" · waiting {_vm.AlertRules.For(m).SustainSeconds} s before it alerts" : ""));
        }
        foreach (var r in _vm.Health.Unmuted(_vm.Muted).Where(r => r.Signal != HealthSignal.LongProc))
            Add(r.Level, r.Signal.ToString(), r.Text);
        foreach (var lp in _vm.LongProcs)
            Add(HealthLevel.Warn, "Long-running process", $"{lp.ShortName} pid {lp.Pid} · {lp.CpuPct:0}% CPU for {ShortDuration.Text(lp.HighFor(DateTime.UtcNow))}");
        foreach (var o in _vm.AgentOffenders) AddOffender(o, dark);
        if (_vm.Node.SnoozedUntil is { } until && until > DateTime.UtcNow)
            Add(HealthLevel.Nominal, "Snoozed", $"Notifications are off until {until.ToLocalTime():HH:mm}");
        if (_count == 0) Add(HealthLevel.Nominal, "All clear", "No threshold is above its warn level.");
    }

    /// <summary>One AI session over a limit: the rule, the time, the path to the heaviest process, and two actions.</summary>
    private void AddOffender(AgentOffender o, bool dark)
    {
        var vm = _vm!;
        var box = new StackPanel { Spacing = 4 };
        var head = new Grid { ColumnSpacing = 12 };
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var dot = new Ellipse { Width = 10, Height = 10, Fill = WB.Brush(WB.Level(o.Level, dark)), VerticalAlignment = VerticalAlignment.Center };
        var title = WB.Text(o.Key is null ? "AI sessions over limit" : $"AI session over limit · {o.Title}", 13, false, null, true);
        title.TextTrimming = TextTrimming.CharacterEllipsis;
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        var open = new HyperlinkButton { Content = "Open in Agents", Padding = new Thickness(6, 2, 6, 2) };
        open.Click += (_, _) => _openAgents?.Invoke(o.Key);
        var copy = new HyperlinkButton { Content = "Copy trace", Padding = new Thickness(6, 2, 6, 2) };
        copy.Click += (_, _) =>
        {
            var pkg = new global::Windows.ApplicationModel.DataTransfer.DataPackage();
            pkg.SetText(o.TraceText ?? ThresholdNotifier.AgentBody(o, DateTime.UtcNow));
            global::Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(pkg);
        };
        actions.Children.Add(open);
        actions.Children.Add(copy);
        Grid.SetColumn(title, 1);
        Grid.SetColumn(actions, 2);
        head.Children.Add(dot);
        head.Children.Add(title);
        head.Children.Add(actions);
        box.Children.Add(head);
        var rule = WB.Text($"{o.Limit.RuleText(vm.AiRule)} · over for {ShortDuration.Text(DateTime.UtcNow - o.Since)}", 12, true, WB.Muted);
        rule.TextWrapping = TextWrapping.Wrap;
        box.Children.Add(rule);
        var chain = o.TraceText ?? o.HeaviestPath;
        if (chain is not null)
        {
            var path = WB.Text(chain, 12, true, WB.Faint);
            path.TextWrapping = TextWrapping.Wrap;
            path.IsTextSelectionEnabled = true;
            box.Children.Add(path);
        }
        _rows.Children.Add(box);
        _count++;
    }
}
