using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Towertail.WinUI.Backend;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.Design;
using Towertail.WinUI.State;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace Towertail.WinUI.FullView;

/// <summary>AI sessions of the host as one tree table, with a context panel.</summary>
public sealed class AgentsTab : UserControl
{
    private static readonly TimeSpan ChartSpan = TimeSpan.FromMinutes(10);

    private readonly ServerViewModel _vm;
    private readonly AgentsModel _model;
    private readonly WorkbenchCursor _cursor;
    private readonly CloudHistoryCache? _cache;
    private readonly AgentTreeList _tree = new();
    private readonly AgentContextPanel _panel = new();
    private readonly MetricChart _chart = new();
    private readonly WorkbenchCursor _chartCursor = new();
    private readonly Segmented _group = new(new[] { "By driver", "By session" });
    private readonly TextBox _filter = new() { PlaceholderText = "Filter: title, command, pid", Width = 220, MinHeight = 0, Padding = new Thickness(9, 5, 9, 5) };
    private readonly TextBlock _big = WB.Text("", 20, true, null, true);
    private readonly TextBlock _bigText = WB.Text("", 12.5, false, WB.Muted);
    private readonly TextBlock _stats = WB.Text("", 12.5, false, WB.Muted);
    private readonly Border _barAi = new() { Background = WB.Fg };
    private readonly Border _barOther = new() { Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x70, 0x80, 0x80, 0x80)) };
    private readonly ColumnDefinition _barAiCol = new() { Width = new GridLength(0, GridUnitType.Star) };
    private readonly ColumnDefinition _barOtherCol = new() { Width = new GridLength(0, GridUnitType.Star) };
    private readonly ColumnDefinition _barFreeCol = new() { Width = new GridLength(1, GridUnitType.Star) };
    private readonly Grid _content = new();
    private readonly ContentControl _message = new();
    private readonly Border _toast = new() { Visibility = Visibility.Collapsed, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(0, 0, 0, 20) };
    private readonly TextBlock _toastText = WB.Text("", 12.5);
    private readonly DispatcherTimer _toastTimer = new() { Interval = TimeSpan.FromSeconds(2) };
    private IReadOnlyList<TimedValue> _cloudPoints = Array.Empty<TimedValue>();
    private (DateTime End, bool Cloud)? _cloudKey;
    private CancellationTokenSource? _cloudCts;
    private AgentTree? _shown;
    private AgentTree? _full;
    private bool _queued;
    private bool _binding;
    private CancellationTokenSource? _followCts;
    private AgentKey? _followKey;

    public AgentsTab(ServerViewModel vm, AgentsModel model, WorkbenchCursor cursor, CloudHistoryCache? cache)
    {
        _vm = vm;
        _model = model;
        _cursor = cursor;
        _cache = cache;
        _panel.Host = vm.Node;
        _tree.EmptyText = "No rows.";
        _group.Select((int)model.Grouping);
        _filter.Text = model.Filter;
        BuildLayout();

        _group.SelectionChanged += i => _model.Grouping = (AgentGrouping)i;
        _filter.TextChanged += (_, _) => _model.Filter = _filter.Text;
        _tree.Toggled += id => _model.Toggle(id);
        _tree.Selected += id => _model.Select(id);
        _tree.KeyPressed += OnKey;
        _panel.Navigate += id => _model.Select(id, true, _full);
        _panel.StopRequested += id => _ = ConfirmStopAsync(id);
        _panel.CopyText += (text, notice) =>
        {
            var pkg = new DataPackage();
            pkg.SetText(text);
            Clipboard.SetContent(pkg);
            _model.SetNotice(notice);
        };
        _toastTimer.Tick += (_, _) =>
        {
            _toastTimer.Stop();
            _model.SetNotice(null);
        };

        _model.PropertyChanged += (_, _) => DispatcherQueue.TryEnqueue(() => Queue());
        _vm.PropertyChanged += (_, a) =>
        {
            if (a.PropertyName is nameof(ServerViewModel.Agents) or nameof(ServerViewModel.LastSeen)) DispatcherQueue.TryEnqueue(() => Queue());
        };
        _cursor.PropertyChanged += (_, a) =>
        {
            if (a.PropertyName == nameof(WorkbenchCursor.PinnedAt)) DispatcherQueue.TryEnqueue(() => Queue());
        };
        Loaded += (_, _) => Refresh();
        Unloaded += (_, _) =>
        {
            _cloudCts?.Cancel();
            Follow(null);
        };
        Refresh();
    }

    /// <summary>Asks for the stop of the row and its children.</summary>
    private Task ConfirmStopAsync(AgentRowId id)
    {
        if (XamlRoot is null || _full is not { } tree || AgentsModel.StopTarget(id, tree) is not { } target) return Task.CompletedTask;
        var env = App.Current.Environment;
        var one = target.Count == 1;
        var copy = HostActionCopy.Stop(
            target.Name, _vm.Node,
            one ? "The process ends immediately. Unsaved work in it is lost."
                : $"{AgentsModel.Processes(target.Count)} end. Unsaved work in them is lost.",
            one ? "Stop process" : $"Stop {AgentsModel.Processes(target.Count)}",
            _model.StopPreview(target));
        var action = new HostActionModel(_vm.Node, copy,
            node => _model.StopAsync(id, tree,
                AgentHostClientFactory.Create(node, _cache, env.Connect)
                    ?? throw new InvalidOperationException("Towertail cannot stop processes on this host."),
                env.Logger),
            env.UpdateSamplerAsync);
        return HostActionDialog.ShowAsync(XamlRoot, action);
    }

    /// <summary>True when the focus is on the tree. The window then leaves Left, Right and Space to the tree (D22).</summary>
    public bool TreeHasFocus => _tree.ContainsFocus();

    private void BuildLayout()
    {
        var header = new Grid { Padding = new Thickness(16, 14, 16, 10), ColumnSpacing = 16 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(340) });

        var left = new StackPanel { Spacing = 6 };
        left.Children.Add(SectionLabel("AI sessions"));
        var bigRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        bigRow.Children.Add(_big);
        bigRow.Children.Add(_bigText);
        left.Children.Add(bigRow);
        var bar = new Grid { Height = 6, MaxWidth = 520, HorizontalAlignment = HorizontalAlignment.Stretch };
        bar.ColumnDefinitions.Add(_barAiCol);
        bar.ColumnDefinitions.Add(_barOtherCol);
        bar.ColumnDefinitions.Add(_barFreeCol);
        var track = new Border { CornerRadius = new CornerRadius(3), Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x30, 0x80, 0x80, 0x80)) };
        Grid.SetColumn(_barOther, 1);
        bar.Children.Add(_barAi);
        bar.Children.Add(_barOther);
        ToolTipService.SetToolTip(bar, "Host CPU: AI sessions, other processes, free");
        track.Child = bar;
        left.Children.Add(track);
        left.Children.Add(_stats);
        header.Children.Add(left);

        var chartBox = new StackPanel { Spacing = 2 };
        chartBox.Children.Add(SectionLabel("AI CPU · last 10 min"));
        var chartHost = new Grid { Height = 84 };
        chartHost.Children.Add(_chart);
        chartBox.Children.Add(chartHost);
        Grid.SetColumn(chartBox, 1);
        header.Children.Add(chartBox);

        var tools = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        tools.Children.Add(SectionLabel("Group"));
        tools.Children.Add(_group);
        tools.Children.Add(ToolButton("Expand all", () => _model.ExpandAll(_full ?? _model.Tree(_vm, PinnedAt))));
        tools.Children.Add(ToolButton("Collapse all", () => _model.CollapseAll()));
        var toolRow = new Grid { Padding = new Thickness(16, 8, 16, 8) };
        toolRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        toolRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        toolRow.Children.Add(tools);
        Grid.SetColumn(_filter, 1);
        toolRow.Children.Add(_filter);

        var body = new Grid();
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var rule = new Border { Width = 1, Background = WB.Divider, HorizontalAlignment = HorizontalAlignment.Right };
        Grid.SetColumn(_panel, 1);
        body.Children.Add(_tree);
        body.Children.Add(_panel);
        Grid.SetColumn(rule, 1);
        body.Children.Add(rule);

        _content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        _content.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        var r1 = new Border { Height = 1, Background = WB.Divider };
        var r2 = new Border { Height = 1, Background = WB.Divider };
        Grid.SetRow(header, 0);
        Grid.SetRow(r1, 1);
        Grid.SetRow(toolRow, 2);
        Grid.SetRow(r2, 3);
        Grid.SetRow(body, 4);
        _content.Children.Add(header);
        _content.Children.Add(r1);
        _content.Children.Add(toolRow);
        _content.Children.Add(r2);
        _content.Children.Add(body);

        _message.HorizontalAlignment = HorizontalAlignment.Center;
        _message.VerticalAlignment = VerticalAlignment.Center;
        _message.Visibility = Visibility.Collapsed;

        _toast.Background = WB.Fg;
        _toast.CornerRadius = new CornerRadius(8);
        _toast.Padding = new Thickness(14, 8, 14, 8);
        _toastText.Foreground = WB.Surface;
        _toast.Child = _toastText;

        var host = new Grid();
        host.Children.Add(_content);
        host.Children.Add(_message);
        host.Children.Add(_toast);
        Content = WB.Card(host);
    }

    private static TextBlock SectionLabel(string text)
    {
        var t = WB.Text(text.ToUpperInvariant(), 11, true, WB.Muted);
        t.CharacterSpacing = 80;
        return t;
    }

    private static Button ToolButton(string text, Action click)
    {
        var b = new Button
        {
            Content = WB.Text(text, 12),
            Padding = new Thickness(10, 4, 10, 4),
            MinHeight = 0,
            CornerRadius = new CornerRadius(7),
            BorderBrush = WB.Stroke,
            BorderThickness = new Thickness(1),
            Background = WB.Surface,
        };
        b.Click += (_, _) => click();
        return b;
    }

    private DateTime? PinnedAt => _cursor.PinnedAt;

    private bool OnKey(VirtualKey key)
    {
        if (_shown is null) return false;
        switch (key)
        {
            case VirtualKey.Down: _model.MoveDown(_model.Rows(_shown)); break;
            case VirtualKey.Up: _model.MoveUp(_model.Rows(_shown)); break;
            case VirtualKey.Right: _model.OpenOrDescend(_shown); break;
            case VirtualKey.Left: _model.CloseOrAscend(_shown); break;
            case VirtualKey.Enter or VirtualKey.Space: _model.ToggleSelected(_shown); break;
            default: return false;
        }
        Refresh();
        if (_model.Selected is AgentRowId id) _tree.Reveal(id);
        return true;
    }

    private void Queue()
    {
        if (_queued) return;
        _queued = true;
        DispatcherQueue.TryEnqueue(() =>
        {
            _queued = false;
            Refresh();
        });
    }

    private void Refresh()
    {
        if (!IsLoaded || _binding) return;
        _binding = true;
        try
        {
            var at = PinnedAt;
            var full = _model.Tree(_vm, at);
            _model.Sync(full);
            var shown = _model.Shown(full);
            _full = full;
            _shown = shown;
            _panel.Live = at is null;
            Follow(at is null ? AgentsModel.DetailKey(_model.Selected, full) : null);
            if (!_vm.AgentsAvailable)
            {
                ShowMessage(_vm.Node.Kind == NodeKind.Local
                    ? WB.Text("This PC sends no AI session data.", 14, false, WB.Muted)
                    : HostActionDialog.NewerSampler(_vm.Node));
                return;
            }
            if (full.Summary.Sessions == 0)
            {
                ShowMessage(WB.Text("No AI session runs on this host.", 14, false, WB.Muted));
                return;
            }
            _message.Visibility = Visibility.Collapsed;
            _content.Visibility = Visibility.Visible;

            Header(full.Summary, at);
            _group.Select((int)_model.Grouping);
            _tree.EmptyText = _model.FilterActive ? $"No row matches \"{_model.Filter}\"." : "No rows.";
            _tree.SetRows(_model.Rows(shown), _model.Selected, _vm.Cores);
            var node = _model.Selected is AgentRowId sel ? full.Find(sel) : null;
            _panel.Show(node, full, _model, _model.CanStop);
            ShowToast();
        }
        finally { _binding = false; }
    }

    /// <summary>Reads the detail of the selected session now and every 15 s. A new session or a past sample ends the old read.</summary>
    private void Follow(AgentKey? key)
    {
        if (key == _followKey) return;
        _followCts?.Cancel();
        _followCts = null;
        _followKey = key;
        if (key is not { } k || !_model.CanStop) return;
        var cts = _followCts = new CancellationTokenSource();
        _ = _model.FollowAsync(k, cts.Token);
    }

    private void ShowMessage(UIElement content)
    {
        _message.Content = content;
        _message.Visibility = Visibility.Visible;
        _content.Visibility = Visibility.Collapsed;
    }

    private void ShowToast()
    {
        if (_model.Notice is { } n)
        {
            _toastText.Text = n;
            _toast.Visibility = Visibility.Visible;
            _toastTimer.Stop();
            _toastTimer.Start();
        }
        else _toast.Visibility = Visibility.Collapsed;
    }

    private void Header(AgentSummary s, DateTime? at)
    {
        var cores = Math.Max(_vm.Cores ?? 1, 1);
        var max = cores * 100.0;
        _big.Text = AgentText.Cpu(s.Cpu);
        _bigText.Text = $"CPU · {s.Cpu / 100:0.0}" + (_vm.Cores is int c ? $" of {c} cores" : " cores") + $" · {StringFormatters.Bytes(s.Rss)} memory";
        _stats.Text = $"{s.Active} active of {s.Sessions} sessions · {s.Procs} processes · other processes {AgentText.Cpu(s.OtherCpu)}";
        var ai = Math.Clamp(s.Cpu / max, 0, 1);
        var other = Math.Clamp(s.OtherCpu / max, 0, 1 - ai);
        _barAiCol.Width = new GridLength(ai, GridUnitType.Star);
        _barOtherCol.Width = new GridLength(other, GridUnitType.Star);
        _barFreeCol.Width = new GridLength(Math.Max(0, 1 - ai - other), GridUnitType.Star);
        DrawChart(at, cores);
    }

    // Chart

    private void DrawChart(DateTime? at, int cores)
    {
        var end = at ?? DateTime.UtcNow;
        var window = (From: end - ChartSpan, To: end);
        var live = _vm.Agents.CpuPoints(window.From, window.To);
        var points = live;
        if (_cache is not null)
        {
            LoadCloud(end, cores);
            var rest = _cloudPoints.Where(p => p.T >= window.From && p.T <= window.To).ToList();
            points = rest.Count == 0 ? live : rest.Concat(live.Where(p => p.T > rest[^1].T)).ToList();
        }
        var top = Math.Max(100, Math.Ceiling((points.Count == 0 ? 0 : points.Max(p => p.Value)) / 100) * 100);
        var dark = WB.IsDark(this);
        var line = new ChartSeries("AI CPU", WB.Metric(RailMetric.Cpu, dark), points);
        _chart.Bind(new[] { line }, window, new ChartFormat(v => $"{Math.Round(v):0}%", top), _chartCursor);
    }

    /// <summary>Reads <c>agent_cpu</c> (percent of the host) and keeps it in percent of one core.</summary>
    private async void LoadCloud(DateTime end, int cores)
    {
        static DateTime Floor(DateTime t) => new(t.Ticks - t.Ticks % TimeSpan.TicksPerMinute, DateTimeKind.Utc);
        var to = Floor(end);
        if (_cloudKey == (to, true)) return;
        _cloudKey = (to, true);
        _cloudCts?.Cancel();
        var cts = _cloudCts = new CancellationTokenSource();
        try
        {
            var linux = string.Equals(_vm.HostOs, "linux", StringComparison.OrdinalIgnoreCase);
            var r = await _cache!.HistoryAsync(_vm.Node.Id, WorkbenchSeries.Metrics(HostTab.Agents, linux), to - ChartSpan, to,
                TimeSpan.FromSeconds(10), cts.Token);
            if (cts.IsCancellationRequested) return;
            _cloudPoints = (r.Series.GetValueOrDefault("agent_cpu") ?? [])
                .Select(p => new TimedValue(p.Ts, WorkbenchSeries.Convert("agent_cpu", p.Value) * cores)).ToList();
            DispatcherQueue.TryEnqueue(Queue);
        }
        catch (OperationCanceledException) { }
        catch { _cloudKey = null; }
    }
}
