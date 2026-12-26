using Renci.SshNet;
using Renci.SshNet.Common;
using Towertail.WinUI.State;

namespace Towertail.WinUI.Collectors;

/// <summary>
/// Runs a remote <c>towertail-sampler</c> over SSH via SSH.NET. Replaces the
/// earlier <c>ssh.exe</c> shell-out so password auth + host-key pinning work
/// natively on Windows without OpenSSH client assumptions.
/// </summary>
public sealed class SshSamplerInvoker : ISamplerInvoker
{
    private readonly Node _node;
    private readonly string _remotePath;
    private readonly HostKeyPrompt? _hostKeyPrompt;
    private readonly Action<Guid, string>? _onTrust;

    public const string DefaultRemotePath = "~/.towertail/towertail-sampler";

    public SshSamplerInvoker(
        Node node,
        string? remotePath = null,
        HostKeyPrompt? hostKeyPrompt = null,
        Action<Guid, string>? onTrust = null)
    {
        _node = node;
        _remotePath = remotePath ?? DefaultRemotePath;
        _hostKeyPrompt = hostKeyPrompt;
        _onTrust = onTrust;
    }

    /// <summary>Limit for one remote command. The connect has its own 15 s limit.</summary>
    public static readonly TimeSpan CommandTimeout = TimeSpan.FromSeconds(20);
    /// <summary>Limit for one whole poll: connect, run and read.</summary>
    public static readonly TimeSpan PollDeadline = TimeSpan.FromSeconds(25);

    public Task<Sample> RunOnceAsync(CancellationToken ct = default)
        => WithDeadline(Task.Run(() =>
        {
            using var client = Connect();
            using var cmd = client.CreateCommand($"{_remotePath} --once");
            cmd.CommandTimeout = CommandTimeout;
            var result = cmd.Execute();
            if (cmd.ExitStatus != 0)
                throw new InvalidOperationException($"sampler exit {cmd.ExitStatus}: {cmd.Error.Trim()}");
            return SampleCodec.Decode(result);
        }, ct), PollDeadline, ct);

    /// <summary>
    /// Waits for the poll at most <paramref name="deadline"/>. All timeouts
    /// become one <see cref="TimeoutException"/> with the message "timeout",
    /// so the collector reports the same reason as the Mac app.
    /// </summary>
    public static async Task<T> WithDeadline<T>(Task<T> work, TimeSpan deadline, CancellationToken ct)
    {
        try
        {
            return await work.WaitAsync(deadline, ct).ConfigureAwait(false);
        }
        catch (Exception e) when (e is TimeoutException or SshOperationTimeoutException)
        {
            // The abandoned poll ends on its own at CommandTimeout.
            _ = work.ContinueWith(t => _ = t.Exception, TaskScheduler.Default);
            throw new TimeoutException("timeout", e);
        }
    }

    private SshClient Connect() => SshConnectionFactory.Connect(
        _node,
        hostKeyPrompt: _hostKeyPrompt,
        onTrust: _onTrust is null ? null : fp => _onTrust(_node.Id, fp));
}
