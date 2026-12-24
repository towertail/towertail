using System.Net.Sockets;
using Renci.SshNet.Common;
using Towertail.WinUI.Collectors;

namespace Towertail.WinUI.State;

/// <summary>The texts of one action on a host.</summary>
public sealed record HostActionCopy(
    string Title, string Text, string Approve, string Running, string Done, string Failed)
{
    public string Cancel { get; init; } = "Not now";
    /// <summary>The commands. They show only behind "Show details".</summary>
    public string Details { get; init; } = "";
    public string DoneText { get; init; } = "";
    /// <summary>Null gives the general connect texts.</summary>
    public string? ConnectTitle { get; init; }
    public string? ConnectText { get; init; }

    /// <summary>The server switch and the sampler switch for disk scans.</summary>
    public static HostActionCopy AllowScans(Node node)
    {
        var host = node.DisplayName;
        var command = SamplerLifecycle.AllowDiskScanCommand(true);
        return new HostActionCopy($"Allow disk scans on {host}?",
            "Towertail connects over SSH and turns on disk scans. A scan reads only names and sizes. It changes no files.",
            "Allow and scan", $"Turning on disk scans on {host}", $"Disk scans are on. Scanning {host}",
            $"Could not turn on disk scans on {host}")
        {
            Details = node.HasSsh ? $"ssh {node.SshUser}@{node.SshHost}\n{command}" : command,
            DoneText = "You can use the other tabs during the scan.",
            ConnectText = $"This PC has no SSH connection to {host}. Add the connection one time. Then Towertail turns on disk scans for you.",
        };
    }

    public static HostActionCopy Cleanup(Node node, CleanupScript script)
    {
        var host = node.DisplayName;
        var items = script.Count == 1 ? "1 item" : $"{script.Count} items";
        var size = DiskSize.Format(script.TotalBytes);
        return new HostActionCopy($"Delete {items} on {host}?", "", $"Delete {size}",
            $"Deleting on {host}", $"{size} deleted on {host}", $"The cleanup on {host} did not complete")
        {
            Cancel = "Cancel",
            DoneText = "Towertail scans the folder again.",
        };
    }

    public static HostActionCopy FreeDocker(Node node, string size)
    {
        var host = node.DisplayName;
        return new HostActionCopy($"Free up Docker space on {host}?", "", $"Free {size}",
            $"Freeing Docker space on {host}", $"Docker space is free on {host}", $"Could not free Docker space on {host}")
        {
            Cancel = "Cancel",
            DoneText = "The Docker card changes with the next sample.",
        };
    }

    public static HostActionCopy OrbStack(Node node, OrbStackAction action)
    {
        var host = node.DisplayName;
        var restart = action == OrbStackAction.Restart;
        var command = restart ? "orb stop && orb start" : "brew upgrade --cask orbstack";
        var copy = restart
            ? new HostActionCopy($"Restart OrbStack on {host}?",
                "This resets its NFS server and stops its containers for a short time.", "Restart OrbStack",
                $"Restarting OrbStack on {host}", $"OrbStack restarted on {host}", $"Could not restart OrbStack on {host}")
            : new HostActionCopy($"Update OrbStack on {host}?",
                "Save your work first. The update can stop its containers.", "Update OrbStack",
                $"Updating OrbStack on {host}", $"OrbStack is up to date on {host}", $"Could not update OrbStack on {host}");
        return copy with
        {
            Cancel = "Cancel",
            Details = node.HasSsh ? $"ssh {node.SshUser}@{node.SshHost}\n{command}" : command,
        };
    }

    public static HostActionCopy SshKey(Node node)
    {
        var host = node.DisplayName;
        return new HostActionCopy($"Set up an SSH key for {host}?",
            $"Towertail makes a key on this PC, adds it to {host} and tests the connection. Your password is necessary one time.",
            "Set up key", $"Setting up the SSH key for {host}", $"The SSH key is set up for {host}",
            $"Could not set up the SSH key for {host}")
        {
            Cancel = "Cancel",
            Details = $"ssh-keygen -t ed25519\nThen Towertail adds the public key to authorized_keys on {host}.",
            DoneText = "Towertail signs in with the key from now on.",
        };
    }

    public static HostActionCopy UpdateSampler(Node node)
    {
        var host = node.DisplayName;
        return new HostActionCopy($"{host} needs a newer sampler for this",
            "Towertail installs it over SSH. This takes a few seconds.", "Update sampler",
            $"Updating the sampler on {host}", $"The sampler on {host} is up to date",
            $"Could not update the sampler on {host}");
    }

    /// <summary>The stop of a process or of an AI session.</summary>
    public static HostActionCopy Stop(string name, Node node, string text, string approve, string details)
    {
        var host = node.DisplayName;
        return new HostActionCopy($"Stop {name} on {host}?", text, approve,
            $"Stopping {name} on {host}", $"{name} stopped on {host}", $"Could not stop {name} on {host}")
        {
            Cancel = "Cancel",
            Details = details,
            ConnectTitle = $"Connect to {host} to stop {name}",
            ConnectText = $"This PC has no SSH connection to {host}. Add it one time. Then Towertail continues.",
        };
    }
}

