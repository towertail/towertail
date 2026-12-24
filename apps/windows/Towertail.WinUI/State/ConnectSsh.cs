using Towertail.WinUI.Collectors;

namespace Towertail.WinUI.State;

/// <summary>
/// Adds or changes the SSH connection of a host. It saves only after the sign-in works,
/// and for a Cloud host only when it is the same computer.
/// </summary>
/// <param name="open">A session with the password, or with the saved one for null. The action gets an accepted host key.</param>
/// <param name="cloudMachineId">Null for a host that does not report to Cloud.</param>
public sealed class ConnectSshModel(
    Node node,
    Func<Node, string?, Action<string>, ISamplerSession> open,
    Func<Task<string?>>? cloudMachineId,
    Action<Node, string?> save)
{
    private Node? _pending;
    private string? _password;

    public HostActionException? Error { get; private set; }
    /// <summary>The host name to compare, when the machine ids cannot be compared.</summary>
    public string? HostNameToConfirm { get; private set; }

    /// <summary>The saved host, or null when there is an error or a question.</summary>
    public async Task<Node?> SubmitAsync(string user, string host, int? port, AuthMethod auth, string password)
    {
        Error = null;
        HostNameToConfirm = null;
        host = host.Trim();
        var next = node with
        {
            Kind = NodeKind.Ssh,
            SshUser = user.Trim(),
            SshHost = host,
            SshPort = port,
            AuthMethod = auth,
            // A new address drops the saved host key.
            KnownHostFingerprint = host == node.SshHost && port == node.SshPort ? node.KnownHostFingerprint : null,
        };
        _password = auth == AuthMethod.Password && password.Length > 0 ? password : null;
        try
        {
            string? accepted = null;
            await using var session = open(next, _password, fingerprint => accepted = fingerprint);
            var (_, name, _) = await session.RunAsync("hostname");
            if (accepted is not null) next = next with { KnownHostFingerprint = accepted };
            if (cloudMachineId is not null)
            {
                var expected = await cloudMachineId();
                var found = await new SamplerLifecycle(session).MachineIdAsync();
                if (string.IsNullOrEmpty(expected) || found is null)
                {
                    _pending = next;
                    HostNameToConfirm = name.Trim();
                    return null;
                }
                if (found != expected)
                {
                    Error = new HostActionException("This is a different computer", HostActionFix.Retry);
                    return null;
                }
            }
            return Saved(next);
        }
        catch (Exception ex)
        {
            Error = HostActionException.From(ex, next);
            return null;
        }
    }

    /// <summary>The user says that the host name is the correct computer.</summary>
    public Node? Confirm() => _pending is { } p ? Saved(p) : null;

    private Node Saved(Node next)
    {
        if (next.Cloud is null && node.IsCloud) next = next with { Cloud = new CloudLink(DateTime.UtcNow) };
        save(next, _password);
        return next;
    }
}
