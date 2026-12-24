using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.Design;
using Towertail.WinUI.State;

namespace Towertail.WinUI.FullView;

/// <summary>
/// The Health tab: the score, its history, one row per check, the Sampler, Docker and Mounts cards,
/// the raw signals and the long-running processes. A card shows only when the sample has its block.
/// </summary>
public sealed class HealthTab : UserControl
{
    private readonly MetricChart _chart = new();
    private readonly Grid _ring = new() { Width = 120, Height = 120 };
    private readonly TextBlock _score = WB.Text("—", 32, false, null, true);
    private readonly TextBlock _level = WB.Text("", 12, true, WB.Muted);
    private readonly StackPanel _checks = new() { Spacing = 8, Padding = new Thickness(16, 4, 16, 12) };
    private readonly StackPanel _signals = new() { Spacing = 6, Padding = new Thickness(16, 4, 16, 12) };
    private readonly StackPanel _long = new() { Spacing = 6, Padding = new Thickness(16, 4, 16, 12) };
    private readonly StackPanel _cards = new() { Spacing = 12 };
    private ServerViewModel? _vm;
    private WorkbenchCursor? _cursor;
    private WorkbenchData? _data;
    private bool _queued;
    private bool _dirty = true;

    public HealthTab()
    {
        var ringCard = new StackPanel { Spacing = 8, Padding = new Thickness(16), HorizontalAlignment = HorizontalAlignment.Center };
        var scoreBox = new StackPanel { VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
        _score.HorizontalAlignment = HorizontalAlignment.Center;
        _level.HorizontalAlignment = HorizontalAlignment.Center;
        scoreBox.Children.Add(_score);
        scoreBox.Children.Add(_level);
        var ringHost = new Grid { Width = 120, Height = 120 };
        ringHost.Children.Add(_ring);
        ringHost.Children.Add(scoreBox);
        ringCard.Children.Add(ringHost);

        var chartBox = new Grid { Margin = new Thickness(8, 8, 8, 8), MinHeight = 200 };
        chartBox.Children.Add(_chart);
        var left = new Grid { RowSpacing = 12 };
        left.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        left.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        var topRow = new Grid { ColumnSpacing = 12 };
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var chartCard = WB.Card(chartBox);
        Grid.SetColumn(chartCard, 1);
        topRow.Children.Add(WB.Card(ringCard));
        topRow.Children.Add(chartCard);
        left.Children.Add(topRow);

        var sections = new StackPanel { Spacing = 12 };
        sections.Children.Add(Section("Checks", _checks));
        sections.Children.Add(_cards);
        sections.Children.Add(Section("Signals", _signals));
        sections.Children.Add(Section("Long-running processes", _long));
        var scroll = new ScrollViewer { Content = sections, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Grid.SetRow(scroll, 1);
        left.Children.Add(scroll);
        Content = left;
    }

    private static UIElement Section(string title, UIElement body)
    {
        var s = new StackPanel();
        var h = WB.Text(title.ToUpperInvariant(), 11, true, WB.Muted);
        h.CharacterSpacing = 80;
        h.Margin = new Thickness(16, 12, 16, 6);
        s.Children.Add(h);
        s.Children.Add(body);
        return WB.Card(s);
    }

    public void Bind(ServerViewModel vm, WorkbenchCursor cursor, WorkbenchData data)
    {
        _vm = vm;
        _cursor = cursor;
        _data = data;
        vm.PropertyChanged += (_, a) =>
        {
            if (a.PropertyName is nameof(ServerViewModel.LastSeen) or nameof(ServerViewModel.HealthScore) or nameof(ServerViewModel.Health)) Queue(true);
        };
        cursor.PropertyChanged += (_, a) =>
        {
            if (a.PropertyName is nameof(WorkbenchCursor.Range) or nameof(WorkbenchCursor.Zoom)) Queue(true);
        };
        data.HistoryLoaded += () => DispatcherQueue.TryEnqueue(() => Queue(true));
        Loaded += (_, _) => Refresh();
        Refresh();
    }

    private void Queue(bool data)
    {
        _dirty |= data;
        if (_queued) return;
        _queued = true;
        DispatcherQueue.TryEnqueue(() => { _queued = false; Refresh(); });
    }

    private void Refresh()
    {
        if (_vm is null || _cursor is null || _data is null) return;
        if (!IsLoaded) return;
        _dirty = false;
        _data.EnsureHistory(HostTab.Health);
        var dark = WB.IsDark(this);
        var hs = _vm.HealthScore;
        var tint = WB.Brush(WB.Level(hs.Level, dark));
        _score.Text = hs.Score.ToString("0");
        _score.Foreground = tint;
        _level.Text = hs.Level.ToString().ToUpperInvariant();
        DrawRing(hs.Score / 100, tint, dark);
        _chart.Bind(_data.Lines(RailMetric.Health, dark), _data.Window, _data.Format(RailMetric.Health), _cursor);

        _checks.Children.Clear();
        if (hs.Parts.Count == 0) _checks.Children.Add(WB.Text("No checks yet.", 12, false, WB.Muted));
        foreach (var p in hs.Parts) _checks.Children.Add(CheckRow(p, dark));

        RefreshCards(dark);
        RefreshSignals();
        RefreshLong();
    }

    private void DrawRing(double fraction, Brush tint, bool dark)
    {
        _ring.Children.Clear();
        _ring.Children.Add(new Ellipse { Stroke = WB.Stroke, StrokeThickness = 8, Width = 112, Height = 112 });
        fraction = Math.Clamp(fraction, 0.001, 0.9999);
        const double r = 56, cx = 60, cy = 60;
        var angle = fraction * 2 * Math.PI;
        var end = new global::Windows.Foundation.Point(cx + r * Math.Sin(angle), cy - r * Math.Cos(angle));
        var fig = new PathFigure { StartPoint = new global::Windows.Foundation.Point(cx, cy - r), IsClosed = false };
        fig.Segments.Add(new ArcSegment
        {
            Point = end,
            Size = new global::Windows.Foundation.Size(r, r),
            IsLargeArc = fraction > 0.5,
            SweepDirection = SweepDirection.Clockwise,
        });
        var geo = new PathGeometry();
        geo.Figures.Add(fig);
        var canvas = new Canvas { Width = 120, Height = 120 };
        canvas.Children.Add(new Microsoft.UI.Xaml.Shapes.Path { Data = geo, Stroke = tint, StrokeThickness = 8, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round });
        _ring.Children.Add(canvas);
    }

    private string ValueOf(HealthScorePart p) => p.Check switch
    {
        HealthCheck.Cpu or HealthCheck.Mem or HealthCheck.Disk or HealthCheck.Pids or HealthCheck.Files or HealthCheck.Inodes => (p.Value).ToString("P0", CultureInfo.InvariantCulture),
        HealthCheck.MemPressure => $"{p.Value:0}%",
        HealthCheck.IoPressure => $"{p.Value:0.0}%",
        HealthCheck.DockerSpace => HealthStatus.Gigabytes((long)p.Value),
        HealthCheck.SampleTime => $"{p.Value.ToString("0.0", CultureInfo.InvariantCulture)} s",
        HealthCheck.NfsMounts or HealthCheck.NfsResets => $"{N((long)p.Value)} / h",
        HealthCheck.DockerRuntime => p.Value == 1 ? "running" : "stopped",
        HealthCheck.CollectorTimeouts when _vm?.Health.Info?.Sampler?.TimeoutCollectors is { Count: > 0 } tc
            => $"{N((long)p.Value)} ({string.Join(", ", tc)})",
        _ => N((long)p.Value),
    };

    /// <summary>The metric that holds the limits of a check. Null for the long-running process check.</summary>
    private static ThresholdMetric? MetricOf(HealthCheck c) => c switch
    {
        HealthCheck.Cpu => ThresholdMetric.Cpu,
        HealthCheck.Mem => ThresholdMetric.Mem,
        HealthCheck.Disk => ThresholdMetric.Disk,
        HealthCheck.Procs => ThresholdMetric.Procs,
        HealthCheck.Zombies => ThresholdMetric.Zombies,
        HealthCheck.Pids => ThresholdMetric.Pids,
        HealthCheck.Files => ThresholdMetric.Files,
        HealthCheck.Inodes => ThresholdMetric.Inodes,
        HealthCheck.MemPressure => ThresholdMetric.MemPressure,
        HealthCheck.IoPressure => ThresholdMetric.IoPressure,
        HealthCheck.DockerVolumes => ThresholdMetric.DockerVolumes,
        HealthCheck.DockerSpace => ThresholdMetric.DockerSpace,
        HealthCheck.NetworkMounts => ThresholdMetric.NetworkMounts,
        HealthCheck.CollectorTimeouts => ThresholdMetric.CollectorTimeouts,
        HealthCheck.SampleTime => ThresholdMetric.SampleTime,
        HealthCheck.NfsMounts => ThresholdMetric.NfsMounts,
        HealthCheck.NfsResets => ThresholdMetric.NfsResets,
        HealthCheck.KernelPanics => ThresholdMetric.KernelPanics,
        _ => null,
    };

    private static string LimitOf(HealthScorePart p)
    {
        if (p.Check == HealthCheck.DockerRuntime) return "info only";
        if (p.Limit is not { } l || MetricOf(p.Check) is not { } m) return p.Check == HealthCheck.LongProc ? "over the CPU rule" : "";
        // Pressure limits are stored in percent, not as fractions.
        string F(double v) => m is ThresholdMetric.MemPressure or ThresholdMetric.IoPressure ? $"{v:0.##}%" : m.Format(v);
        var text = $"warn {F(l.Warn)} · critical {F(l.Critical)}";
        return m switch
        {
            ThresholdMetric.CollectorTimeouts => text + ", in 10 min",
            ThresholdMetric.NfsMounts or ThresholdMetric.NfsResets => $"warn {F(l.Warn)} / h · critical {F(l.Critical)} / h, for 10 min",
            ThresholdMetric.KernelPanics => text + ", in 7 days",
            _ => text,
        };
    }

    /// <summary>The series of a check and its y range. Null when the check has no series.</summary>
    private (IReadOnlyList<TimedValue> Points, double? Max)? SparkOf(HealthScorePart p, bool dark)
    {
        if (_vm is not { } vm || _data is not { } data) return null;
        var linux = string.Equals(vm.HostOs, "linux", StringComparison.OrdinalIgnoreCase);
        (IReadOnlyList<TimedValue>, double?) Rail(RailMetric m) => (data.Lines(m, dark)[0].Points, 100);
        (IReadOnlyList<TimedValue>, double?) Named(string name, double? max = null, MetricSeries? live = null) => (data.Named(name, live), max);
        (IReadOnlyList<TimedValue> Points, double? Max) src = p.Check switch
        {
            HealthCheck.Cpu => Rail(RailMetric.Cpu),
            HealthCheck.Mem => Rail(RailMetric.Mem),
            HealthCheck.Disk => Rail(RailMetric.Disk),
            HealthCheck.Procs => Named("procs", live: vm.ProcCountSeries),
            HealthCheck.Zombies => Named("zombies"),
            HealthCheck.Pids => Named("pids", 1),
            HealthCheck.Files => Named("files", 1),
            HealthCheck.Inodes => Named("inodes", 1),
            HealthCheck.MemPressure => Named(linux ? "psi_mem" : "mem_pressure", 100),
            HealthCheck.IoPressure => Named("psi_io_full", 100),
            HealthCheck.DockerVolumes => Named("docker_volumes"),
            HealthCheck.DockerSpace => Named("docker_reclaim"),
            HealthCheck.NetworkMounts => Named("network_mounts"),
            HealthCheck.CollectorTimeouts => Named("collector_timeouts"),
            HealthCheck.SampleTime => Named("sample_time"),
            _ => (Array.Empty<TimedValue>(), null),
        };
        return src.Points.Count < 2 ? null : src;
    }

    private UIElement Spark(HealthScorePart p, Brush color, bool dark)
    {
        const double w = 120, h = 22;
        var canvas = new Canvas { Width = w, Height = h, VerticalAlignment = VerticalAlignment.Center };
        if (_data is null || SparkOf(p, dark) is not { } src) return canvas;
        var (from, to) = _data.Window;
        var span = Math.Max(1, (to - from).TotalSeconds);
        var top = src.Max ?? Math.Max(1, src.Points.Max(v => v.Value) * 1.15);
        var points = new PointCollection();
        foreach (var v in src.Points)
        {
            var x = Math.Clamp((v.T - from).TotalSeconds / span, 0, 1) * w;
            var y = h - 1 - Math.Clamp(v.Value / top, 0, 1) * (h - 2);
            points.Add(new global::Windows.Foundation.Point(x, y));
        }
        canvas.Children.Add(new Polyline { Points = points, Stroke = color, StrokeThickness = 1.5, StrokeLineJoin = PenLineJoin.Round });
        return canvas;
    }

    private UIElement CheckRow(HealthScorePart p, bool dark)
    {
        var color = WB.Brush(WB.Level(p.Level, dark));
        var grid = new Grid { ColumnSpacing = 12 };
        foreach (var w in new[] { 8.0, 180.0, 130.0, 120.0, 0.0, 30.0, 70.0 })
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = w == 0 ? new GridLength(1, GridUnitType.Star) : new GridLength(w) });
        var dot = new Ellipse { Width = 8, Height = 8, Fill = color, VerticalAlignment = VerticalAlignment.Center };
        var name = WB.Text(p.Label, 13);
        name.TextTrimming = TextTrimming.CharacterEllipsis;
        var value = WB.Text(ValueOf(p), 12, true, color, p.Level != HealthLevel.Nominal);
        value.TextTrimming = TextTrimming.CharacterEllipsis;
        var limit = WB.Text(LimitOf(p), 12, true, WB.Faint);
        limit.TextTrimming = TextTrimming.CharacterEllipsis;
        var score = WB.Text(p.Score.ToString("0"), 12, true, WB.Muted);
        score.HorizontalAlignment = HorizontalAlignment.Right;
        var barBack = new Grid { Height = 5, VerticalAlignment = VerticalAlignment.Center };
        barBack.Children.Add(new Border { Background = WB.Stroke, CornerRadius = new CornerRadius(3) });
        var bar = new Border { Background = color, CornerRadius = new CornerRadius(3), HorizontalAlignment = HorizontalAlignment.Left };
        barBack.SizeChanged += (_, e) => bar.Width = e.NewSize.Width * Math.Clamp(p.Score / 100, 0.02, 1);
        barBack.Children.Add(bar);
        var cells = new UIElement[] { dot, name, value, Spark(p, color, dark), limit, score, barBack };
        for (var i = 0; i < cells.Length; i++)
        {
            Grid.SetColumn((FrameworkElement)cells[i], i);
            grid.Children.Add(cells[i]);
        }
        return grid;
    }

