using FluentAssertions;
using Towertail.WinUI.Collectors;
using Towertail.Tests.Helpers;
using Xunit;

namespace Towertail.Tests;

public sealed class SamplerInvokerTests
{
    [Fact]
    public async Task OnceArgShape()
    {
        var runner = new FakeProcessRunner
        {
            OnRun = _ => new ProcessResult(0, ReleaseFixture.ReadSampleV1(), "")
        };
        var invoker = new LocalSamplerInvoker(runner, explicitPath: @"C:\fake\towertail-sampler.exe");
        var sample = await invoker.RunOnceAsync();
        sample.V.Should().Be(1);
        runner.Requests.Single().Arguments.Should().BeEquivalentTo(new[] { "--once" });
    }
}
