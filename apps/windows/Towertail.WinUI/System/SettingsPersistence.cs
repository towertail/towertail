using System.Text.Json;
using System.Text.Json.Serialization;
using Towertail.WinUI.State;

namespace Towertail.WinUI.SystemServices;

/// <summary>
/// Cross-OS settings schema. Mirrors the Mac PersistedSettings struct. The top-level
/// <c>platform</c> envelope lets each OS read only its own sub-object and keep the others on save.
/// </summary>
public sealed class PersistedSettings
{
    public int SchemaVersion { get; set; } = 1;
    public List<Node> Nodes { get; set; } = new() { Node.LocalWindows() };
    public PersistedThresholds Thresholds { get; set; } = PersistedThresholds.Defaults;
    public int LocalPollingIntervalSeconds { get; set; } = 2;
    public int SshPollingIntervalSeconds { get; set; } = 10;
    public string CardDensity { get; set; } = "a";
    public bool NotificationsEnabled { get; set; }
    public bool NotifyWarn { get; set; } = true;
    public bool NotifyCritical { get; set; } = true;
    public int NotifyDebounceSeconds { get; set; } = 60;
    public bool AutoUpdateSamplersEnabled { get; set; }
    public int PostWakeGraceSeconds { get; set; } = 15;
    /// <summary>Global long-running process rule. Same key as the Mac.</summary>
    public LongProcRule LongProc { get; set; } = LongProcRule.Defaults;
    /// <summary>Global AI session rule. Same key as the Mac. Null reads as the defaults.</summary>
    public AiSessionRule? AiSessions { get; set; } = AiSessionRule.Defaults;

    /// <summary>
    /// Per-OS sub-objects. We read our own (<c>windows</c>) and preserve all others verbatim
    /// so Mac <-> Windows round-trips don't clobber Mac-only fields.
    /// </summary>
    public PlatformEnvelope Platform { get; set; } = new();

    public static PersistedSettings Defaults() => new();
}

public sealed class PlatformEnvelope
{
    public WindowsPlatform Windows { get; set; } = new();
    /// <summary>The blocks of other systems, for example <c>darwin</c>. Save writes them back unchanged.</summary>
    [JsonExtensionData]
    public Dictionary<string, JsonElement> Unknown { get; set; } = new();
}

public sealed class WindowsPlatform
{
    public bool LaunchAtStartup { get; set; }
    public string DefaultTerminalApp { get; set; } = "WindowsTerminal";
    public string TrayIconStyle { get; set; } = "pulse";
}

public sealed class PersistedThresholds
{
    public double CpuWarn { get; set; } = 0.75;
    public double CpuCritical { get; set; } = 0.90;
    public double MemWarn { get; set; } = 0.75;
    public double MemCritical { get; set; } = 0.90;
    public double DiskWarn { get; set; } = 0.85;
    public double DiskCritical { get; set; } = 0.95;
    /// <summary>Global alert rules. Null in files written before alerts existed.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public AlertRules? Alerts { get; set; }
    // Legacy sample-count sustain. Read for migration only; never written.
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? CpuSustainSamples { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? MemSustainSamples { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? DiskSustainSamples { get; set; }
    // Host health counts. Missing keys in older files load as these defaults.
    public int ProcsWarn { get; set; } = MetricThresholds.DefaultProcsWarn;
    public int ProcsCritical { get; set; } = MetricThresholds.DefaultProcsCritical;
    public int ZombiesWarn { get; set; } = MetricThresholds.DefaultZombiesWarn;
    public int ZombiesCritical { get; set; } = MetricThresholds.DefaultZombiesCritical;
    /// <summary>Other health limits. Null in files written before they existed.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public HealthLimits? Health { get; set; }
    /// <summary>Globally muted signals. Null in files written before mutes existed.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public MutedSignals? Muted { get; set; }

    public static PersistedThresholds Defaults => new();

    /// <summary>Stored alerts, or rules migrated from the legacy sample counts.</summary>
    public AlertRules AlertsOrMigrated(int sshPollSeconds)
        => Alerts ?? AlertRules.Migrate(CpuSustainSamples, MemSustainSamples, DiskSustainSamples, sshPollSeconds);
}

public static class SettingsPersistence
{
    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
        // Accept unknown fields on load (future-proof), preserve order.
        AllowTrailingCommas = true,
        ReadCommentHandling = JsonCommentHandling.Skip,
    };

    public static PersistedSettings Load(string path)
    {
        if (!File.Exists(path)) return PersistedSettings.Defaults();

        try
        {
            var text = File.ReadAllText(path);
            if (string.IsNullOrWhiteSpace(text)) return PersistedSettings.Defaults();

            var settings = JsonSerializer.Deserialize<PersistedSettings>(text, JsonOptions)
                ?? PersistedSettings.Defaults();
            if (settings.Nodes.Count == 0)
                settings.Nodes.Add(Node.LocalWindows());
            return settings;
        }
        catch
        {
            return PersistedSettings.Defaults();
        }
    }

    public static bool Save(PersistedSettings settings, string path)
    {
        try
        {
            var dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);

            // Atomic write: write to temp, then move.
            var tmp = path + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(settings, JsonOptions));
            if (File.Exists(path)) File.Replace(tmp, path, null);
            else File.Move(tmp, path);
            return true;
        }
        catch
        {
            return false;
        }
    }
}
