using Towertail.WinUI.State;

namespace Towertail.WinUI.Collectors;

public sealed record SamplerCommandOutput(string Stdout, string Stderr, int ExitCode);

/// <summary>
/// Runs one sampler subcommand (<c>agents</c>, <c>kill</c>) on a host. A non-zero exit does not throw:
/// the sampler prints a JSON error line and exits with 1. A missing binary, an SSH failure and a timeout throw.
/// </summary>
public interface ISamplerCommandRunner
{
    Task<SamplerCommandOutput> RunAsync(IReadOnlyList<string> args, Node node, TimeSpan timeout, CancellationToken ct);
}

/// <summary>The bundled <c>towertail-sampler.exe</c> of this PC.</summary>
public sealed class LocalSamplerCommandRunner(IProcessRunner runner, string? explicitPath = null) : ISamplerCommandRunner
{
    private readonly string _path = explicitPath ?? LocalSamplerInvoker.ResolveBundledSampler();

    public async Task<SamplerCommandOutput> RunAsync(IReadOnlyList<string> args, Node node, TimeSpan timeout, CancellationToken ct)
    {
        var r = await runner.RunAsync(new ProcessRequest(_path, args, Timeout: timeout), ct).ConfigureAwait(false);
        return new SamplerCommandOutput(r.StdOut, r.StdErr, r.ExitCode);
    }
}

/// <summary>The sampler of an SSH host. One session for each call.</summary>
public sealed class SshSamplerCommandRunner(Func<Node, ISamplerSession> open, string? remotePath = null) : ISamplerCommandRunner
{
    private readonly string _remotePath = remotePath ?? SshSamplerInvoker.DefaultRemotePath;

    public async Task<SamplerCommandOutput> RunAsync(IReadOnlyList<string> args, Node node, TimeSpan timeout, CancellationToken ct)
    {
        if (string.IsNullOrEmpty(node.SshUser) || string.IsNullOrEmpty(node.SshHost))
            throw new InvalidOperationException("SSH node missing user or host");
        await using var session = open(node);
        // On a timeout the dispose closes the channel of the stuck command.
        var (code, stdout, stderr) = await session.RunAsync(Command(args), ct).WaitAsync(timeout, ct).ConfigureAwait(false);
        return new SamplerCommandOutput(stdout, stderr, code);
    }

    /// <summary>The path keeps its <c>~</c> bare, so the remote shell expands it. Each argument is quoted.</summary>
    public string Command(IReadOnlyList<string> args)
        => _remotePath + " " + string.Join(" ", args.Select(SshDiskScanner.ShellQuote));
}

public static class SamplerCommandRunnerFactory
{
    /// <summary>Null for a cloud host: the app cannot reach it.</summary>
    public static ISamplerCommandRunner? Create(Node node, Func<Node, ISamplerSession>? open = null)
        => node.Kind switch
        {
            NodeKind.Local => new LocalSamplerCommandRunner(new DefaultProcessRunner()),
            NodeKind.Ssh => new SshSamplerCommandRunner(open ?? (n => new SshSamplerSession(n))),
            _ => null,
        };
}
