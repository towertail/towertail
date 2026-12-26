using System.Diagnostics;
using FluentAssertions;
using Towertail.WinUI.Backend;
using Xunit;

namespace Towertail.Tests.Integration;

/// <summary>
/// Tier 2 end-to-end tests against the full real stack. Two activation modes:
///
/// 1. <c>TOWERTAIL_LOCAL_SERVER=1</c> — <see cref="LocalServerFixture"/>
///    boots the real Go <c>towertail-server</c> as a child process with
///    <c>TT_CLICKHOUSE__DISABLED=true</c>. No Docker required. Sample
///    ingest still publishes to the WS hub; persistence is skipped.
///
/// 2. <c>TOWERTAIL_INTEGRATION=1</c> (only) — point at an existing server
///    brought up via <c>server/docker/docker-compose.test.yaml</c>. Full
///    ClickHouse persistence, matches the Mac Tier 2 path.
///
/// The suite is skipped when neither flag is set, so the default
/// <c>dotnet test</c> (Tier 1) path stays green on developer boxes.
/// </summary>
[Trait("Category", "Integration")]
public sealed class RemoteClientIntegrationTests : IClassFixture<LocalServerFixture>
{
    private readonly LocalServerFixture _fixture;

    public RemoteClientIntegrationTests(LocalServerFixture fixture)
    {
        _fixture = fixture;
    }

    [SkipWithoutIntegration]
    public async Task AdminTokenCanListNodes()
    {
        await using var client = new RemoteClient(_fixture.Endpoint, _fixture.AdminToken);
        var nodes = await client.ListNodesAsync();
        nodes.Should().NotBeNull();
    }

    [SkipWithoutIntegration]
    public async Task SamplerPushDeliversSummaryOverStream()
    {
        var samplerBinary = IntegrationConfig.LocateSamplerBinary();
        Assert.SkipWhen(samplerBinary is null, "sampler binary not found — run scripts/fetch-samplers.sh");

        await using var client = new RemoteClient(_fixture.Endpoint, _fixture.AdminToken);

        var enroll = await client.EnrollSamplerAsync(
            new EnrollRequest($"it-{Guid.NewGuid().ToString("N")[..8]}"));
        enroll.NodeId.Should().NotBe(Guid.Empty);
        enroll.SamplerToken.Should().NotBeNullOrEmpty();

        await using var stream = client.OpenStream();
        var seen = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        stream.Connected += () => _ = stream.SendAsync(new LiveView([enroll.NodeId]));
        stream.MessageReceived += m =>
        {
            if (m is StreamMessage.SummaryFrame f && f.NodeId == enroll.NodeId) seen.TrySetResult();
        };
        stream.Start();

        var psi = new ProcessStartInfo(samplerBinary!)
        {
            RedirectStandardError = true,
            RedirectStandardOutput = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        psi.ArgumentList.Add("push");
        psi.ArgumentList.Add("--endpoint"); psi.ArgumentList.Add(_fixture.Endpoint.ToString().TrimEnd('/'));
        psi.ArgumentList.Add("--token");    psi.ArgumentList.Add(enroll.SamplerToken);
        psi.ArgumentList.Add("--interval"); psi.ArgumentList.Add("1s");
        psi.ArgumentList.Add("--flush");    psi.ArgumentList.Add("500ms");
        psi.ArgumentList.Add("--batch");    psi.ArgumentList.Add("1");
        psi.ArgumentList.Add("--no-proc");
        using var proc = Process.Start(psi)!;
        try
        {
            await seen.Task.WaitAsync(TimeSpan.FromSeconds(30), TestContext.Current.CancellationToken);
        }
        finally
        {
            if (!proc.HasExited)
            {
                try { proc.Kill(entireProcessTree: true); } catch { }
            }
        }
    }
}
