using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class AgentSeriesTests
{
    private static readonly DateTime T0 = AgentFixtures.T0;

    [Fact]
    public void AppendStoresItemsAsSent()
    {
        var sent = AgentFixtures.Sample().Agents!;
        var s = new AgentSeries();
        s.Append(new AgentSeries.Snapshot(T0, sent));
        // A later block with less context is stored as sent: no merge.
        var bare = AgentFixtures.List([AgentFixtures.Item(62092, 1_700_000_000)]);
        s.Append(new AgentSeries.Snapshot(T0.AddSeconds(2), bare));

        s.Count.Should().Be(2);
        s.At(T0)!.List.Should().BeSameAs(sent);
        s.Latest!.List.Should().BeSameAs(bare);
        s.Latest.List.Items[0].Session.Should().BeNull();
    }

    [Fact]
    public void LabelsIncludeIdleItems()
    {
        var s = new AgentSeries();
        s.Append(new AgentSeries.Snapshot(T0, AgentFixtures.Sample().Agents!));
        var labels = s.Labels();

        labels[62092].Title.Should().Be("Synthetic session alpha");
        labels[62092].Agent.Should().Be("Claude Code");
        labels[62092].Driver.Should().Be("orca");
        labels[40001].Title.Should().Be("Idle session one");
        labels[40001].Driver.Should().Be("orca");
        labels[40002].Title.Should().Be("codex 40002", "no title falls back to kind and pid");
        labels.Should().HaveCount(7);
    }

    [Fact]
    public void LabelsAtSnapshotTime()
    {
        var s = new AgentSeries();
        s.Append(new AgentSeries.Snapshot(T0, AgentFixtures.List([AgentFixtures.Item(1, title: "old")])));
        s.Append(new AgentSeries.Snapshot(T0.AddSeconds(60), AgentFixtures.List([AgentFixtures.Item(1, title: "new")])));

        s.Labels(T0.AddSeconds(55))[1].Title.Should().Be("old");
        s.Labels(T0.AddSeconds(60))[1].Title.Should().Be("new");
        s.Labels()[1].Title.Should().Be("new");
    }

    [Fact]
    public void ReusedPidIsNewKey()
    {
        var a = AgentFixtures.Item(7, 1_700_000_000);
        var b = AgentFixtures.Item(7, 1_700_000_500);
        a.Key.Should().NotBe(b.Key);
        var s = new AgentSeries();
        s.Append(new AgentSeries.Snapshot(T0, AgentFixtures.List([a])));
        s.Append(new AgentSeries.Snapshot(T0.AddSeconds(2), AgentFixtures.List([b])));

        s.Labels()[7].Key.Should().Be(b.Key);
        s.Labels(T0)[7].Key.Should().Be(a.Key);
    }

    [Fact]
    public void CpuPointsInRange()
    {
        var s = new AgentSeries();
        for (var i = 0; i < 5; i++)
            s.Append(new AgentSeries.Snapshot(T0.AddSeconds(i * 10), AgentFixtures.List(cpu: i)));

        var pts = s.CpuPoints(T0.AddSeconds(10), T0.AddSeconds(30));
        pts.Select(p => p.Value).Should().Equal(1, 2, 3);
        pts[0].T.Should().Be(T0.AddSeconds(10));
    }

    [Fact]
    public void TrimsByRetention()
    {
        var s = new AgentSeries(TimeSpan.FromSeconds(60));
        var now = DateTime.UtcNow;
        for (var i = 0; i < 10; i++)
            s.Append(new AgentSeries.Snapshot(now.AddSeconds(-180 + i * 20), AgentFixtures.List()));
        // Offsets run from -180 to 0 in steps of 20. Only the last 3 or 4 stay.
        s.Count.Should().BeInRange(3, 4);
        s.Latest!.T.Should().Be(now.AddSeconds(-180 + 9 * 20));
    }

    [Fact]
    public void AgentNamesAndFields()
    {
        AgentNames.Agent("gemini").Should().Be("Gemini CLI");
        AgentNames.Agent("aider").Should().Be("Aider");
        AgentNames.Driver("github_actions").Should().Be("GitHub Actions");
        AgentNames.Driver("unknownkind").Should().Be("Unknownkind");
        var d = new AgentDriver("ssh", Ctx: new Dictionary<string, string> { ["user"] = "u", ["client_ip"] = "10.0.0.1" });
        d.Fields.Select(f => f.Name).Should().Equal("Client IP", "User");
        d.Label.Should().Be("u from 10.0.0.1");
        new AgentDriver("tmux").Label.Should().BeEmpty();
    }
}
