using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class AgentLabelsTests
{
    private static readonly AgentLabel Label = new(new AgentKey(7, AgentFixtures.Start(1_800_000_000)), "Slack thread", "Claude Code", "orca");

    [Fact]
    public void ForPidGivesLabel()
    {
        var labels = new Dictionary<int, AgentLabel> { [7] = Label };
        AgentLabels.For(7, labels).Should().Be(Label);
        AgentLabels.For(8, labels).Should().BeNull();
        AgentLabels.For(null, labels).Should().BeNull();
        AgentLabels.For(7, null).Should().BeNull();
    }

    [Fact]
    public void DriverTextUsesTheDisplayName()
    {
        AgentLabels.DriverText(Label).Should().Be(AgentNames.Driver("orca"));
        AgentLabels.DriverText(Label with { Driver = null }).Should().BeNull();
        AgentLabels.DriverText(null).Should().BeNull();
    }

    [Fact]
    public void ViewModelLabelsGiveTheSessionOfAProcess()
    {
        var vm = new ServerViewModel(Node.LocalWindows("pc"));
        var agents = AgentFixtures.Sample().Agents!;
        vm.Ingest(SampleFixture.Make(AgentFixtures.T0, agents: agents));
        var label = AgentLabels.For(62092, vm.Agents.Labels(AgentFixtures.T0))!;
        label.Key.Should().Be(agents.Items[0].Key);
        label.Title.Should().Be(agents.Items[0].DisplayTitle);
    }
}
