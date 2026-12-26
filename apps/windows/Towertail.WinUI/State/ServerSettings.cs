using CommunityToolkit.Mvvm.ComponentModel;
using Towertail.WinUI.SystemServices;

namespace Towertail.WinUI.State;

/// <summary>
/// The rules and polling settings of this PC (thresholds, polling intervals, notification
/// policy, sampler auto-update). They live in settings.json with ClientSettings, and the Preferences panes edit them.
/// </summary>
public sealed partial class ServerSettings : ObservableObject
{
    [ObservableProperty] private MetricThresholds _thresholds = MetricThresholds.Defaults;
    [ObservableProperty] private AlertRules _alerts = AlertRules.Defaults;
    [ObservableProperty] private int _localPollingIntervalSeconds = 2;
    [ObservableProperty] private int _sshPollingIntervalSeconds = 10;
    [ObservableProperty] private bool _notificationsEnabled;
    [ObservableProperty] private bool _notifyWarn = true;
    [ObservableProperty] private bool _notifyCritical = true;
    [ObservableProperty] private int _notifyDebounceSeconds = 60;
    [ObservableProperty] private bool _autoUpdateSamplersEnabled;
    /// <summary>Only the Mac app uses it. Kept so that a shared settings file keeps the value.</summary>
    [ObservableProperty] private int _postWakeGraceSeconds = 15;
    [ObservableProperty] private LongProcRule _longProc = LongProcRule.Defaults;
    /// <summary>The rule for AI sessions on the local PC and all SSH hosts.</summary>
    [ObservableProperty] private AiSessionRule _aiSessions = AiSessionRule.Defaults;
    [ObservableProperty] private MutedSignals _mutedSignals = MutedSignals.None;

    private readonly string _path;

    public ServerSettings(string path)
    {
        _path = path;
        var p = SettingsPersistence.Load(path);
        ApplyFrom(p);
    }

    public void ReloadFromDisk()
    {
        var p = SettingsPersistence.Load(_path);
        ApplyFrom(p);
    }

    public int PollingInterval(NodeKind kind) => kind switch
    {
        NodeKind.Local => LocalPollingIntervalSeconds,
        NodeKind.Ssh => SshPollingIntervalSeconds,
        _ => LocalPollingIntervalSeconds,
    };

    public void Persist()
    {
        var p = SettingsPersistence.Load(_path);
        p.Thresholds = new PersistedThresholds
        {
            CpuWarn = Thresholds.CpuWarn,
            CpuCritical = Thresholds.CpuCritical,
            MemWarn = Thresholds.MemWarn,
            MemCritical = Thresholds.MemCritical,
            DiskWarn = Thresholds.DiskWarn,
            DiskCritical = Thresholds.DiskCritical,
            Alerts = Alerts,
            ProcsWarn = Thresholds.ProcsWarn,
            ProcsCritical = Thresholds.ProcsCritical,
            ZombiesWarn = Thresholds.ZombiesWarn,
            ZombiesCritical = Thresholds.ZombiesCritical,
            Health = Thresholds.HealthOrDefault,
            Muted = MutedSignals,
        };
        p.LocalPollingIntervalSeconds = LocalPollingIntervalSeconds;
        p.SshPollingIntervalSeconds = SshPollingIntervalSeconds;
        p.NotificationsEnabled = NotificationsEnabled;
        p.NotifyWarn = NotifyWarn;
        p.NotifyCritical = NotifyCritical;
        p.NotifyDebounceSeconds = NotifyDebounceSeconds;
        p.AutoUpdateSamplersEnabled = AutoUpdateSamplersEnabled;
        p.PostWakeGraceSeconds = PostWakeGraceSeconds;
        p.LongProc = LongProc;
        p.AiSessions = AiSessions;
        SettingsPersistence.Save(p, _path);
    }

    private void ApplyFrom(PersistedSettings p)
    {
        Thresholds = new MetricThresholds(
            p.Thresholds.CpuWarn, p.Thresholds.CpuCritical,
            p.Thresholds.MemWarn, p.Thresholds.MemCritical,
            p.Thresholds.DiskWarn, p.Thresholds.DiskCritical)
            .WithHealth(p.Thresholds.ProcsWarn, p.Thresholds.ProcsCritical,
                        p.Thresholds.ZombiesWarn, p.Thresholds.ZombiesCritical)
            with { Health = p.Thresholds.Health ?? HealthLimits.Defaults };
        LocalPollingIntervalSeconds = Math.Clamp(p.LocalPollingIntervalSeconds, 1, 300);
        SshPollingIntervalSeconds = Math.Clamp(p.SshPollingIntervalSeconds, 1, 300);
        Alerts = p.Thresholds.AlertsOrMigrated(SshPollingIntervalSeconds);
        NotificationsEnabled = p.NotificationsEnabled;
        NotifyWarn = p.NotifyWarn;
        NotifyCritical = p.NotifyCritical;
        NotifyDebounceSeconds = p.NotifyDebounceSeconds;
        AutoUpdateSamplersEnabled = p.AutoUpdateSamplersEnabled;
        PostWakeGraceSeconds = Math.Clamp(p.PostWakeGraceSeconds, 0, 300);
        LongProc = p.LongProc;
        AiSessions = p.AiSessions ?? AiSessionRule.Defaults;
        MutedSignals = p.Thresholds.Muted ?? MutedSignals.None;
    }
}
