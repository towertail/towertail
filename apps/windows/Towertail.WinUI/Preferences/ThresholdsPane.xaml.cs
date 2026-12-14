using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Towertail.WinUI.Backend;
using Towertail.WinUI.Bootstrap;
using Towertail.WinUI.State;

namespace Towertail.WinUI.Preferences;

public sealed partial class ThresholdsPane : UserControl
{
    private readonly AppEnvironment _env;
    private readonly (ToggleButton Box, AlertSignal Signal)[] _mutes;
    private readonly List<HealthLimitRow> _limitRows = new();

    private sealed record AiLimitRow(AiSessionLimitKind Kind, CheckBox On, NumberBox Pct, NumberBox Minutes, ComboBox Level);

    private readonly List<AiLimitRow> _aiRows = new();
    private readonly ToggleSwitch _aiDetect = new() { Header = "Detect", OnContent = "On", OffContent = "Off" };
    private readonly ComboBox _aiNotify = new() { Width = 170 };

    private sealed record HealthLimitRow(
        double Scale,
        Func<HealthLimits, ThresholdPair> Get, Func<HealthLimits, ThresholdPair, HealthLimits> Set,
        NumberBox Warn, NumberBox Critical);

    public ThresholdsPane(AppEnvironment env)
    {
        _env = env;
        InitializeComponent();
        _mutes = new (ToggleButton, AlertSignal)[]
        {
            (CpuMute, AlertSignal.Cpu), (MemMute, AlertSignal.Mem), (DiskMute, AlertSignal.Disk),
            (ProcsMute, AlertSignal.Procs), (ZombiesMute, AlertSignal.Zombies),
            (PidsMute, AlertSignal.Pids), (FilesMute, AlertSignal.Files), (InodesMute, AlertSignal.Inodes),
            (MemPressureMute, AlertSignal.MemPressure), (IoPressureMute, AlertSignal.IoPressure),
            (DockerVolumesMute, AlertSignal.DockerVolumes), (DockerSpaceMute, AlertSignal.DockerSpace),
            (NetworkMountsMute, AlertSignal.NetworkMounts), (CollectorTimeoutsMute, AlertSignal.CollectorTimeouts),
            (SampleTimeMute, AlertSignal.SampleTime),
            (NfsMountsMute, AlertSignal.NfsMounts), (NfsResetsMute, AlertSignal.NfsResets),
            (KernelPanicsMute, AlertSignal.KernelPanics),
        };
        AddLimitRow("PID use", "\uE9F5", 100, l => l.Pids, (l, p) => l with { Pids = p });
        AddLimitRow("Open files", "\uE8A5", 100, l => l.Files, (l, p) => l with { Files = p });
        AddLimitRow("Inodes", "\uEDA2", 100, l => l.Inodes, (l, p) => l with { Inodes = p });
        AddLimitRow("Memory pressure · Linux", "\uEEA0", 1, l => l.MemPressure, (l, p) => l with { MemPressure = p });
        AddLimitRow("Memory pressure · macOS", "\uEEA0", 1, l => l.MacMemPressure, (l, p) => l with { MacMemPressure = p });
        AddLimitRow("I/O pressure", "\uE950", 1, l => l.IoPressure, (l, p) => l with { IoPressure = p });
        AddScoreRow(ThresholdMetric.DockerVolumes, "\uE7B8", l => l.DockerVolumes, (l, p) => l with { DockerVolumes = p });
        AddScoreRow(ThresholdMetric.DockerSpace, "\uE74D", l => l.DockerSpace, (l, p) => l with { DockerSpace = p });
        AddScoreRow(ThresholdMetric.NetworkMounts, "\uE968", l => l.NetworkMounts, (l, p) => l with { NetworkMounts = p });
        AddScoreRow(ThresholdMetric.CollectorTimeouts, "\uE916", l => l.CollectorTimeouts, (l, p) => l with { CollectorTimeouts = p });
        AddScoreRow(ThresholdMetric.SampleTime, "\uE823", l => l.SampleTime, (l, p) => l with { SampleTime = p });
        AddScoreRow(ThresholdMetric.NfsMounts, "\uE968", l => l.NfsMounts, (l, p) => l with { NfsMounts = p });
        AddScoreRow(ThresholdMetric.NfsResets, "\uE968", l => l.NfsResets, (l, p) => l with { NfsResets = p });
        AddScoreRow(ThresholdMetric.KernelPanics, "\uE7BA", l => l.KernelPanics, (l, p) => l with { KernelPanics = p });
        BuildAiRows();
        var remote = env.Backend is RemoteBackend;
        foreach (var (box, signal) in _mutes)
        {
            box.IsChecked = env.ServerSettings.MutedSignals.Contains(signal);
            box.IsEnabled = !remote;
            if (box is not CheckBox) UpdateBell(box);
        }
        if (remote) MuteNote.Text = "Mute: Not supported by this server.";
        Show(env.ServerSettings.Thresholds, env.ServerSettings.Alerts);
        ShowAi(env.ServerSettings.AiSessions);
        BuildOrgSummary();
        Action rebuild = () => DispatcherQueue.TryEnqueue(BuildOrgSummary);
        env.Cloud.RulesChanged += rebuild;
        Unloaded += (_, _) => env.Cloud.RulesChanged -= rebuild;
    }

