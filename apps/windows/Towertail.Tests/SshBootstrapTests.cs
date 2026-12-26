using System.Text;
using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Collectors;
using Xunit;

namespace Towertail.Tests;

public sealed class SshBootstrapTests : IDisposable
{
    private readonly FakeSamplerSession _session = new();
    private readonly TempFile _binary = new();

    public SshBootstrapTests() => File.WriteAllBytes(_binary, Encoding.UTF8.GetBytes("binary-bytes"));

    public void Dispose() => _binary.Dispose();

    private Task<SshBootstrap.InstallResult> InstallAsync(string os, string selfCheck = "ok\n", string? without = null)
    {
        _session.Handler = c => c.StartsWith("uname") ? (0, os + "\n", "")
            : c.EndsWith("--self-check") ? (0, selfCheck, "")
            : FakeSamplerSession.Default(c);
        return new SshBootstrap(_session, triple => triple == without ? null : (string)_binary).InstallAsync();
    }

    [Theory]
    [InlineData("Linux x86_64", "linux-amd64")]
    [InlineData("Linux aarch64", "linux-arm64")]
    [InlineData("Linux armv7l", "linux-armv7")]
    [InlineData("Darwin arm64", "darwin-arm64")]
    public async Task UnixHostGetsTheBinaryAndKeepsItsSampler(string uname, string triple)
    {
        var result = await InstallAsync(uname);

        result.Ok.Should().BeTrue();
        result.Target.Triple.Should().Be(triple);
        _session.Puts.Single().Path.Should().Be("/home/u/.towertail/towertail-sampler.gz");
        _session.Commands.Should().NotContain(c => c.Contains(" stop")).And.EndWith("~/.towertail/towertail-sampler --self-check");
    }

    [Fact]
    public async Task WindowsHostGetsTheRawBinary()
    {
        var result = await InstallAsync("Microsoft Windows [Version 10.0.22000.1]");

        result.Should().Be(new SshBootstrap.InstallResult(new(SshBootstrap.RemoteOs.Windows, "windows-amd64"), SshBootstrap.InstallFailure.None));
        var put = _session.Puts.Single();
        put.Path.Should().Be(".towertail/towertail-sampler.exe");
        put.Data.Should().Equal(File.ReadAllBytes(_binary));
        _session.Commands.Should().EndWith("%USERPROFILE%/.towertail/towertail-sampler.exe --self-check");
    }

    [Theory]
    [InlineData("FreeBSD amd64", "ok", "unknown OS (linux-amd64)")]
    [InlineData("Linux armv7l", "ok", "no bundled sampler for linux-armv7")]
    [InlineData("Linux x86_64", "", "self-check failed")]
    public async Task FailedStepStopsTheInstall(string os, string selfCheck, string text)
        => (await InstallAsync(os, selfCheck, without: "linux-armv7")).FailureText.Should().Be(text);
}
