using System.Text;
using Renci.SshNet;
using Towertail.WinUI.State;

namespace Towertail.WinUI.Collectors;

/// <summary>The commands that <see cref="SamplerLifecycle"/> and a cleanup need on a host. Tests use a fake.</summary>
public interface ISamplerSession : IAsyncDisposable
{
    /// <summary>Runs a shell command. A failed command gives a non-zero code, not an exception.</summary>
    Task<(int Code, string Out, string Err)> RunAsync(string command, CancellationToken ct = default);

    /// <summary>Runs a command with <paramref name="stdin"/> as its input.</summary>
    /// <param name="onLine">Gets each line of stdout while the command runs.</param>
    Task<(int Code, string Out, string Err)> RunAsync(
        string command, byte[] stdin, Action<string>? onLine = null, CancellationToken ct = default);

    /// <summary>Writes a file. An existing file keeps its mode.</summary>
    Task PutAsync(Stream data, string remotePath, CancellationToken ct = default);
}

/// <summary>An SSH session with the host-key prompt of the app. It connects at the first call.</summary>
/// <param name="password">Null reads the saved password of the node.</param>
public sealed class SshSamplerSession(
    Node node, HostKeyPrompt? hostKeyPrompt = null, Action<Guid, string>? onTrust = null, Func<Guid, string?>? password = null)
    : ISamplerSession
{
    private SshClient? _ssh;
    private SftpClient? _sftp;

    public Task<(int Code, string Out, string Err)> RunAsync(string command, CancellationToken ct = default)
        => Task.Run(() =>
        {
            ct.ThrowIfCancellationRequested();
            _ssh ??= SshConnectionFactory.Connect(node, hostKeyPrompt, Trust, password);
            var cmd = _ssh.CreateCommand(command);
            cmd.Execute();
            return (cmd.ExitStatus ?? -1, cmd.Result, cmd.Error);
        }, ct);

    public Task<(int Code, string Out, string Err)> RunAsync(
        string command, byte[] stdin, Action<string>? onLine = null, CancellationToken ct = default)
        => Task.Run(async () =>
        {
            ct.ThrowIfCancellationRequested();
            var ssh = _ssh ??= SshConnectionFactory.Connect(node, hostKeyPrompt, Trust, password);
            // A cancel closes the connection, which ends each read.
            using var stop = ct.Register(ssh.Dispose);
            var output = new StringBuilder();
            try
            {
                using var cmd = ssh.CreateCommand(command);
                var execute = cmd.ExecuteAsync(CancellationToken.None);
                await using (var input = cmd.CreateInputStream())
                    await input.WriteAsync(stdin, ct).ConfigureAwait(false);
                using var lines = new StreamReader(cmd.OutputStream);
                while (await lines.ReadLineAsync(CancellationToken.None).ConfigureAwait(false) is { } line)
                {
                    output.Append(line).Append('\n');
                    onLine?.Invoke(line);
                }
                await execute.ConfigureAwait(false);
                ct.ThrowIfCancellationRequested();
                return (cmd.ExitStatus ?? -1, output.ToString(), cmd.Error);
            }
            catch (Exception) when (ct.IsCancellationRequested) { throw new OperationCanceledException(ct); }
        }, ct);

    public Task PutAsync(Stream data, string remotePath, CancellationToken ct = default)
        => Task.Run(() =>
        {
            ct.ThrowIfCancellationRequested();
            _sftp ??= SshConnectionFactory.ConnectSftp(node, hostKeyPrompt, Trust, password);
            _sftp.UploadFile(data, remotePath, canOverride: true);
        }, ct);

    private Action<string>? Trust => onTrust is null ? null : fp => onTrust(node.Id, fp);

    public ValueTask DisposeAsync()
    {
        _ssh?.Dispose();
        _sftp?.Dispose();
        return ValueTask.CompletedTask;
    }
}
