using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Towertail.WinUI.Design;
using Towertail.WinUI.State;
using Windows.System;

namespace Towertail.WinUI.FullView;

/// <summary>
/// The tree table of the Agents tab: flat rows with an indent for each depth.
/// A <c>TreeView</c> has no columns, so rows are a <see cref="ListView"/> of grids.
/// </summary>
public sealed class AgentTreeList : UserControl
{
    public static readonly double[] Widths = { 0, 150, 90, 64, 90 };
    private const double Indent = 16;

    private readonly ListView _list = new()
    {
        SelectionMode = ListViewSelectionMode.Single,
        IsItemClickEnabled = false,
        TabFocusNavigation = KeyboardNavigationMode.Once,
    };
    private readonly TextBlock _empty = WB.Text("", 12.5, false, WB.Muted);
    private readonly List<AgentRowView> _views = new();
    private bool _syncing;
    private string _emptyText = "";

    public event Action<AgentRowId>? Toggled;
    public event Action<AgentRowId>? Selected;
    /// <summary>Gets Up, Down, Right, Left, Enter and Space. True means handled (D22).</summary>
    public event Func<VirtualKey, bool>? KeyPressed;

    public AgentTreeList()
    {
        var head = Columns();
        string[] titles = { "NAME", "CPU", "MEMORY", "PROCS", "TIME" };
        for (var i = 0; i < titles.Length; i++)
        {
            var t = WB.Text(titles[i], 11, true, WB.Muted);
            t.CharacterSpacing = 80;
            t.HorizontalAlignment = i == 0 ? HorizontalAlignment.Left : HorizontalAlignment.Right;
            Grid.SetColumn(t, i);
            head.Children.Add(t);
        }
        head.Margin = new Thickness(14, 8, 14, 8);

        var style = new Style(typeof(ListViewItem));
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(0)));
        style.Setters.Add(new Setter(FrameworkElement.MinHeightProperty, 34d));
        style.Setters.Add(new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch));
        _list.ItemContainerStyle = style;
        _list.SelectionChanged += OnSelectionChanged;
        _list.AddHandler(UIElement.PreviewKeyDownEvent, new KeyEventHandler(OnKey), true);

        _empty.Margin = new Thickness(16);
        _empty.Visibility = Visibility.Collapsed;
        _empty.VerticalAlignment = VerticalAlignment.Top;

        var rule = new Border { Height = 1, Background = WB.Divider };
        var root = new Grid();
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        Grid.SetRow(rule, 1);
        Grid.SetRow(_list, 2);
        Grid.SetRow(_empty, 2);
        root.Children.Add(head);
        root.Children.Add(rule);
        root.Children.Add(_list);
        root.Children.Add(_empty);
        Content = root;
    }

    public static Grid Columns()
    {
        var g = new Grid { ColumnSpacing = 0 };
        foreach (var w in Widths)
            g.ColumnDefinitions.Add(new ColumnDefinition { Width = w == 0 ? new GridLength(1, GridUnitType.Star) : new GridLength(w) });
        return g;
    }

    /// <summary>True when the focus is on the list or on a row in it.</summary>
    public bool ContainsFocus()
    {
        if (XamlRoot is null) return false;
        var cur = FocusManager.GetFocusedElement(XamlRoot) as DependencyObject;
        while (cur is not null)
        {
            if (ReferenceEquals(cur, _list)) return true;
            cur = VisualTreeHelper.GetParent(cur);
        }
        return false;
    }

    public void Focus() => _list.Focus(FocusState.Programmatic);

    /// <summary>Text for an empty list, for example "No row matches".</summary>
    public string EmptyText
    {
        get => _emptyText;
        set => _emptyText = value;
    }

    public void SetRows(IReadOnlyList<AgentVisibleRow> rows, AgentRowId? selected, int? cores)
    {
        _empty.Text = _emptyText;
        _empty.Visibility = rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        var dark = WB.IsDark(this);
        var max = Math.Min(Math.Max(cores ?? 8, 1), 8) * 100.0;
        var same = rows.Count == _views.Count && rows.Select((r, i) => r.Id == _views[i].RowId).All(b => b);
        _syncing = true;
        try
        {
            if (same)
            {
                for (var i = 0; i < rows.Count; i++) _views[i].Update(rows[i], max, dark);
            }
            else
            {
                var offset = Scroller()?.VerticalOffset ?? 0;
                _views.Clear();
                _list.Items.Clear();
                foreach (var r in rows)
                {
                    var v = new AgentRowView();
                    v.Toggled += id => Toggled?.Invoke(id);
                    v.Update(r, max, dark);
                    _views.Add(v);
                    _list.Items.Add(v);
                }
                if (offset > 0) _list.DispatcherQueue.TryEnqueue(() => Scroller()?.ChangeView(null, offset, null, true));
            }
            var index = selected is AgentRowId s ? _views.FindIndex(v => v.RowId == s) : -1;
            if (_list.SelectedIndex != index) _list.SelectedIndex = index;
            if (index >= 0 && !same) _list.ScrollIntoView(_views[index]);
        }
        finally { _syncing = false; }
    }

    /// <summary>Scrolls to the row after the selection moved by key.</summary>
    public void Reveal(AgentRowId id)
    {
        var i = _views.FindIndex(v => v.RowId == id);
        if (i >= 0) _list.ScrollIntoView(_views[i]);
    }

    private ScrollViewer? Scroller()
    {
        DependencyObject? Find(DependencyObject d)
        {
            for (var i = 0; i < VisualTreeHelper.GetChildrenCount(d); i++)
            {
                var c = VisualTreeHelper.GetChild(d, i);
                if (c is ScrollViewer) return c;
                if (Find(c) is { } f) return f;
            }
            return null;
        }
        return Find(_list) as ScrollViewer;
    }

    private void OnSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncing || _list.SelectedItem is not AgentRowView v) return;
        Selected?.Invoke(v.RowId);
    }

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key is not (VirtualKey.Up or VirtualKey.Down or VirtualKey.Left or VirtualKey.Right or VirtualKey.Enter or VirtualKey.Space))
            return;
        if (KeyPressed?.Invoke(e.Key) == true) e.Handled = true;
    }
}

