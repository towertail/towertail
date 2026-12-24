using Towertail.WinUI.State;
using Towertail.WinUI.SystemServices;

namespace Towertail.WinUI.Collectors;

/// <summary>
/// The hard stop of one process: <c>taskkill</c> on this PC, else the sampler <c>kill</c> over SSH.
/// The sampler compares the start time, so a reused pid is safe.
/// </summary>
public static class ProcessKiller
{
    /// <param name="open">The SSH session of a host.</param>
    /// <exception cref="Exception">The process did not stop. The message is the reason.</exception>
    public static Task KillAsync(int pid, DateTime? start, Node node, Func<Node, ISamplerSession> open, CancellationToken ct = default)
    {
        if (node.Kind == NodeKind.Local) return KillLocalAsync(pid, ct);
        if (start is not { } time) return Task.FromException(new InvalidOperationException("Load the list again."));
        return new SamplerAgentClient(node, new SshSamplerCommandRunner(open)).KillAsync(pid, time, ct);
    }

    /// <summary>Stops the process and all its children through the sampler. The start time guards against a reused pid.</summary>
    public static Task<TreeStopOutcome> StopTreeAsync(TreeStopTarget target, IAgentHostClient client, CancellationToken ct = default, Logger? log = null)
    {
        log?.Info($"kill: stop tree {target.Name} pid {target.Pid}, {target.Count} processes");
        return client.StopAsync(target, ct);
    }

    /// <summary>The command of <see cref="KillAsync"/>, for "Show details". Empty when the app sends nothing.</summary>
    public static string CommandPreview(int pid, DateTime? start, Node node)
    {
        if (node.Kind == NodeKind.Local) return $"taskkill /F /PID {pid}";
        if (start is not { } time) return "";
        var client = new SamplerAgentClient(node, new SshSamplerCommandRunner(n => new SshSamplerSession(n)));
        return client.Preview(SamplerAgentClient.KillArguments(pid, time));
    }

    private static async Task KillLocalAsync(int pid, CancellationToken ct)
    {
        var result = await new DefaultProcessRunner().RunAsync(new ProcessRequest(
            Executable: "taskkill",
            Arguments: new[] { "/F", "/PID", pid.ToString() },
            Timeout: TimeSpan.FromSeconds(10)
        ), ct).ConfigureAwait(false);
        if (result.Ok) return;
        var err = result.StdErr.Trim();
        if (err.Length == 0) err = result.StdOut.Trim();
        throw new InvalidOperationException(err.Length == 0
            ? $"taskkill exited {result.ExitCode}"
            : $"taskkill exited {result.ExitCode}: {err}");
    }
}