    // Sampler, Docker and Mounts cards.

    private void RefreshCards(bool dark)
    {
        _cards.Children.Clear();
        if (_vm?.Health is not { Info: { } h } status) return;
        var limits = _vm.Thresholds.HealthOrDefault;
        if (h.Nfs is { } nfs)
            foreach (var src in nfs.SourceList.Where(s => NfsLevel(s, nfs.Log, limits) != HealthLevel.Nominal))
                _cards.Children.Add(NfsAlertCard(_vm.Node, src, NfsLevel(src, nfs.Log, limits), dark));
        if (h.Sampler is { } sm) _cards.Children.Add(SamplerCard(sm, dark));
        if (h.Docker is { } dk) _cards.Children.Add(DockerCard(_vm.Node, _vm.HostOs, dk, status, dark));
        if (h.Mounts is { } mt) _cards.Children.Add(MountsCard(mt, status, h.Nfs, limits, dark));
        if (h.Crashes is { } cr) _cards.Children.Add(CrashesCard(cr, h.Nfs, dark));
    }

    /// <summary>The worst level of a source. The rates cover the last 10 minutes, so this matches the 10 minute alert.</summary>
    private static HealthLevel NfsLevel(NfsSource s, bool log, HealthLimits limits)
        => (HealthLevel)Math.Max(
            (int)HealthStatus.LevelOf(s.MountsPerH, limits.NfsMounts),
            log ? (int)HealthStatus.LevelOf(s.ResetsPerH, limits.NfsResets) : 0);