/// <summary>One row of the tree table.</summary>
internal sealed class AgentRowView : Grid
{
    private readonly Grid _name = new() { ColumnSpacing = 6 };
    private readonly Button _chevron = new()
    {
        Width = 18,
        Height = 18,
        Padding = new Thickness(0),
        MinHeight = 0,
        MinWidth = 0,
        BorderThickness = new Thickness(0),
        Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
        VerticalAlignment = VerticalAlignment.Center,
    };
    private readonly FontIcon _glyph = new() { Glyph = "", FontSize = 9, RenderTransformOrigin = new global::Windows.Foundation.Point(0.5, 0.5) };
    private readonly RotateTransform _rotate = new();
    private readonly TextBlock _title = new() { VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
    private readonly TextBlock _subtitle = WB.Text("", 12, false, WB.Faint);
    private readonly TextBlock _over = WB.Text("", 11, true);
    private readonly Border _barFill = new() { Height = 4, CornerRadius = new CornerRadius(2), HorizontalAlignment = HorizontalAlignment.Left };
    private readonly TextBlock _cpu = WB.Text("", 12.5, true, null, true);
    private readonly TextBlock _mem = WB.Text("", 12, true);
    private readonly TextBlock _procs = WB.Text("", 12, true);
    private readonly TextBlock _time = WB.Text("", 12, true);
    private readonly Border _indent = new();
    private AgentRowId _id;

    public AgentRowId RowId => _id;
    public event Action<AgentRowId>? Toggled;

    public AgentRowView()
    {
        foreach (var w in AgentTreeList.Widths)
            ColumnDefinitions.Add(new ColumnDefinition { Width = w == 0 ? new GridLength(1, GridUnitType.Star) : new GridLength(w) });
        Margin = new Thickness(0);
        Padding = new Thickness(14, 0, 14, 0);
        MinHeight = 34;

        _glyph.RenderTransform = _rotate;
        _chevron.Content = _glyph;
        _chevron.Click += (_, _) => Toggled?.Invoke(_id);

        _name.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _name.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _name.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _name.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _name.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        _subtitle.Margin = new Thickness(2, 0, 0, 0);
        _over.Margin = new Thickness(2, 0, 0, 0);
        Grid.SetColumn(_chevron, 1);
        Grid.SetColumn(_title, 2);
        Grid.SetColumn(_subtitle, 3);
        Grid.SetColumn(_over, 4);
        _name.Children.Add(_indent);
        _name.Children.Add(_chevron);
        _name.Children.Add(_title);
        _name.Children.Add(_subtitle);
        _name.Children.Add(_over);
        _name.HorizontalAlignment = HorizontalAlignment.Left;
        Children.Add(_name);

        var track = new Grid { Width = 42, Height = 4, VerticalAlignment = VerticalAlignment.Center };
        track.Children.Add(new Border { CornerRadius = new CornerRadius(2), Background = new SolidColorBrush(Windows.UI.Color.FromArgb(0x30, 0x80, 0x80, 0x80)) });
        track.Children.Add(_barFill);
        _cpu.MinWidth = 52;
        _cpu.TextAlignment = TextAlignment.Right;
        var cpu = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        cpu.Children.Add(track);
        cpu.Children.Add(_cpu);
        Place(cpu, 1);
        Place(_mem, 2);
        Place(_procs, 3);
        Place(_time, 4);
        DoubleTapped += (_, e) =>
        {
            if (!_chevron.IsHitTestVisible) return;
            Toggled?.Invoke(_id);
            e.Handled = true;
        };
    }

    private void Place(FrameworkElement e, int col)
    {
        e.HorizontalAlignment = HorizontalAlignment.Right;
        SetColumn(e, col);
        Children.Add(e);
    }

    public void Update(AgentVisibleRow row, double maxCpu, bool dark)
    {
        var n = row.Node;
        _id = n.Id;
        var strong = n.Kind is AgentRowKind.Driver or AgentRowKind.Session;
        var over = n.Over is not null;
        var red = WB.Brush(WB.Critical(dark));

        _indent.Width = row.Depth * 16;
        var hasKids = n.Children.Count > 0;
        _chevron.IsHitTestVisible = hasKids;
        _chevron.Opacity = hasKids ? 1 : 0;
        _glyph.Foreground = WB.Faint;
        _rotate.Angle = row.IsOpen ? 90 : 0;

        _title.Text = n.Title;
        _title.FontFamily = n.Kind == AgentRowKind.Process ? WB.Mono : new FontFamily("Segoe UI Variable");
        _title.FontSize = n.Kind == AgentRowKind.Process ? 12 : 13;
        _title.FontWeight = n.Kind switch
        {
            AgentRowKind.Driver => Microsoft.UI.Text.FontWeights.SemiBold,
            AgentRowKind.Session => Microsoft.UI.Text.FontWeights.Medium,
            _ => Microsoft.UI.Text.FontWeights.Normal,
        };
        _title.Foreground = n.Kind == AgentRowKind.Idle ? WB.Muted : WB.Fg;
        _subtitle.Text = n.Subtitle;

        if (n.Over is { } o)
        {
            _over.Text = "over limit" + (o.Since is DateTime s ? " · " + ShortDuration.Long(DateTime.UtcNow - s) : "");
            _over.Foreground = red;
            _over.Visibility = Visibility.Visible;
        }
        else _over.Visibility = Visibility.Collapsed;

        _barFill.Width = 42 * Math.Clamp(n.Cpu / maxCpu, 0, 1);
        _barFill.Background = over ? red : WB.Faint;
        _cpu.Text = AgentText.Cpu(n.Cpu);
        _cpu.Foreground = over ? red : WB.Fg;
        var tone = strong ? WB.Fg : WB.Muted;
        _mem.Text = StringFormatters.Bytes(n.Rss);
        _mem.Foreground = tone;
        _procs.Text = n.Procs.ToString();
        _procs.Foreground = tone;
        _time.Text = n.Kind == AgentRowKind.Idle || n.Started is not DateTime t ? "" : ShortDuration.Long(DateTime.UtcNow - t);
        _time.Foreground = tone;
    }
}
