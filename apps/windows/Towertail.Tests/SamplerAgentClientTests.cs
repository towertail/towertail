using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Backend;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class SamplerAgentClientTests
{
    private const string Start = "2026-12-01T14:40:08.000Z";
    private const string Path = "~/.towertail/towertail-sampler";

    private static readonly Node Ssh = new() { DisplayName = "dev", Kind = NodeKind.Ssh, SshUser = "ops", SshHost = "dev-host" };
    private static readonly AgentKey Key = new(62092, DateTime.Parse(Start, null, System.Globalization.DateTimeStyles.AdjustToUniversal));
    private static readonly TreeStopTarget Target = new(Key.Pid, Key.Start, "claude", 4);

    private readonly FakeSamplerSession _session = new();

    private SamplerAgentClient Client() => new(Ssh, new SshSamplerCommandRunner(_ => _session));

    private async Task<string> StopFailure()
        => (await Client().StopAsync(Target, default)).Should().BeOfType<TreeStopOutcome.Failure>().Which.Message;

    private void Reply(string subcommand, int code, string stdout = "", string stderr = "")
    {
        var inner = _session.Handler;
        _session.Handler = c => c.StartsWith($"{Path} {subcommand} ") ? (code, stdout, stderr) : inner(c);
    }

    [Fact]
    public async Task DetailRunsAgentsCommand()
    {
        Reply("agents", 0, AgentFixtures.Text("agents-detail"));
        var detail = await Client().DetailAsync(Key, default);
        _session.Commands.Should().Equal($"{Path} agents --pid 62092 --start {Start}");
        detail.Pid.Should().Be(62092);
        detail.Tree.Select(p => p.Pid).Should().Equal(62092, 62098, 69920, 69924);
        _session.Disposed.Should().BeTrue();
    }

    [Fact]
    public async Task StopRunsTreeKill()
    {
        Reply("kill", 0, AgentFixtures.Text("kill-result"));
        var outcome = await Client().StopAsync(Target, default);
        outcome.Should().Be(new TreeStopOutcome.Stopped(4));
        _session.Commands.Single().Should().Be($"{Path} kill --pid 62092 --start {Start} --tree --grace 5");
    }

    [Fact]
    public async Task StopCountsTermedAndKilledOnce()
    {
        Reply("kill", 0, $$"""{"pid":1,"start_ts":"{{Start}}","termed":[1,2,3],"killed":[3],"gone":[]}""");
        (await Client().StopAsync(Target, default)).Should().Be(new TreeStopOutcome.Stopped(3));
    }

    [Fact]
    public async Task StopReusedGivesFailure()
    {
        var line = $$"""{"pid":62092,"start_ts":"{{Start}}","termed":[],"killed":[],"gone":[],"error":"pid 62092 has a new start time"}""";
        Reply("kill", 1, line, "kill: pid 62092 has a new start time");
        (await StopFailure()).Should().Be("pid 62092 has a new start time");
    }

    [Fact]
    public async Task DetailGoneGivesFailed()
    {
        Reply("agents", 1, $$"""{"v":1,"pid":62092,"start_ts":"{{Start}}","error":"process is gone"}""");
        var act = () => Client().DetailAsync(Key, default);
        var ex = (await act.Should().ThrowAsync<AgentClientException>()).Which;
        ex.Reason.Should().Be(AgentClientError.Failed);
        ex.Message.Should().Be("process is gone");
    }

    [Fact]
    public async Task OldSamplerGivesTooOld()
    {
        Reply("agents", 2, stderr: "flag provided but not defined: -pid");
        Reply("kill", 2, stderr: "flag provided but not defined: -pid");
        var act = () => Client().DetailAsync(Key, default);
        var ex = (await act.Should().ThrowAsync<AgentClientException>()).Which;
        ex.Reason.Should().Be(AgentClientError.SamplerTooOld);
        ex.Message.Should().Be(AgentClientException.SamplerTooOldText);
        (await StopFailure()).Should().Be(AgentClientException.SamplerTooOldText);
    }

    [Fact]
    public async Task StopWithUnreadableOutputFails()
    {
        Reply("kill", 0, "not json");
        (await StopFailure()).Should().Be("The sampler gave no result.");
    }

    [Fact]
    public async Task SshFailureGivesFailureOutcome()
    {
        _session.Handler = _ => throw new IOException("connection lost");
        (await StopFailure()).Should().Be("connection lost");
    }

    [Fact]
    public async Task TimeoutGivesUnavailable()
    {
        _session.Before = _ => Task.Delay(TimeSpan.FromSeconds(5));
        var client = new SamplerAgentClient(Ssh, new SshSamplerCommandRunner(_ => _session), TimeSpan.FromMilliseconds(50));
        var act = () => client.DetailAsync(Key, default);
        (await act.Should().ThrowAsync<AgentClientException>()).Which.Reason.Should().Be(AgentClientError.Unavailable);
    }

    [Fact]
    public void StartKeepsMilliseconds()
        => SamplerAgentClient.FormatStart(new DateTime(2026, 12, 1, 14, 40, 8, 7, DateTimeKind.Utc)).Should().Be("2026-12-01T14:40:08.007Z");

    [Fact]
    public void PreviewShowsRemoteAndLocalCommand()
    {
        Client().StopPreview(Target).Should().Be($"ssh ops@dev-host '{Path} kill --pid 62092 --start {Start} --tree --grace 5'");
        var local = new SamplerAgentClient(Node.LocalWindows("pc"), new SshSamplerCommandRunner(_ => _session));
        local.StopPreview(Target).Should().Be($"towertail-sampler kill --pid 62092 --start {Start} --tree --grace 5");
    }

    [Fact]
    public void KillResultDecodesFixture()
    {
        var r = System.Text.Json.JsonSerializer.Deserialize<SamplerKillResult>(AgentFixtures.Text("kill-result"), SampleCodec.Options)!;
        r.Stopped.Should().Be(4);
        r.Killed.Should().Equal(69924);
        r.Error.Should().BeNull();
    }

    [Fact]
    public async Task CloudHostWithSshStopsOverSsh()
    {
        Reply("kill", 0, AgentFixtures.Text("kill-result"));
        var node = Ssh with { Cloud = new CloudLink(DateTime.UtcNow) };
        var client = AgentHostClientFactory.Create(node, new CloudHistoryCache(new FakeHistorySource()), _ => _session)!;

        (await client.StopAsync(Target, default)).Should().Be(new TreeStopOutcome.Stopped(4));

        client.Should().BeOfType<CloudAgentClient>();
        _session.Commands.Single().Should().Be($"{Path} kill --pid 62092 --start {Start} --tree --grace 5");
    }

    [Fact]
    public void FactoryGivesNoClientForCloudOrNoNode()
    {
        AgentHostClientFactory.Create(null, null).Should().BeNull();
        AgentHostClientFactory.Create(new Node { Kind = NodeKind.Cloud }, null).Should().BeNull();
        AgentHostClientFactory.Create(new Node { Kind = NodeKind.Cloud }, new CloudHistoryCache(new FakeHistorySource())).Should().BeOfType<CloudAgentClient>();
        AgentHostClientFactory.Create(Ssh, null).Should().NotBeNull();
        AgentHostClientFactory.Create(Node.LocalWindows("pc"), null).Should().NotBeNull();
    }
}
