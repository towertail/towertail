using Towertail.WinUI.Collectors;

namespace Towertail.WinUI.State;

/// <summary>The groups that a cleanup can free, in the order of the dialog.</summary>
public enum DockerGroup { BuildCache, Images, Containers, Volumes }

/// <summary>The unused Docker items of a host, and the groups that the user selected.</summary>
public sealed class DockerCleanup(DockerBytes free)
{
    // An SSH session can have a short PATH.
    private const string Paths = "/usr/local/bin/docker /usr/bin/docker /opt/homebrew/bin/docker /snap/bin/docker \"$HOME/.orbstack/bin/docker\" /Applications/Docker.app/Contents/Resources/bin/docker";

    // Containers come first. They hold images and volumes in use.
    private static readonly (DockerGroup Group, string Arguments)[] Prunes =
    [
        (DockerGroup.Containers, "container prune -f"),
        (DockerGroup.Images, "image prune -a -f"),
        (DockerGroup.Volumes, "volume prune -a -f"),
        (DockerGroup.BuildCache, "builder prune -f"),
    ];

    /// <summary>Containers and volumes are off at the start, because they can hold data.</summary>
    public HashSet<DockerGroup> Groups { get; } = [DockerGroup.BuildCache, DockerGroup.Images];

    public long SizeOf(DockerGroup group) => group switch
    {
        DockerGroup.BuildCache => free.BuildCache,
        DockerGroup.Images => free.Images,
        DockerGroup.Containers => free.Containers,
        _ => free.Volumes,
    };

    public long Bytes => Groups.Sum(SizeOf);

    /// <summary>The arguments of each <c>docker</c> command, in run order.</summary>
    public IReadOnlyList<string> Commands => Prunes.Where(p => Groups.Contains(p.Group)).Select(p => p.Arguments).ToList();

    public async Task RunAsync(Node node, string? hostOs, Func<Node, ISamplerSession> open, IProcessRunner local, CancellationToken ct = default)
    {
        await using var session = node.Kind == NodeKind.Local ? null : open(node);
        foreach (var command in Commands)
        {
            var (code, error) = await Docker(command);
            // An older Docker has no "-a" for volumes.
            if (code != 0 && error.Contains("unknown shorthand flag", StringComparison.Ordinal))
                (code, error) = await Docker(command.Replace(" -a", ""));
            if (code != 0) throw new InvalidOperationException(error.Trim());
        }

        async Task<(int Code, string Error)> Docker(string arguments)
        {
            if (session is null)
            {
                var result = await local.RunAsync(new ProcessRequest("docker.exe", arguments.Split(' ')), ct);
                return (result.ExitCode, result.StdErr);
            }
            var script = $"for d in {Paths}; do [ -x \"$d\" ] && exec \"$d\" {arguments}; done; echo 'Docker is not installed on this host' >&2; exit 127";
            var (code, _, error) = await session.RunAsync(
                hostOs == "windows" ? $"docker {arguments}" : $"sh -c {SshDiskScanner.ShellQuote(script)}", ct);
            return (code, error);
        }
    }
}
