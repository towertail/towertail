using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class SamplerCommandRunnerTests
{
    private sealed class FakeRunner : IProcessRunner
    {
        public ProcessRequest? Request { get; private set; }

        public Task<ProcessResult> RunAsync(ProcessRequest r, CancellationToken ct = default)
        {
            Request = r;
            return Task.FromResult(new ProcessResult(1, "out", "err"));
        }

        public Task<IStreamingProcess> StartStreamingAsync(ProcessRequest r, CancellationToken ct = default) => throw new NotSupportedException();
    }

    private static readonly Node Ssh = new() { DisplayName = "dev", Kind = NodeKind.Ssh, SshUser = "ops", SshHost = "dev-host" };

    [Fact]
    public void CloudNodeHasNoRunner()
    {
        SamplerCommandRunnerFactory.Create(new Node { Kind = NodeKind.Cloud }).Should().BeNull();
        SamplerCommandRunnerFactory.Create(Node.LocalWindows("pc")).Should().BeOfType<LocalSamplerCommandRunner>();
        SamplerCommandRunnerFactory.Create(Ssh).Should().BeOfType<SshSamplerCommandRunner>();
    }

    [Fact]
    public async Task LocalRunnerKeepsNonZeroExit()
    {
        var fake = new FakeRunner();
        var runner = new LocalSamplerCommandRunner(fake, @"C:\app\towertail-sampler.exe");
        var o = await runner.RunAsync(["agents", "--pid", "5"], Node.LocalWindows("pc"), TimeSpan.FromSeconds(7), default);
        o.Should().Be(new SamplerCommandOutput("out", "err", 1));
        fake.Request!.Executable.Should().Be(@"C:\app\towertail-sampler.exe");
        fake.Request.Arguments.Should().Equal("agents", "--pid", "5");
        fake.Request.Timeout.Should().Be(TimeSpan.FromSeconds(7));
    }

    [Fact]
    public void SshCommandQuotesEachArgument()
    {
        var runner = new SshSamplerCommandRunner(_ => new FakeSamplerSession());
        runner.Command(["a b", "it's", "", "--pid"]).Should().Be("~/.towertail/towertail-sampler 'a b' 'it'\\''s' '' --pid");
    }

    [Fact]
    public async Task SshRunnerRejectsNodeWithoutHost()
    {
        var runner = new SshSamplerCommandRunner(_ => new FakeSamplerSession());
        var act = () => runner.RunAsync(["agents"], new Node { Kind = NodeKind.Ssh }, TimeSpan.FromSeconds(1), default);
        (await act.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().Be("SSH node missing user or host");
    }
}
