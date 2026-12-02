using System.Text.Json.Nodes;
using FluentAssertions;
using Towertail.WinUI.State;
using Towertail.WinUI.SystemServices;
using Xunit;

namespace Towertail.Tests;

public sealed class SettingsPersistenceTests
{
    [Fact]
    public void AiSessionRuleRoundTrip()
    {
        var path = Path.GetTempFileName();
        try
        {
            var p = SettingsPersistence.Load(path);
            p.AiSessions.Should().Be(AiSessionRule.Defaults);
            p.AiSessions = AiSessionRule.Defaults.With(AiSessionLimitKind.SessionMemory, new AiSessionLimit(true, 40, 120, false));
            SettingsPersistence.Save(p, path);
            SettingsPersistence.Load(path).AiSessions!.SessionMemory.Pct.Should().Be(40);

            // A file from before the rule reads as the defaults.
            var root = JsonNode.Parse(File.ReadAllText(path))!.AsObject();
            root.Remove("aiSessions");
            File.WriteAllText(path, root.ToJsonString());
            SettingsPersistence.Load(path).AiSessions.Should().Be(AiSessionRule.Defaults);
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void ServerSettingsPersistAiSessions()
    {
        var path = Path.GetTempFileName();
        try
        {
            var s = new ServerSettings(path);
            s.AiSessions = s.AiSessions with { Notify = AlertNotify.Critical };
            s.Persist();
            new ServerSettings(path).AiSessions.Notify.Should().Be(AlertNotify.Critical);
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void TransferKeepsCurrentRuleWhenExportHasNone()
    {
        var path = Path.GetTempFileName();
        try
        {
            var p = SettingsPersistence.Load(path);
            p.AiSessions = AiSessionRule.Defaults.With(AiSessionLimitKind.SessionCpu, new AiSessionLimit(true, 300, 300, false));
            SettingsPersistence.Save(p, path);
            var export = SettingsTransfer.BuildFromCurrent(path);
            export.AiSessions!.SessionCpu.Pct.Should().Be(300);

            var back = SettingsTransfer.Decode(SettingsTransfer.Encode(export));
            back.AiSessions.Should().Be(export.AiSessions);

            back.AiSessions = null;
            var other = SettingsPersistence.Load(path);
            other.AiSessions = AiSessionRule.Defaults;
            SettingsPersistence.Save(other, path);
            SettingsTransfer.Apply(back, new SettingsImportOptions(false, true, false, false, false), path);
            SettingsPersistence.Load(path).AiSessions.Should().Be(AiSessionRule.Defaults);

            back.AiSessions = export.AiSessions;
            SettingsTransfer.Apply(back, new SettingsImportOptions(false, true, false, false, false), path);
            SettingsPersistence.Load(path).AiSessions!.SessionCpu.Pct.Should().Be(300);
        }
        finally { File.Delete(path); }
    }
}