    private UIElement NfsAlertCard(Node node, NfsSource src, HealthLevel level, bool dark)
    {
        var color = WB.Brush(WB.Level(level, dark));
        var body = new StackPanel { Spacing = 8, Padding = new Thickness(16, 12, 16, 12) };
        var head = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        head.Children.Add(new Ellipse { Width = 10, Height = 10, Fill = color, VerticalAlignment = VerticalAlignment.Center });
        head.Children.Add(WB.Text("NFS server drops connections", 15, false, null, true));
        head.Children.Add(Pill(src.Source, color));
        body.Children.Add(head);
        var text = WB.Text($"About {N(src.MountsPerH)} NFS mounts and {N(src.ResetsPerH)} connection resets each hour in the last 10 minutes. Each reset and remount is a chance to hit a race in the macOS NFS client. That race can crash the Mac.", 12.5);
        text.TextWrapping = TextWrapping.Wrap;
        body.Children.Add(text);
        var steps = NfsSteps.For(src.Source);
        for (var i = 0; i < steps.Count; i++)
        {
            var (label, action) = (steps[i].Text, steps[i].Action);
            var step = WB.Text(label, 13);
            step.TextWrapping = TextWrapping.Wrap;
            step.VerticalAlignment = VerticalAlignment.Center;
            UIElement button = new Grid();
            if (action is { } orb)
            {
                var run = new Button { Content = $"{orb} OrbStack", HorizontalAlignment = HorizontalAlignment.Stretch };
                if (orb == OrbStackAction.Restart) run.Style = HostActionDialog.Accent;
                run.Click += async (_, _) => await OrbStackAsync(node, orb);
                button = run;
            }
            var row = TableRow(new[] { 18.0, 0, 0 }, new[] { WB.Text($"{i + 1}", 13, false, null, true), step, button });
            row.ColumnDefinitions[2].Width = GridLength.Auto;
            body.Children.Add(row);
        }
        return WB.Card(body);
    }

