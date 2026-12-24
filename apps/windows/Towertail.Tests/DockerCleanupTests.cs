using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class DockerCleanupTests
{
    private readonly FakeSamplerSession _session = new();
    private readonly FakeRunner _local = new();

    private static readonly DockerBytes Free = new(Volumes: 8, Images: 4, Containers: 2, BuildCache: 1, Total: 15);
    private static readonly Node Mini = new() { DisplayName = "mini", Kind = NodeKind.Ssh, SshUser = "fritz", SshHost = "mini" };

    private sealed class FakeRunner : IProcessRunner
    {
        public List<string> Lines { get; } = [];
        public Func<string, ProcessResult> Handler { get; set; } = _ => new ProcessResult(0, "", "");

        public Task<ProcessResult> RunAsync(ProcessRequest request, CancellationToken ct = default)
        {
            var line = $"{request.Executable} {string.Join(' ', request.Arguments)}";
            Lines.Add(line);
            return Task.FromResult(Handler(line));
        }

        public Task<IStreamingProcess> StartStreamingAsync(ProcessRequest request, CancellationToken ct = default)
            => throw new NotSupportedException();
    }

    private Task Run(DockerCleanup cleanup, Node node, string os = "linux")
        => cleanup.RunAsync(node, os, _ => _session, _local);

    [Fact]
    public void BuildCacheAndImagesAreOnAtTheStart()
    {
        var cleanup = new DockerCleanup(Free);

        cleanup.Groups.Should().BeEquivalentTo([DockerGroup.BuildCache, DockerGroup.Images]);
        cleanup.Bytes.Should().Be(5);
        cleanup.Commands.Should().Equal("image prune -a -f", "builder prune -f");
    }

    [Fact]
    public void TheSumAndTheOrderFollowTheSelection()
    {
        var cleanup = new DockerCleanup(Free);
        cleanup.Groups.UnionWith([DockerGroup.Volumes, DockerGroup.Containers]);

        cleanup.Bytes.Should().Be(15);
        cleanup.Commands.Should().Equal("container prune -f", "image prune -a -f", "volume prune -a -f", "builder prune -f");

        cleanup.Groups.Clear();
        cleanup.Bytes.Should().Be(0);
        cleanup.Commands.Should().BeEmpty();
    }

    [Fact]
    public async Task ThisPcRunsDockerAndAnOlderDockerGetsNoAllFlagForVolumes()
    {
        var cleanup = new DockerCleanup(Free);
        cleanup.Groups.Clear();
        cleanup.Groups.Add(DockerGroup.Volumes);
        _local.Handler = line => line.EndsWith("-a -f")
            ? new ProcessResult(125, "", "unknown shorthand flag: 'a' in -a")
            : new ProcessResult(0, "", "");

        await Run(cleanup, Node.LocalWindows("pc"), "windows");

        _local.Lines.Should().Equal("docker.exe volume prune -a -f", "docker.exe volume prune -f");
    }

    [Fact]
    public async Task AHostOverSshFindsDockerAndAFailureStopsTheRun()
    {
        _session.Handler = _ => (1, "", "permission denied\n");

        var run = () => Run(new DockerCleanup(Free), Mini);

        await run.Should().ThrowAsync<InvalidOperationException>().WithMessage("permission denied");
        _session.Commands.Should().ContainSingle().Which.Should()
            .StartWith("sh -c 'for d in /usr/local/bin/docker ").And.Contain("exec \"$d\" image prune -a -f;");
        _session.Disposed.Should().BeTrue();
    }
}
