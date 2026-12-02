using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Towertail.WinUI.Design;
using Towertail.WinUI.State;

namespace Towertail.WinUI.FullView;

/// <summary>The panel on the right of the Agents tab: the context of the selected row.</summary>
public sealed class AgentContextPanel : UserControl
{
    private const int GraceSeconds = 5;

    private readonly ScrollViewer _scroll = new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private AgentTree? _tree;
    private AgentsModel? _model;
    private bool _canStop;
    private bool _dark;

    /// <summary>The user confirmed the stop. The tab runs it.</summary>
    public event Action<AgentRowId>? StopConfirmed;
    /// <summary>A path link or the "Heaviest" link. The tab selects the row and opens its parents.</summary>
    public event Action<AgentRowId>? Navigate;
    /// <summary>The text for the clipboard, and the toast text.</summary>
    public event Action<string, string>? CopyText;

    /// <summary>True on a Windows host. The confirm text names taskkill (D23).</summary>
    public bool HostIsWindows { get; set; }

    /// <summary>False for a past sample: it has no detail and no stop.</summary>
    public bool Live { get; set; } = true;

    public AgentContextPanel()
    {
        Content = new Border
        {
            Child = _scroll,
            Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x10, 0x80, 0x80, 0x80)),
        };
        Width = 340;
    }

    public void Show(AgentNode? node, AgentTree tree, AgentsModel model, bool canStop)
    {
        _tree = tree;
        _model = model;
        _canStop = canStop && Live;
        _dark = WB.IsDark(this);
        var offset = _scroll.VerticalOffset;
        var body = new StackPanel { Spacing = 16, Padding = new Thickness(16) };
        if (model.Selected is null) body.Children.Add(Hint("Select a row to see its context."));
        else if (node is null) body.Children.Add(Hint("This row is not in the data now."));
        else
            switch (node.Kind)
            {
                case AgentRowKind.Driver: Driver(body, node); break;
                case AgentRowKind.Session: Session(body, node); break;
                case AgentRowKind.Process: Process(body, node); break;
                default: Idle(body, node); break;
            }
        _scroll.Content = body;
        if (offset > 0) _scroll.DispatcherQueue.TryEnqueue(() => _scroll.ChangeView(null, offset, null, true));
    }

    private static TextBlock Hint(string text)
    {
        var t = WB.Text(text, 12.5, false, WB.Muted);
        t.TextWrapping = TextWrapping.Wrap;
        return t;
    }

    private static TextBlock Label(string text)
    {
        var t = WB.Text(text.ToUpperInvariant(), 11, true, WB.Muted);
        t.CharacterSpacing = 80;
        return t;
    }

    // Driver

    private void Driver(StackPanel body, AgentNode n)
    {
        body.Children.Add(Head("Driver", n.Title, n.Driver?.ShortLabel));
        if (n.Driver is { } d)
        {
            var fields = d.Fields.Select(f => new Field(f.Name, f.Value)).ToList();
            if (d.Pid is int p) fields.Add(new Field("PID", p.ToString()));
            if (fields.Count > 0) body.Children.Add(Dl(fields));
        }
        else body.Children.Add(Hint("No driver found. The agent may run detached."));
        body.Children.Add(Block("Usage", Dl(new Field[]
        {
            new("Sessions", n.Sessions.ToString()), new("CPU", AgentText.Cpu(n.Cpu)),
            new("Memory", StringFormatters.Bytes(n.Rss)), new("Processes", n.Procs.ToString()),
        })));
    }

    // Session

    private void Session(StackPanel body, AgentNode n)
    {
        var info = n.Item?.Session ?? n.IdleItem?.Session;
        var kind = n.Item?.Kind ?? n.IdleItem?.Kind ?? "";
        var headless = n.Item?.Headless ?? n.IdleItem?.Headless;
        var sub = new[]
        {
            string.Join(" ", new[] { AgentNames.Agent(kind), info?.Version }.Where(p => !string.IsNullOrEmpty(p))),
            headless is bool h ? (h ? "headless" : "interactive") : "",
            info?.Status ?? "",
        }.Where(p => p.Length > 0);
        var parent = _tree!.ParentOf(n.Id) is AgentRowId pid ? _tree.Find(pid) : null;
        body.Children.Add(Head(n.IsSubAgent ? "Sub-agent session" : "Agent session", n.Title, string.Join(" · ", sub)));

        if (n.Over is { } over)
        {
            var red = WB.Brush(WB.Critical(_dark));
            var t = WB.Text("Over limit" + (over.Since is DateTime s ? $" for {ShortDuration.Long(DateTime.UtcNow - s)}" : "") + $". Rule: {Rule(over)}.", 12, false, red);
            t.TextWrapping = TextWrapping.Wrap;
            body.Children.Add(new Border
            {
                Child = t,
                Padding = new Thickness(10, 8, 10, 8),
                CornerRadius = new CornerRadius(8),
                BorderThickness = new Thickness(1),
                BorderBrush = red,
            });
        }

        var usage = new StackPanel { Spacing = 6 };
        var fields = new List<Field>
        {
            new("CPU", $"{AgentText.Cpu(n.Cpu)} ({n.Cpu / 100:0.00} cores)"),
            new("Memory", StringFormatters.Bytes(n.Rss)),
            new("Processes", n.Procs.ToString()),
        };
        if (n.Heaviest is { } hv) fields.Add(new Field("Heaviest", $"{hv.Title} · {AgentText.Cpu(hv.OwnCpu)}", Link: hv.Id));
        else if (n.Item?.Top is { } top) fields.Add(new Field("Heaviest", $"{top.Name} · {AgentText.Cpu(top.CpuPct)}"));
        usage.Children.Add(Dl(fields));
        if (DetailNote(n) is { } note) usage.Children.Add(note);
        body.Children.Add(Block("Usage · with all children", usage));

        var agent = new List<Field>
        {
            new("Session ID", info?.Id ?? "—", Mono: true, Copy: info?.Id),
            new("Model", info?.Model ?? "—"),
            new("PID", n.Pid?.ToString() ?? "—", Mono: true),
            new("Started", n.Started is DateTime st ? ShortDuration.Long(DateTime.UtcNow - st) + " ago" : "—"),
            new("Folder", n.Item?.Cwd ?? "—", Mono: true),
        };
        if (n.IsSubAgent)
        {
            var pp = (n.Item?.ParentPid ?? n.IdleItem?.ParentPid)?.ToString();
            agent.Add(new Field("Parent", parent?.Kind == AgentRowKind.Session ? parent.Title : pp is null ? "—" : $"pid {pp}"));
        }
        body.Children.Add(Block("Agent", Dl(agent)));

        if (n.Item?.Drivers is { Count: > 0 } drivers) body.Children.Add(Block("Driver · outer to inner", Stack(drivers)));
        else if (n.IdleItem?.Driver is string d) body.Children.Add(Block("Driver", Dl(new Field[] { new("Kind", AgentNames.Driver(d)) })));

        body.Children.Add(Block("Path", Crumbs(n)));
        body.Children.Add(Actions(n));
    }

    private UIElement? DetailNote(AgentNode n)
    {
        var key = n.Item?.Key ?? n.IdleItem?.Key;
        if (key is not AgentKey k) return null;
        var state = _model!.Details.GetValueOrDefault(k);
        string? text = state switch
        {
            AgentDetailState.Failed f => "The full process tree is not available: " + f.Message,
            AgentDetailState.Loading when _canStop => "Reading the full process tree…",
            _ => null,
        };
        if (text is null) return null;
        var t = WB.Text(text, 11.5, false, WB.Muted);
        t.TextWrapping = TextWrapping.Wrap;
        return t;
    }

    // Process

    private void Process(StackPanel body, AgentNode n)
    {
        var p = n.Proc;
        var kids = n.Children.Count > 0;
        var usage = new List<Field>
        {
            new("CPU", AgentText.Cpu(n.OwnCpu) + " own" + (kids ? $" · {AgentText.Cpu(n.Cpu)} with children" : "")),
            new("Memory", StringFormatters.Bytes(n.OwnRss) + " own" + (kids ? $" · {StringFormatters.Bytes(n.Rss)} with children" : "")),
        };
        if (p?.Threads is int th) usage.Add(new Field("Threads", th.ToString()));
        if (p?.Cwd is string cwd) usage.Add(new Field("Folder", cwd, Mono: true));
        var sub = string.Join(" · ", new[]
        {
            $"pid {n.Pid ?? 0}", p?.User, n.Started is DateTime t ? $"started {ShortDuration.Long(DateTime.UtcNow - t)} ago" : null,
        }.Where(s => !string.IsNullOrEmpty(s)));
        body.Children.Add(Head("Process", n.Title, sub, mono: true));
        if (!string.IsNullOrEmpty(p?.Cmd))
        {
            var cmd = WB.Text(p!.Cmd!, 11.5, true);
            cmd.TextWrapping = TextWrapping.Wrap;
            cmd.IsTextSelectionEnabled = true;
            body.Children.Add(WB.Card(cmd, 8, new Thickness(10, 8, 10, 8)));
        }
        body.Children.Add(Block("Usage", Dl(usage)));
        body.Children.Add(Block("Path", Crumbs(n)));
        body.Children.Add(Actions(n));
    }

    // Idle

    private void Idle(StackPanel body, AgentNode n)
    {
        body.Children.Add(Head("Idle sessions", n.Title, "Sessions under 5% CPU and 500 MB. Open the row to see them."));
        body.Children.Add(Dl(new Field[] { new("CPU", AgentText.Cpu(n.Cpu)), new("Memory", StringFormatters.Bytes(n.Rss)) }));
    }

    // Stop

    private UIElement Actions(AgentNode n)
    {
        var model = _model!;
        var panel = new StackPanel { Spacing = 8 };
        var count = AgentsModel.StopCount(n);
        if (_canStop && count is int c && model.ConfirmStop == n.Id)
            panel.Children.Add(Confirm(n, c));
        else
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            if (n.Kind is AgentRowKind.Session or AgentRowKind.Process)
            {
                var stop = PanelButton(StopLabel(n, count), danger: true);
                stop.IsEnabled = _canStop && count is not null && !model.Stopping;
                stop.Click += (_, _) => model.ConfirmStop = n.Id;
                row.Children.Add(stop);
            }
            var copy = PanelButton("Copy trace");
            copy.Click += (_, _) => CopyText?.Invoke(model.TraceFor(n.Id, _tree!), "Copied the trace");
            row.Children.Add(copy);
            panel.Children.Add(row);
        }
        if (model.StopFailed && model.StopResult is { } r && model.Selected == n.Id)
        {
            var t = WB.Text(r, 12, false, WB.Brush(WB.Critical(_dark)));
            t.TextWrapping = TextWrapping.Wrap;
            panel.Children.Add(t);
        }
        return panel;
    }

    private static string StopLabel(AgentNode n, int? count)
    {
        var kids = Math.Max(0, (count ?? 1) - 1);
        var baseText = n.Kind == AgentRowKind.Session ? "Stop session" : $"Stop {n.Title}";
        return baseText + (kids > 0 ? $" and {kids} {(kids == 1 ? "child" : "children")}" : "");
    }

    private UIElement Confirm(AgentNode n, int count)
    {
        var what = $"{count} {(count == 1 ? "process" : "processes")}";
        var text = HostIsWindows
            ? $"Stop {what} with taskkill /T. Force them after {GraceSeconds} s."
            : $"Send SIGTERM to {what}, deepest first. SIGKILL after {GraceSeconds} s.";
        var t = WB.Text(text, 12, false, WB.Muted);
        t.TextWrapping = TextWrapping.Wrap;
        var go = PanelButton($"Stop {what}", danger: true, solid: true);
        go.IsEnabled = !_model!.Stopping;
        go.Click += (_, _) => StopConfirmed?.Invoke(n.Id);
        var cancel = PanelButton("Cancel");
        cancel.IsEnabled = !_model.Stopping;
        cancel.Click += (_, _) => _model!.ConfirmStop = null;
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        row.Children.Add(go);
        row.Children.Add(cancel);
        var box = new StackPanel { Spacing = 8 };
        box.Children.Add(t);
        if (AgentsModel.StopTarget(n.Id, _tree!) is { } target && _model.StopPreview(target) is { Length: > 0 } preview)
        {
            var cmd = WB.Text(preview, 10.5, true, WB.Faint);
            cmd.TextWrapping = TextWrapping.Wrap;
            cmd.IsTextSelectionEnabled = true;
            box.Children.Add(cmd);
        }
        box.Children.Add(row);
        return WB.Card(box, 8, new Thickness(10));
    }

    private Button PanelButton(string text, bool danger = false, bool solid = false)
    {
        var red = WB.Brush(WB.Critical(_dark));
        var label = WB.Text(text, 12, false, solid ? WB.Brush(Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF)) : danger ? red : null);
        return new Button
        {
            Content = label,
            Padding = new Thickness(10, 4, 10, 4),
            MinHeight = 0,
            CornerRadius = new CornerRadius(7),
            BorderBrush = danger ? red : WB.Stroke,
            BorderThickness = new Thickness(1),
            Background = solid ? red : WB.Surface,
        };
    }

    // Parts

    private sealed record Field(string Label, string Value, bool Mono = false, string? Copy = null, AgentRowId? Link = null);

    private static UIElement Head(string kind, string title, string? sub, bool mono = false)
    {
        var s = new StackPanel { Spacing = 4 };
        s.Children.Add(Label(kind));
        var t = WB.Text(title, mono ? 14 : 15, mono, null, true);
        t.TextWrapping = TextWrapping.Wrap;
        t.IsTextSelectionEnabled = true;
        s.Children.Add(t);
        if (!string.IsNullOrEmpty(sub))
        {
            var u = WB.Text(sub, 12, false, WB.Muted);
            u.TextWrapping = TextWrapping.Wrap;
            s.Children.Add(u);
        }
        return s;
    }

    private static UIElement Block(string title, UIElement content)
    {
        var s = new StackPanel { Spacing = 6 };
        s.Children.Add(Label(title));
        s.Children.Add(content);
        return s;
    }

    private UIElement Dl(IReadOnlyList<Field> fields)
    {
        var g = new Grid { ColumnSpacing = 12, RowSpacing = 4 };
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (var i = 0; i < fields.Count; i++)
        {
            var f = fields[i];
            g.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var l = WB.Text(f.Label, 11, true, WB.Faint);
            l.VerticalAlignment = VerticalAlignment.Top;
            l.Margin = new Thickness(0, 2, 0, 0);
            Grid.SetRow(l, i);
            g.Children.Add(l);

            var value = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            FrameworkElement v;
            if (f.Link is AgentRowId link)
            {
                var b = new HyperlinkButton { Content = f.Value, Padding = new Thickness(0), FontSize = 12 };
                b.Click += (_, _) => Navigate?.Invoke(link);
                v = b;
            }
            else
            {
                var t = WB.Text(f.Value, f.Mono ? 11.5 : 12, f.Mono);
                t.TextWrapping = TextWrapping.Wrap;
                t.IsTextSelectionEnabled = true;
                v = t;
            }
            value.Children.Add(v);
            if (f.Copy is string copy)
            {
                var b = new HyperlinkButton { Content = "copy", Padding = new Thickness(0), FontSize = 11, FontFamily = WB.Mono };
                b.Click += (_, _) => CopyText?.Invoke(copy, "Copied the session ID");
                value.Children.Add(b);
            }
            Grid.SetRow(value, i);
            Grid.SetColumn(value, 1);
            g.Children.Add(value);
        }
        return g;
    }

    private UIElement Stack(IReadOnlyList<AgentDriver> drivers)
    {
        var s = new StackPanel { Spacing = 10, Margin = new Thickness(10, 0, 0, 0) };
        foreach (var d in drivers)
        {
            var primary = d.Primary == true;
            var item = new StackPanel { Spacing = 3 };
            var head = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            head.Children.Add(WB.Text(d.DisplayName + (d.Pid is int p ? $" · pid {p}" : ""), 12, true, null, true));
            if (primary)
            {
                var tag = WB.Text("PRIMARY", 10, true, WB.Faint);
                tag.CharacterSpacing = 80;
                head.Children.Add(tag);
            }
            item.Children.Add(head);
            if (d.Fields.Count > 0) item.Children.Add(Dl(d.Fields.Select(f => new Field(f.Name, f.Value)).ToList()));
            s.Children.Add(item);
        }
        return new Border
        {
            Child = s,
            BorderThickness = new Thickness(1, 0, 0, 0),
            BorderBrush = WB.Stroke,
        };
    }

    private UIElement Crumbs(AgentNode n)
    {
        var path = _tree!.PathTo(n.Id);
        var t = new TextBlock { TextWrapping = TextWrapping.Wrap, FontFamily = WB.Mono, FontSize = 11.5, Foreground = WB.Muted };
        foreach (var (p, i) in path.Select((p, i) => (p, i)))
        {
            if (p.Id == n.Id)
            {
                t.Inlines.Add(new Run { Text = Crumb(p) });
                continue;
            }
            var link = new Hyperlink();
            link.Inlines.Add(new Run { Text = Crumb(p) });
            var id = p.Id;
            link.Click += (_, _) => Navigate?.Invoke(id);
            t.Inlines.Add(link);
            t.Inlines.Add(new Run { Text = " › ", Foreground = WB.Faint });
        }
        return t;
    }

    private static string Crumb(AgentNode n) => n.Kind switch
    {
        AgentRowKind.Driver => n.Title,
        AgentRowKind.Session => (n.IsSubAgent ? "sub-agent " : "") + AgentNames.Agent(n.Item?.Kind ?? n.IdleItem?.Kind ?? "") + $" {n.Pid ?? 0}",
        AgentRowKind.Process => $"{n.Title} {n.Pid ?? 0}",
        _ => n.Title,
    };

    private static string Rule(AgentOver o) => o.Limit switch
    {
        "sessionCpu" => "session CPU",
        "sessionHost" => "session share of the host CPU",
        "sessionMem" => "session memory",
        "totalCpu" => "CPU of all AI sessions",
        _ => o.Limit,
    };
}