    /// <summary>The org rules of the cloud, read only. The web edits them.</summary>
    private void BuildOrgSummary()
    {
        OrgSummary.Children.Clear();
        if (_env.Cloud.Rules?.Org is not { } org)
        {
            OrgSummary.Visibility = Visibility.Collapsed;
            return;
        }
        OrgSummary.Visibility = Visibility.Visible;
        OrgSummary.Children.Add(new TextBlock
        {
            Text = "Org rules in the cloud",
            Style = (Style)Application.Current.Resources["SettingsSectionHeaderTextBlockStyle"],
            Margin = new Thickness(1, 0, 0, 6),
        });
        var rows = new StackPanel { Spacing = 8 };
        foreach (var m in ThresholdMetrics.Usage)
        {
            var rule = org.Alerts.For(m == ThresholdMetric.Cpu ? AlertMetric.Cpu : m == ThresholdMetric.Mem ? AlertMetric.Mem : AlertMetric.Disk);
            rows.Children.Add(SummaryRow(m.Title(), $"{AlertText.Pair(m, org.Thresholds.Get(m))} · after {AlertText.Sustain(rule.SustainSeconds).ToLowerInvariant()}"));
        }
        var lp = org.LongProc;
        rows.Children.Add(SummaryRow("Long-running", lp.Enabled ? $"{(int)lp.CpuPct}% for {AlertText.Sustain(lp.SustainSeconds)}" : "Off"));
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Margin = new Thickness(0, 4, 0, 0) };
        var web = new HyperlinkButton { Content = "Edit on the web", Padding = new Thickness(0) };
        web.Click += async (_, _) =>
        {
            try { await Windows.System.Launcher.LaunchUriAsync(await _env.Cloud.Account.OpenDashboardUriAsync("settings")); }
            catch { }
        };
        actions.Children.Add(web);
        if (_env.RulesMove.CanMove)
        {
            var move = new HyperlinkButton { Content = "Move rules to cloud…", Padding = new Thickness(0) };
            move.Click += async (_, _) => await _env.RulesMove.OpenAsync();
            actions.Children.Add(move);
        }
        rows.Children.Add(actions);
        OrgSummary.Children.Add(new Border { Style = (Style)Resources["SettingsRowBorder"], Padding = new Thickness(16, 12, 16, 12), Child = rows });
        OrgSummary.Children.Add(new TextBlock
        {
            Text = "A Cloud host uses these values until it has its own value for a metric.",
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
            Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
            Margin = new Thickness(1, 6, 0, 0),
        });
    }

    private static Grid SummaryRow(string name, string value)
    {
        var grid = new Grid { ColumnSpacing = 16 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(150) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.Children.Add(new TextBlock { Text = name });
        grid.Children.Add(Placed(new TextBlock { Text = value, Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] }, 1));
        return grid;
    }

    private void AddScoreRow(ThresholdMetric m, string glyph,
        Func<HealthLimits, ThresholdPair> get, Func<HealthLimits, ThresholdPair, HealthLimits> set)
        => AddLimitRow(m.Title(), glyph, m.Scale(), get, set, m.Unit(), ScoreLimitRows, m.InputMax());

    private void AddLimitRow(string title, string glyph, double scale,
        Func<HealthLimits, ThresholdPair> get, Func<HealthLimits, ThresholdPair, HealthLimits> set,
        string unit = "%", StackPanel? panel = null, double? max = null)
    {
        var style = (Style)Resources["ThresholdNumberBox"];
        var caption = (Style)Application.Current.Resources["CaptionTextBlockStyle"];
        var secondary = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"];
        var warn = new NumberBox { Style = style, Width = 130 };
        var critical = new NumberBox { Style = style, Width = 130 };
        if (max is double top) warn.Maximum = critical.Maximum = top;

        var grid = new Grid { Style = (Style)Resources["SettingsRowGrid"], ColumnSpacing = 16 };
        foreach (var w in new[] { GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto, GridLength.Auto, new GridLength(36) })
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = w });
        grid.Children.Add(new FontIcon { Glyph = glyph, FontSize = 18, VerticalAlignment = VerticalAlignment.Center });
        grid.Children.Add(Placed(new TextBlock
        {
            Text = title, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis,
            Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"],
        }, 1));
        var suffix = unit.Length == 0 ? "" : " " + unit;
        grid.Children.Add(Placed(LabeledBox("Warn" + suffix, warn, caption, secondary, 0), 2));
        grid.Children.Add(Placed(LabeledBox("Critical" + suffix, critical, caption, secondary, 16), 3));

        (panel ?? HealthLimitRows).Children.Add(new Border { Style = (Style)Resources["SettingsRowBorder"], Child = grid });
        _limitRows.Add(new HealthLimitRow(scale, get, set, warn, critical));
    }

    private void BuildAiRows()
    {
        var caption = (Style)Application.Current.Resources["CaptionTextBlockStyle"];
        var secondary = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"];
        var number = (Style)Resources["ThresholdNumberBox"];
        _aiDetect.Toggled += (_, _) => AiEnabled(_aiDetect.IsOn);
        AiRows.Children.Add(new Border { Style = (Style)Resources["SettingsRowBorder"], Padding = new Thickness(16, 8, 16, 8), Child = _aiDetect });
        foreach (var (kind, title, unit, max) in new (AiSessionLimitKind, string, string, double)[]
        {
            (AiSessionLimitKind.SessionCpu, "Session CPU", "% of one core", AiSessionLimit.MaxPct),
            (AiSessionLimitKind.SessionHostShare, "Session CPU of host", "% of host", 100),
            (AiSessionLimitKind.SessionMemory, "Session memory", "% of host", 100),
            (AiSessionLimitKind.AllAi, "All AI sessions", "% of host CPU", 100),
        })
        {
            var on = new CheckBox { Content = title, MinWidth = 0, VerticalAlignment = VerticalAlignment.Center };
            var pct = new NumberBox { Style = number, Width = 110, Minimum = AiSessionLimit.MinPct, Maximum = max };
            var minutes = new NumberBox { Style = number, Width = 110, Minimum = AiSessionLimit.MinSustainSeconds / 60, Maximum = AiSessionLimit.MaxSustainSeconds / 60, SmallChange = 1, LargeChange = 5 };
            var level = new ComboBox { Width = 110, ItemsSource = new[] { "Warn", "Critical" }, VerticalAlignment = VerticalAlignment.Center };
            var grid = new Grid { Style = (Style)Resources["SettingsRowGrid"], ColumnSpacing = 12 };
            foreach (var w in new[] { new GridLength(1, GridUnitType.Star), GridLength.Auto, GridLength.Auto, GridLength.Auto })
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = w });
            grid.Children.Add(on);
            grid.Children.Add(Placed(LabeledBox(unit, pct, caption, secondary, 0), 1));
            grid.Children.Add(Placed(LabeledBox("for min", minutes, caption, secondary, 0), 2));
            grid.Children.Add(Placed(level, 3));
            AiRows.Children.Add(new Border { Style = (Style)Resources["SettingsRowBorder"], Child = grid });
            _aiRows.Add(new AiLimitRow(kind, on, pct, minutes, level));
        }
        _aiNotify.ItemsSource = new[] { AlertNotify.All, AlertNotify.Critical, AlertNotify.Off }.Select(AlertText.Notify).ToList();
        var notify = new Grid { Style = (Style)Resources["SettingsRowGrid"], ColumnSpacing = 12 };
        notify.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        notify.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        notify.Children.Add(new TextBlock { Text = "Notify", VerticalAlignment = VerticalAlignment.Center, Style = (Style)Application.Current.Resources["BodyStrongTextBlockStyle"] });
        notify.Children.Add(Placed(_aiNotify, 1));
        AiRows.Children.Add(new Border { Style = (Style)Resources["SettingsRowBorder"], Child = notify });
    }

    private static readonly AlertNotify[] NotifyOrder = [AlertNotify.All, AlertNotify.Critical, AlertNotify.Off];

    private void AiEnabled(bool on)
    {
        foreach (var r in _aiRows)
        {
            r.On.IsEnabled = r.Pct.IsEnabled = r.Minutes.IsEnabled = r.Level.IsEnabled = on;
        }
        _aiNotify.IsEnabled = on;
    }

    private void ShowAi(AiSessionRule rule)
    {
        _aiDetect.IsOn = rule.Enabled;
        foreach (var r in _aiRows)
        {
            var l = rule.Limit(r.Kind);
            r.On.IsChecked = l.Enabled;
            r.Pct.Value = l.Pct;
            r.Minutes.Value = l.SustainSeconds / 60;
            r.Level.SelectedIndex = l.Critical ? 1 : 0;
        }
        _aiNotify.SelectedIndex = Array.IndexOf(NotifyOrder, rule.Notify);
        AiEnabled(rule.Enabled);
    }

    private AiSessionRule ReadAi()
    {
        var current = _env.ServerSettings.AiSessions;
        var rule = current with
        {
            Enabled = _aiDetect.IsOn,
            Notify = _aiNotify.SelectedIndex is >= 0 and var i ? NotifyOrder[i] : current.Notify,
        };
        foreach (var r in _aiRows)
        {
            var old = rule.Limit(r.Kind);
            rule = rule.With(r.Kind, new AiSessionLimit(
                r.On.IsChecked == true,
                double.IsNaN(r.Pct.Value) ? old.Pct : r.Pct.Value,
                double.IsNaN(r.Minutes.Value) ? old.SustainSeconds : (int)Math.Round(r.Minutes.Value) * 60,
                r.Level.SelectedIndex == 1));
        }
        return rule;
    }

    private static StackPanel LabeledBox(string label, NumberBox box, Style caption, Brush secondary, double left)
    {
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal, Spacing = 8,
            VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(left, 0, 0, 0),
        };
        panel.Children.Add(new TextBlock { Text = label, VerticalAlignment = VerticalAlignment.Center, Style = caption, Foreground = secondary });
        panel.Children.Add(box);
        return panel;
    }

    private static T Placed<T>(T element, int column) where T : FrameworkElement
    {
        Grid.SetColumn(element, column);
        return element;
    }

    private void OnMuteToggled(object sender, RoutedEventArgs e)
    {
        if (sender is ToggleButton b and not CheckBox) UpdateBell(b);
    }

    private static void UpdateBell(ToggleButton b)
    {
        var muted = b.IsChecked == true;
        b.Content = new FontIcon { Glyph = muted ? "\uE7ED" : "\uEA8F", FontSize = 16 };
        ToolTipService.SetToolTip(b, muted ? "Muted on all servers. Click to unmute." : "Mute notifications on all servers");
    }

    private MutedSignals SelectedMutes()
        => new(_mutes.Where(m => m.Box.IsChecked == true).Select(m => m.Signal));

    private void Show(MetricThresholds t, AlertRules alerts)
    {
        CpuWarnBox.Value  = ToPct(t.CpuWarn);     CpuCritBox.Value  = ToPct(t.CpuCritical);
        MemWarnBox.Value  = ToPct(t.MemWarn);     MemCritBox.Value  = ToPct(t.MemCritical);
        DiskWarnBox.Value = ToPct(t.DiskWarn);    DiskCritBox.Value = ToPct(t.DiskCritical);
        ProcsWarnBox.Value   = t.ProcsWarn;   ProcsCritBox.Value   = t.ProcsCritical;
        ZombiesWarnBox.Value = t.ZombiesWarn; ZombiesCritBox.Value = t.ZombiesCritical;
        var limits = t.HealthOrDefault;
        foreach (var row in _limitRows)
        {
            var pair = row.Get(limits);
            row.Warn.Value = Math.Round(pair.Warn * row.Scale);
            row.Critical.Value = Math.Round(pair.Critical * row.Scale);
        }
        AlertsEditor.Rules = alerts;
    }

    private HealthLimits ReadLimits()
    {
        var limits = _env.ServerSettings.Thresholds.HealthOrDefault;
        foreach (var row in _limitRows)
        {
            if (double.IsNaN(row.Warn.Value) || double.IsNaN(row.Critical.Value)) continue;
            limits = row.Set(limits, new ThresholdPair(row.Warn.Value / row.Scale, row.Critical.Value / row.Scale).Clamped());
        }
        return limits;
    }

    private void OnResetClick(object sender, RoutedEventArgs e)
    {
        Show(MetricThresholds.Defaults, AlertRules.Defaults);
        ShowAi(AiSessionRule.Defaults);
    }

    private void OnSaveClick(object sender, RoutedEventArgs e)
    {
        _env.ServerSettings.Thresholds = new MetricThresholds(
            FromPct(CpuWarnBox.Value),  FromPct(CpuCritBox.Value),
            FromPct(MemWarnBox.Value),  FromPct(MemCritBox.Value),
            FromPct(DiskWarnBox.Value), FromPct(DiskCritBox.Value))
            .WithHealth(
                FromCount(ProcsWarnBox.Value, MetricThresholds.DefaultProcsWarn),
                FromCount(ProcsCritBox.Value, MetricThresholds.DefaultProcsCritical),
                FromCount(ZombiesWarnBox.Value, MetricThresholds.DefaultZombiesWarn),
                FromCount(ZombiesCritBox.Value, MetricThresholds.DefaultZombiesCritical))
            with { Health = ReadLimits() };
        _env.ServerSettings.Alerts = AlertsEditor.Rules;
        _env.ServerSettings.AiSessions = ReadAi();
        _env.ServerSettings.MutedSignals = SelectedMutes();
        _env.ServerSettings.Persist();
    }

    private static int FromCount(double v, int fallback) => double.IsNaN(v) ? fallback : (int)Math.Round(v);

    private static double ToPct(double fraction) => Math.Round(fraction * 100.0);
    private static double FromPct(double percent) => Math.Clamp(percent / 100.0, 0.0, 1.0);
}
