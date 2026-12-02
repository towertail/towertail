using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class ProcessKillerTests
{
    [Fact]
    public void CommandPreviewLocalAndSsh()
    {
        ProcessKiller.CommandPreview(42, Node.LocalWindows("pc")).Should().Be("taskkill /F /PID 42");
        ProcessKiller.CommandPreview(42, null).Should().Be("taskkill /F /PID 42");
        var ssh = new Node { Kind = NodeKind.Ssh, SshUser = "ops", SshHost = "dev-host" };
        ProcessKiller.CommandPreview(42, ssh).Should().Be("ssh ops@dev-host 'kill -9 42'");
    }

    [Fact]
    public async Task StopTreeCallsClient()
    {
        var client = new FakeAgentHostClient { StopResult = new TreeStopOutcome.Stopped(3) };
        var target = new TreeStopTarget(62092, AgentFixtures.Start(1_800_000_000), "claude", 4);
        var outcome = await ProcessKiller.StopTreeAsync(target, client);
        outcome.Should().Be(new TreeStopOutcome.Stopped(3));
        client.Stops.Should().Equal(target);
        target.Grace.Should().Be(TimeSpan.FromSeconds(5));
    }
}