    /// <summary>The dialog asks first. It runs the action only after the approval.</summary>
    private async Task OrbStackAsync(Node node, OrbStackAction action)
    {
        var env = App.Current.Environment;
        var model = new HostActionModel(node, HostActionCopy.OrbStack(node, action), async n =>
        {
            await using var session = env.Connect(n);
            await OrbStackControl.RunAsync(action, session);
        });
        await HostActionDialog.ShowAsync(XamlRoot, model);
    }

    private static Border Pill(string text, Brush background) => new()
    {
        Background = background,
        CornerRadius = new CornerRadius(10),
        Padding = new Thickness(8, 1, 8, 1),
        VerticalAlignment = VerticalAlignment.Center,
        Child = WB.Text(text, 11, false, new SolidColorBrush(Microsoft.UI.Colors.White), true),
    };

    private static void CopyText(string text)
    {
        var pkg = new global::Windows.ApplicationModel.DataTransfer.DataPackage();
        pkg.SetText(text);
        global::Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(pkg);
    }

    /// <summary>A card with a title, a note at the right, a column header and the rows.</summary>
    private static UIElement Card(string title, UIElement? note, (string Text, double Width, bool Right)[] columns, IEnumerable<UIElement> rows, UIElement? foot, UIElement? lead = null)
    {
        var body = new StackPanel { Spacing = 8, Padding = new Thickness(16, 4, 16, 12) };
        var head = new Grid { Margin = new Thickness(16, 12, 16, 6), ColumnSpacing = 12 };
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var h = WB.Text(title.ToUpperInvariant(), 11, true, WB.Muted);
        h.CharacterSpacing = 80;
        head.Children.Add(h);
        if (note is FrameworkElement n)
        {
            n.HorizontalAlignment = HorizontalAlignment.Right;
            Grid.SetColumn(n, 1);
            head.Children.Add(n);
        }
        if (lead is not null) body.Children.Add(lead);
        var cols = columns.Select(c => c.Width).ToArray();
        var labels = columns.Select(c =>
        {
            var t = WB.Text(c.Text.ToUpperInvariant(), 10.5, true, WB.Muted);
            t.CharacterSpacing = 60;
            if (c.Right) t.HorizontalAlignment = HorizontalAlignment.Right;
            return (UIElement)t;
        });
        body.Children.Add(TableRow(cols, labels.ToArray()));
        foreach (var r in rows) body.Children.Add(r);
        if (foot is not null) body.Children.Add(foot);
        var s = new StackPanel();
        s.Children.Add(head);
        s.Children.Add(body);
        return WB.Card(s);
    }

