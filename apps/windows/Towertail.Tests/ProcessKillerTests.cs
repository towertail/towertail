using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class ProcessKillerTests
{
    private const string Kill = "~/.towertail/towertail-sampler kill --pid 42 --start 2026-12-01T14:40:08.000Z --grace 0";
    private static readonly DateTime Start = new(2026, 12, 1, 14, 40, 8, DateTimeKind.Utc);
    private static readonly Node Ssh = new() { Kind = NodeKind.Ssh, SshUser = "ops", SshHost = "dev-host" };
    private readonly FakeSamplerSession _session = new();

    [Fact]
    public async Task SshHostRunsSamplerKillWithStartTime()
    {
        _session.Handler = _ => (0, """{"pid":42,"killed":[42]}""", "");

        await ProcessKiller.KillAsync(42, Start, Ssh, _ => _session, TestContext.Current.CancellationToken);

        _session.Commands.Should().Equal(Kill);
    }

    [Fact]
    public async Task NoStartTimeSendsNothing()
    {
        var act = () => ProcessKiller.KillAsync(42, null, Ssh, _ => _session);

        (await act.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().Be("Load the list again.");
        _session.Commands.Should().BeEmpty();
    }

    [Fact]
    public void CommandPreviewLocalAndSsh()
    {
        ProcessKiller.CommandPreview(42, Start, Node.LocalWindows("pc")).Should().Be("taskkill /F /PID 42");
        ProcessKiller.CommandPreview(42, Start, Ssh).Should().Be($"ssh ops@dev-host '{Kill}'");
        ProcessKiller.CommandPreview(42, null, Ssh).Should().BeEmpty();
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
