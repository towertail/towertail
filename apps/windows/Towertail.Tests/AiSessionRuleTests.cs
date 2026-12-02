using System.Text.Json;
using FluentAssertions;
using Towertail.WinUI.State;
using Towertail.WinUI.SystemServices;
using Xunit;

namespace Towertail.Tests;

public sealed class AiSessionRuleTests
{
    private static AiSessionRule Read(string json)
        => JsonSerializer.Deserialize<AiSessionRule>(json, SettingsPersistence.JsonOptions)!;

    [Fact]
    public void DefaultsAndPartialJson()
    {
        var d = AiSessionRule.Defaults;
        d.SessionCpu.Should().Be(new AiSessionLimit(true, 100, 300, false));
        d.SessionHostShare.Should().Be(new AiSessionLimit(true, 50, 120, true));
        d.SessionMemory.Should().Be(new AiSessionLimit(true, 25, 120, false));
        d.AllAi.Should().Be(new AiSessionLimit(true, 80, 300, false));
        AiSessionRule.Tolerance.Should().Be(0.8);

        Read("{}").Should().Be(d);
        var partial = Read("""{"enabled":false,"sessionCPU":{"pct":250},"notify":"off"}""");
        partial.Enabled.Should().BeFalse();
        partial.SessionCpu.Pct.Should().Be(250);
        partial.SessionCpu.SustainSeconds.Should().Be(300, "a missing key takes the default");
        partial.SessionHostShare.Should().Be(d.SessionHostShare);
        partial.Notify.Should().Be(AlertNotify.Off);
    }

    [Fact]
    public void BadValuesKeepDefaultsAndClamp()
    {
        var r = Read("""{"sessionMemory":{"pct":"x","sustainSeconds":5},"allAI":{"pct":9000}}""");
        r.SessionMemory.Pct.Should().Be(25);
        r.SessionMemory.SustainSeconds.Should().Be(60);
        r.AllAi.Pct.Should().Be(800);
    }

    [Fact]
    public void RuleTextAndWireNames()
    {
        var r = AiSessionRule.Defaults;
        AiSessionLimitKind.SessionHostShare.RuleText(r).Should().Be("Session CPU ≥ 50% of host for 2 min");
        AiSessionLimitKind.AllAi.RuleText(r).Should().Be("All AI sessions ≥ 80% of host CPU for 5 min");
        AiSessionLimitKinds.FromWire("sessionMem").Should().Be(AiSessionLimitKind.SessionMemory);
        AiSessionLimitKinds.FromWire("totalCpu").Should().Be(AiSessionLimitKind.AllAi);
        AiSessionLimitKinds.FromWire("other").Should().BeNull();
        foreach (var k in Enum.GetValues<AiSessionLimitKind>()) AiSessionLimitKinds.FromWire(k.Wire()).Should().Be(k);
    }

    [Fact]
    public void WriteReadRoundTrip()
    {
        var r = AiSessionRule.Defaults.With(AiSessionLimitKind.SessionCpu, new AiSessionLimit(false, 250, 600, true))
            with { Notify = AlertNotify.Critical };
        Read(JsonSerializer.Serialize(r, SettingsPersistence.JsonOptions)).Should().Be(r);
    }
}