/// <summary>The button that repairs a failed action.</summary>
public enum HostActionFix { Retry, Connect, ChangeSshUser, UpdateSampler, SetUpKey, UsePassword }

/// <summary>Why an action failed, as a reason and a fix.</summary>
public sealed class HostActionException(string reason, HostActionFix fix, string output = "") : Exception(reason)
{
    public HostActionFix Fix { get; } = fix;
    /// <summary>The text of the host. It shows only behind "Show the output".</summary>
    public string Output { get; } = output;

    /// <summary>The one map from SSH, permission and old sampler errors.</summary>
    public static HostActionException From(Exception error, Node node)
    {
        var host = node.DisplayName;
        if (error is AgentClientException { InnerException: { } inner }) error = inner;
        var text = error.Message;
        switch (error)
        {
            case HostActionException known:
                return known;
            case Backend.RemoteException remote:
                return new(Backend.RemoteException.ErrorText(remote.Body), HostActionFix.Retry);
            case SshConnectionFactory.NoCredentialException or SshAuthenticationException:
                return node.AuthMethod == AuthMethod.Password
                    ? new($"{host} does not accept the password.", HostActionFix.UsePassword, text)
                    : new("Set up a new key, or sign in with a password.", HostActionFix.SetUpKey, text);
            case SshConnectionFactory.HostKeyMismatchException or SshConnectionFactory.HostKeyRejectedException:
                return new($"The host key of {host} is not the saved key. Towertail did not connect.", HostActionFix.Retry, text);
            case SocketException or SshConnectionException or SshOperationTimeoutException:
                return new($"Towertail could not connect to {host} over SSH.", HostActionFix.Retry, text);
        }
        if (error is AgentClientException { Reason: AgentClientError.SamplerTooOld } || SamplerAgentClient.IsUnknownCommand(text))
            return new("Towertail installs it over SSH. This takes a few seconds.", HostActionFix.UpdateSampler, text);
        if (node.Kind == NodeKind.Ssh && node.SshUser != "root" && (Has("permission denied") || Has("operation not permitted")))
        {
            var what = Has("sampler") || Has(".towertail")
                ? $"The sampler on {host} belongs to root, and Towertail connects as {node.SshUser}."
                : $"Towertail connects as {node.SshUser}, and {node.SshUser} does not have permission to do this on {host}.";
            return new($"{what} Connect as root to change it.", HostActionFix.ChangeSshUser, text);
        }
        return new(text, HostActionFix.Retry);

        bool Has(string part) => text.Contains(part, StringComparison.OrdinalIgnoreCase);
    }
}

public enum HostActionPhase { Ask, Connect, Running, Done, Failed }

/// <summary>
/// One action on a host: ask, connect when there is no SSH, run, and the result.
/// The view calls it on the UI thread.
/// </summary>
/// <param name="update">Updates the sampler before the action runs again.</param>
public sealed class HostActionModel(Node node, HostActionCopy copy, Func<Node, Task> run, Func<Node, Task>? update = null)
{
    public HostActionCopy Copy => copy;
    /// <summary>The host. A new SSH connection replaces it.</summary>
    public Node Node { get; private set; } = node;
    public HostActionPhase Phase { get; private set; }
    /// <summary>Set in <see cref="HostActionPhase.Failed"/>.</summary>
    public HostActionException? Error { get; private set; }

    /// <summary>The newest progress text of the run, or null.</summary>
    public string? Step { get; private set; }

    public event Action? Changed;

    public void Report(string step)
    {
        Step = step;
        Changed?.Invoke();
    }

    /// <summary>The approval of the user. It also repeats a failed action.</summary>
    public async Task ApproveAsync()
    {
        if (Phase == HostActionPhase.Running) return;
        if (Node.Kind != NodeKind.Local && !Node.HasSsh)
        {
            Move(HostActionPhase.Connect);
            return;
        }
        var old = Error?.Fix == HostActionFix.UpdateSampler;
        Error = null;
        Step = null;
        Move(HostActionPhase.Running);
        try
        {
            if (old && update is not null) await update(Node);
            await run(Node);
            Move(HostActionPhase.Done);
        }
        catch (Exception ex)
        {
            Error = HostActionException.From(ex, Node);
            Move(HostActionPhase.Failed);
        }
    }

    /// <summary>The connect dialog saved an SSH connection. The action continues.</summary>
    public Task ConnectedAsync(Node connected)
    {
        Node = connected;
        return ApproveAsync();
    }

    private void Move(HostActionPhase phase)
    {
        Phase = phase;
        Changed?.Invoke();
    }
}
