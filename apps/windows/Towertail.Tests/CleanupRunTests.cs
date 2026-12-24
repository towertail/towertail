using System.Net;
using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class CleanupRunTests
{
    private const string Password = "pw-se'cret $x";

    private readonly FakeSamplerSession _session = new();
    private readonly FakeRunner _local = new();
    private static readonly Node Web = new() { DisplayName = "web-1", Kind = NodeKind.Ssh, SshUser = "ubuntu", SshHost = "web-1" };

    private sealed class FakeRunner : IProcessRunner
    {
        public ProcessRequest? Request { get; private set; }

        public Task<ProcessResult> RunAsync(ProcessRequest request, CancellationToken ct = default)
        {
            Request = request;
            return Task.FromResult(new ProcessResult(0, "", ""));
        }

        public Task<IStreamingProcess> StartStreamingAsync(ProcessRequest request, CancellationToken ct = default)
            => throw new NotSupportedException();
    }

    private sealed class Steps : IProgress<string>
    {
        public List<string> Lines { get; } = [];
        public void Report(string value) => Lines.Add(value);
    }

    private static CleanupRunPlan Plan(Node node, string os = "linux")
    {
        var result = ScanFixture.Result(os);
        var rec = result.Recommendations[0] with { Elevated = true, Cmd = new DiskRecCmd(["sudo true"], ["$null"]) };
        var one = result with { Recs = new[] { rec } };
        return new CleanupRunPlan(node, new CleanupScript(one, node, new HashSet<string> { rec.Id }, DateTime.UtcNow));
    }

    private Task Run(CleanupRunPlan plan, string? password = Password, IProgress<string>? step = null, CancellationToken ct = default)
        => new CleanupRunner(_ => _session, _local).RunAsync(plan, password, step, ct);

    [Fact]
    public async Task ThePasswordIsOnlyOnStdin()
    {
        var plan = Plan(Web);
        _session.Handler = _ => (0, "[1/1] npm cache\nother\n", "");
        var steps = new Steps();

        await Run(plan, step: steps);

        _session.Commands.Should().Equal("""sh -c 'IFS= read -r TT_PW; eval "$(cat)"'""");
        _session.Stdin.Single().Should().Be($"{Password}\n{plan.Script.Text}");
        plan.Preview.Should().StartWith("ssh ubuntu@web-1 ").And.EndWith(plan.Script.Text).And.NotContain(Password);
        plan.ToString().Should().NotContain(Password);
        steps.Lines.Should().Equal("[1/1] npm cache");
    }

    [Fact]
    public async Task ThisPcGetsTheScriptOnStdin()
    {
        var plan = Plan(Node.LocalWindows(), "windows");

        await Run(plan, password: null);

        _local.Request!.Executable.Should().Be("powershell");
        _local.Request.Arguments.Should().Equal(CleanupRunPlan.LocalArguments);
        _local.Request.Stdin.Should().Be(plan.Script.Text);
        _session.Commands.Should().BeEmpty();
    }

    [Fact]
    public async Task ThisPcDeletesAFolderWithANameThatIsNotAscii()
    {
        var folder = Directory.CreateTempSubdirectory("tt-José-ü-").FullName;
        var pc = Node.LocalWindows();
        var result = ScanFixture.Result("windows") with { Hostname = Dns.GetHostName() };
        var rec = result.Recommendations[0] with { Cmd = new DiskRecCmd([], [$"Remove-Item -LiteralPath '{folder}' -Recurse -Force"]) };
        var script = new CleanupScript(result with { Recs = new[] { rec } }, pc, new HashSet<string> { rec.Id }, DateTime.UtcNow);
        var steps = new Steps();

        await new CleanupRunner(_ => _session, new DefaultProcessRunner())
            .RunAsync(new CleanupRunPlan(pc, script), null, steps, TestContext.Current.CancellationToken);

        Directory.Exists(folder).Should().BeFalse();
        steps.Lines.Should().Equal($"[1/1] {rec.Label}");
    }

    [Theory]
    [InlineData(77, "sudo: 1 incorrect password attempt", "The password is not correct. Nothing was deleted.")]
    [InlineData(1, "wrong host", "This computer is not the computer of the scan. Nothing was deleted.")]
    [InlineData(1, "rm: Permission denied", "Some items were not deleted.")]
    public async Task AFailedRunGivesItsReason(int code, string error, string reason)
    {
        _session.Handler = _ => (code, "", error);

        var ex = (await FluentActions.Awaiting(() => Run(Plan(Web))).Should().ThrowAsync<HostActionException>()).Which;

        ex.Message.Should().Be(reason);
        ex.Output.Should().Be(error);
    }

    [Fact]
    public async Task ACancelStopsTheRun()
    {
        using var stop = new CancellationTokenSource();
        _session.Before = _ => { stop.Cancel(); return Task.CompletedTask; };

        var run = () => Run(Plan(Web), ct: stop.Token);

        (await run.Should().ThrowAsync<HostActionException>()).Which.Message
            .Should().Be("The run stopped. A command that already started can continue to its end.");
    }

    [Fact]
    public async Task APasswordWithALineBreakRunsNothing()
    {
        var run = () => Run(Plan(Web), password: "a\nb");

        await run.Should().ThrowAsync<HostActionException>();
        _session.Commands.Should().BeEmpty();
    }
}