    /// <summary>One row of a card table. A width of 0 takes the free space.</summary>
    private static Grid TableRow(double[] widths, UIElement[] cells)
    {
        var grid = new Grid { ColumnSpacing = 12 };
        foreach (var w in widths)
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = w == 0 ? new GridLength(1, GridUnitType.Star) : new GridLength(w) });
        for (var i = 0; i < cells.Length; i++)
        {
            Grid.SetColumn((FrameworkElement)cells[i], i);
            grid.Children.Add(cells[i]);
        }
        return grid;
    }

    private static TextBlock Right(TextBlock t)
    {
        t.HorizontalAlignment = HorizontalAlignment.Right;
        return t;
    }

    private static StackPanel Inline(params TextBlock[] parts)
    {
        var p = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        foreach (var t in parts) p.Children.Add(t);
        return p;
    }

    private static readonly Dictionary<string, string> CollectorTitles = new()
    {
        ["cpu"] = "CPU and load", ["mem"] = "Memory", ["swap"] = "Swap", ["disks"] = "Disks",
        ["disk_io"] = "Disk I/O", ["net"] = "Network totals", ["host"] = "Host", ["procs"] = "Processes",
        ["agents"] = "AI agents", ["ports"] = "Ports", ["health"] = "Health signals", ["mounts"] = "Mounts",
        ["docker"] = "Docker", ["nfs_mounts"] = "Mount table diff", ["nfs_log"] = "NFS kernel log", ["panics"] = "Panic reports",
    };

    private static string Took(long ms) => ms < 1000 ? $"{ms} ms" : $"{(ms / 1000.0).ToString("0.0", CultureInfo.InvariantCulture)} s";

    /// <summary>The dot color and the result text of one collector run. Off has no color.</summary>
    private static (global::Windows.UI.Color? Tint, string Text) RunState(CollectorRun c, DateTime now, bool dark) => c.Result switch
    {
        "ok" => (WB.Ok(dark), c.Name == "mounts" ? "counted only" : "sent"),
        "timeout" or "busy" => (WB.Warn(dark), c.LastTs is { } t
            ? $"{c.Result}: skipped, last good value is {ShortDuration.Text(now - t.ToUniversalTime())} old"
            : $"{c.Result}: skipped, no good value yet"),
        "error" => (WB.Critical(dark), "error"),
        _ => (null, c.Result),
    };

    private static UIElement SamplerCard(SamplerInfo sm, bool dark)
    {
        var sec = sm.SampleMs / 1000.0;
        var timeouts = sm.Timeouts10m > 0;
        var note = Inline(
            WB.Text("last sample took", 12, true, WB.Muted),
            WB.Text($"{sec.ToString("0.0", CultureInfo.InvariantCulture)} s", 13, false, null, true),
            WB.Text(timeouts ? $"· {N(sm.Timeouts10m)} collector timeouts in 10 min" : "· sent on time", 12, true,
                timeouts ? WB.Brush(WB.Warn(dark)) : WB.Muted));
        var widths = new[] { 8.0, 150, 90, 80, 0 };
        var now = DateTime.UtcNow;
        var rows = (sm.Collectors ?? Array.Empty<CollectorRun>()).Select(c =>
        {
            var (tint, text) = RunState(c, now, dark);
            var dot = new Ellipse { Width = 8, Height = 8, Fill = tint is { } d ? WB.Brush(d) : WB.Faint, VerticalAlignment = VerticalAlignment.Center };
            return (UIElement)TableRow(widths, new UIElement[]
            {
                dot,
                WB.Text(CollectorTitles.GetValueOrDefault(c.Name, c.Name), 13),
                WB.Text(c.Tier == 1 ? "essential" : "secondary", 12, true, WB.Muted),
                WB.Text(Took(c.TookMs), 12, true),
                WB.Text(text, 12, false, c.Result == "ok" || tint is null ? WB.Muted : WB.Brush(tint.Value)),
            });
        }).ToList();
        if (rows.Count == 0) rows.Add(WB.Text("The sampler sent no collector times.", 12, false, WB.Muted));
        var foot = WB.Text("Essential: always in the sample, no child processes. Secondary: 3 s limit each; a late one sends its last good value and its age.", 11.5, true, WB.Muted);
        foot.TextWrapping = TextWrapping.Wrap;
        return Card("Sampler", note,
            new[] { ("", 8.0, false), ("Collector", 150.0, false), ("Tier", 90.0, false), ("Time", 80.0, false), ("Result", 0.0, false) },
            rows, foot);
    }

    private UIElement DockerCard(Node node, string? hostOs, DockerInfo dk, HealthStatus status, bool dark)
    {
        var note = WB.Text("from the Docker socket · 2 s limit", 12, true, WB.Muted);
        var widths = new[] { 0.0, 64, 90, 110 };
        var lead = dk.Runtime is { } rt ? RuntimeRow(rt, dark) : null;
        if (!string.IsNullOrEmpty(dk.Error))
        {
            var err = WB.Text($"The sampler could not read Docker: {dk.Error}", 12, false, WB.Brush(WB.Warn(dark)));
            err.TextWrapping = TextWrapping.Wrap;
            return Card("Docker", note, Array.Empty<(string, double, bool)>(), new[] { err }, null, lead);
        }
        var volumeTint = status.TintOf(HealthSignal.DockerVolumes);
        UIElement Row(string label, int total, string unused, long free, HealthLevel level) => TableRow(widths, new UIElement[]
        {
            WB.Text(label, 13),
            Right(WB.Text(N(total), 13)),
            Right(WB.Text(unused, 13, false, level == HealthLevel.Nominal ? null : WB.Brush(WB.Level(level, dark)), true)),
            Right(WB.Text(HealthStatus.Gigabytes(free), 13)),
        });
        var r = dk.Reclaimable;
        var rows = new[]
        {
            Row("Volumes", dk.Volumes, N(dk.VolumesUnused), r.Volumes, volumeTint),
            Row("Images", dk.Images, N(dk.ImagesUnused), r.Images, HealthLevel.Nominal),
            Row("Containers", dk.Containers, $"{N(dk.ContainersStopped)} stopped", r.Containers, HealthLevel.Nominal),
            Row("Build cache", dk.BuildCache, N(dk.BuildCache), r.BuildCache, HealthLevel.Nominal),
        };
        var spaceTint = status.TintOf(HealthSignal.DockerSpace);
        var free = new Button { Content = "Free up space", Style = HostActionDialog.Accent };
        free.Click += async (_, _) => await DockerCleanupDialog.ShowAsync(XamlRoot, node, hostOs, r);
        var foot = new Grid { ColumnSpacing = 12, Margin = new Thickness(0, 4, 0, 0) };
        foot.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        foot.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var total = WB.Text($"{HealthStatus.Gigabytes(r.Total)} is not in use", 13,
            false, spaceTint == HealthLevel.Nominal ? null : WB.Brush(WB.Level(spaceTint, dark)), true);
        total.VerticalAlignment = VerticalAlignment.Center;
        foot.Children.Add(total);
        Grid.SetColumn(free, 1);
        foot.Children.Add(free);
        return Card("Docker", note,
            new[] { ("Item", 0.0, false), ("Total", 64.0, true), ("Unused", 90.0, true), ("Prune frees", 110.0, true) },
            rows, foot, lead);
    }

    /// <summary>The program that runs the engine, its state and its socket. Info only.</summary>
    private static UIElement RuntimeRow(DockerRuntime rt, bool dark)
    {
        var tint = rt.IsRunning ? WB.Ok(dark) : rt.State == "stopped" ? WB.Warn(dark) : (global::Windows.UI.Color?)null;
        var row = TableRow(new[] { 8.0, 0, 0, 0 }, new UIElement[]
        {
            new Ellipse { Width = 8, Height = 8, Fill = tint is { } c ? WB.Brush(c) : WB.Faint, VerticalAlignment = VerticalAlignment.Center },
            WB.Text(rt.Title, 13, false, null, true),
            WB.Text(rt.State, 13, false, tint is { } t ? WB.Brush(t) : WB.Muted),
            Right(WB.Text(rt.Socket ?? "", 12, true, WB.Muted)),
        });
        row.ColumnDefinitions[1].Width = GridLength.Auto;
        row.ColumnDefinitions[2].Width = GridLength.Auto;
        var head = WB.Text("RUNTIME", 10.5, true, WB.Muted);
        head.CharacterSpacing = 60;
        var s = new StackPanel { Spacing = 8 };
        s.Children.Add(head);
        s.Children.Add(row);
        return s;
    }

    private static UIElement MountsCard(MountInfo mt, HealthStatus status, NfsInfo? nfs, HealthLimits limits, bool dark)
    {
        var note = WB.Text("network mounts are counted, not measured", 12, true, WB.Muted);
        var widths = new[] { 0.0, 64, 200 };
        var netTint = status.TintOf(HealthSignal.NetworkMounts);
        UIElement Row(string label, int count, string space, HealthLevel level) => TableRow(widths, new UIElement[]
        {
            WB.Text(label, 13),
            Right(WB.Text(N(count), 13, false, level == HealthLevel.Nominal ? null : WB.Brush(WB.Level(level, dark)), true)),
            Right(WB.Text(space, 12, true, WB.Muted)),
        });
        var disks = status.Disks ?? Array.Empty<DiskSample>();
        var space = string.Join(" · ", disks.Select(d => d.Total > 0 ? $"{d.Mount} {(double)d.Used / d.Total:P0}" : d.Mount));
        var rows = new List<UIElement> { Row("Local disks (measured)", mt.Local, space, HealthLevel.Nominal) };
        foreach (var d in disks.Where(d => d.Volumes is { Count: > 0 }))
            rows.Add(Row($"Other volumes in {d.Mount}", d.Volumes!.Count, "shown as 1 row", HealthLevel.Nominal));
        if (mt.NetworkByType is { Count: > 0 } types)
            foreach (var (type, count) in types.OrderByDescending(t => t.Value).ThenBy(t => t.Key, StringComparer.Ordinal))
                rows.Add(Row($"Network: {type}", count, "not measured", netTint));
        else if (mt.Network > 0)
            rows.Add(Row("Network", mt.Network, "not measured", netTint));
        rows.Add(Row("Virtual (tmpfs, overlay, proc)", mt.Virtual, "skipped", HealthLevel.Nominal));
        return Card("Mounts", note,
            new[] { ("Group", 0.0, false), ("Count", 64.0, true), ("Space", 200.0, true) },
            rows, nfs is null ? null : NfsTable(nfs, limits, dark));
    }

    /// <summary>The NFS activity of each source. Resets show a dash when no kernel log reader ran.</summary>
    private static UIElement NfsTable(NfsInfo nfs, HealthLimits limits, bool dark)
    {
        var widths = new[] { 0.0, 90, 90 };
        var s = new StackPanel { Spacing = 8, Margin = new Thickness(0, 8, 0, 0) };
        UIElement Head(string text, bool right)
        {
            var t = WB.Text(text.ToUpperInvariant(), 10.5, true, WB.Muted);
            t.CharacterSpacing = 60;
            return right ? Right(t) : t;
        }
        s.Children.Add(TableRow(widths, new[] { Head("NFS activity", false), Head("Mounts / h", true), Head("Resets / h", true) }));
        Brush? Tint(HealthLevel l) => l == HealthLevel.Nominal ? null : WB.Brush(WB.Level(l, dark));
        foreach (var src in nfs.SourceList)
        {
            var mountTint = Tint(HealthStatus.LevelOf(src.MountsPerH, limits.NfsMounts));
            var resetTint = Tint(HealthStatus.LevelOf(src.ResetsPerH, limits.NfsResets));
            s.Children.Add(TableRow(widths, new UIElement[]
            {
                WB.Text(src.Source, 13),
                Right(WB.Text(N(src.MountsPerH), 13, false, mountTint, mountTint is not null)),
                nfs.Log
                    ? Right(WB.Text(N(src.ResetsPerH), 13, false, resetTint, resetTint is not null))
                    : Right(WB.Text("—", 13, false, WB.Muted)),
            }));
        }
        if (nfs.SourceList.Count == 0)
            s.Children.Add(WB.Text("No NFS mounts or events in the last 10 minutes.", 12, false, WB.Muted));
        var foot = WB.Text(nfs.Log
            ? "The source comes from the device name. OrbStack: means OrbStack. Other servers show as host."
            : "The sampler has no kernel log reader, so it does not count resets.", 11.5, true, WB.Muted);
        foot.TextWrapping = TextWrapping.Wrap;
        s.Children.Add(foot);
        return s;
    }

    private static UIElement CrashesCard(CrashInfo cr, NfsInfo? nfs, bool dark)
    {
        var note = WB.Text("from /Library/Logs/DiagnosticReports", 12, true, WB.Muted);
        var rows = new List<UIElement>();
        UIElement Line(string label, string value) => TableRow(new[] { 110.0, 0 }, new UIElement[]
        {
            WB.Text(label.ToUpperInvariant(), 10.5, true, WB.Muted),
            WB.Text(value, 12, true),
        });
        if (!cr.IsRead)
        {
            var err = WB.Text($"The sampler could not read the panic reports: {cr.Error}", 12, false, WB.Brush(WB.Warn(dark)));
            err.TextWrapping = TextWrapping.Wrap;
            rows.Add(err);
        }
        else if (cr.PanicList.Count == 0)
        {
            rows.Add(Inline(
                new TextBlock { Text = "●", Foreground = WB.Brush(WB.Ok(dark)), FontSize = 12, VerticalAlignment = VerticalAlignment.Center },
                WB.Text("No kernel panics in the last 7 days.", 13)));
        }
        else
        {
            var p = cr.PanicList[0];
            var when = p.Date is { } d ? d.ToLocalTime().ToString("d MMM HH:mm", CultureInfo.InvariantCulture) : p.Ts;
            var title = Inline(WB.Text($"Kernel panic at {when}", 15, false, null, true));
            if (p.IsNfs) title.Children.Add(Pill("NFS client", WB.Brush(WB.Critical(dark))));
            rows.Add(title);
            if (p.IsNfs && nfs is { SourceList.Count: > 0 })
            {
                var note2 = WB.Text("The panic is in the NFS kernel extension. Check the NFS server activity in the Mounts card.", 12.5);
                note2.TextWrapping = TextWrapping.Wrap;
                rows.Add(note2);
            }
            rows.Add(Line("Message", p.Message));
            if (p.Kext is { Length: > 0 }) rows.Add(Line("Kext", p.Kext));
            var up = new List<string>();
            if (p.UptimeS is long u) up.Add(ShortDuration.Long(TimeSpan.FromSeconds(u)));
            if (p.OsVersion is { Length: > 0 } os) up.Add(os);
            if (up.Count > 0) rows.Add(Line("Up before", string.Join(" · ", up)));
            if (cr.Panics7d > 1) rows.Add(Line("In 7 days", $"{N(cr.Panics7d)} panics"));
            var copy = new Button { Content = "Copy summary", Padding = new Thickness(10, 3, 10, 3), HorizontalAlignment = HorizontalAlignment.Left };
            var summary = $"Kernel panic at {when}: {p.Message}" + (p.Kext is { Length: > 0 } k ? $" (kext {k})" : "");
            copy.Click += (_, _) => CopyText(summary);
            rows.Add(copy);
        }
        return Card("Crashes", note, Array.Empty<(string, double, bool)>(), rows, null);
    }

    private void RefreshSignals()
    {
        if (_vm is null) return;
        _signals.Children.Clear();
        var status = _vm.Health;
        var h = status.Info;
        if (h is null)
        {
            _signals.Children.Add(WB.Text("No health data from this host yet.", 12, false, WB.Muted));
            return;
        }
        Row("Processes", N(h.Procs), status.TintOf(HealthSignal.Procs));
        if (h.Zombies is int z)
        {
            var value = N(z);
            if (h.ZombieParents is { Count: > 0 } ps)
                value += "  —  " + string.Join(", ", ps.Select(p => $"{p.Name} (pid {p.Pid}): {N(p.Count)}"));
            Row("Zombies", value, status.TintOf(HealthSignal.Zombies));
        }
        if (h.PidsUsed is long pu && h.PidsMax is long pm) Row("PIDs", $"{N(pu)} / {N(pm)}", status.TintOf(HealthSignal.Pids));
        if (h.FilesUsed is long fu && h.FilesMax is long fm) Row("Open files", $"{N(fu)} / {N(fm)}", status.TintOf(HealthSignal.Files));
        if (h.Psi is { } psi)
        {
            Row("Memory pressure", $"some {psi.MemSome:0.0}%  ·  full {psi.MemFull:0.0}%", status.TintOf(HealthSignal.MemPressure));
            Row("I/O pressure", $"some {psi.IoSome:0.0}%  ·  full {psi.IoFull:0.0}%", status.TintOf(HealthSignal.IoPressure));
            Row("CPU pressure", $"some {psi.CpuSome:0.0}%", HealthLevel.Nominal);
        }
        if (h.MemPressure is int mp)
        {
            var label = mp switch { 4 => "critical", 2 => "warn", _ => "normal" };
            Row("Memory pressure", h.MemPressurePct is int pct ? $"{pct}% used  ·  kernel {label}" : label, status.TintOf(HealthSignal.MemPressure));
            // An old sampler sends the level with no number.
            if (h.MemPressurePct is null && _vm.Node.Kind != NodeKind.Local)
                _signals.Children.Add(HostActionDialog.NewerSampler(_vm.Node));
        }
        foreach (var d in status.Disks ?? Array.Empty<DiskSample>())
            if (d.InodesUsed is long iu && d.InodesTotal is long it && it > 0)
                Row($"Inodes {d.Mount}", $"{N(iu)} / {N(it)} ({(double)iu / it:P0})", HealthStatus.InodeLevel((double)iu / it, _vm.Thresholds.HealthOrDefault.Inodes));
    }

    private void Row(string label, string value, HealthLevel level)
    {
        var dark = WB.IsDark(this);
        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(180) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.Children.Add(WB.Text(label, 13, false, WB.Muted));
        var v = WB.Text(value, 12, true, level == HealthLevel.Nominal ? null : WB.Brush(WB.Level(level, dark)), level != HealthLevel.Nominal);
        v.TextWrapping = TextWrapping.Wrap;
        Grid.SetColumn(v, 1);
        grid.Children.Add(v);
        _signals.Children.Add(grid);
    }

    private void RefreshLong()
    {
        if (_vm is null || _cursor is null) return;
        _long.Children.Clear();
        if (_vm.LongProcs.Count == 0)
        {
            _long.Children.Add(WB.Text("No long-running processes.", 12, false, WB.Muted));
            return;
        }
        var now = DateTime.UtcNow;
        foreach (var lp in _vm.LongProcs)
        {
            var row = new Grid { ColumnSpacing = 12 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var text = WB.Text($"{lp.ShortName}  pid {lp.Pid}  ·  {lp.CpuPct:0}% CPU  ·  high for {ShortDuration.Text(lp.HighFor(now))}", 12, true);
            var ignore = new Button { Content = "Ignore on this host", Padding = new Thickness(8, 2, 8, 2), FontSize = 11 };
            var name = lp.Name;
            ignore.Click += async (_, _) =>
            {
                var env = Towertail.WinUI.App.Current.Environment;
                await new LongProcIgnore(env.ServerSettings, env.Nodes, env.Servers, env.Backend).IgnoreAsync(name, _vm.Node.Id);
            };
            Grid.SetColumn(ignore, 1);
            row.Children.Add(text);
            row.Children.Add(ignore);
            _long.Children.Add(row);
        }
    }

    private static string N(long v) => v.ToString("N0", CultureInfo.InvariantCulture);
}
