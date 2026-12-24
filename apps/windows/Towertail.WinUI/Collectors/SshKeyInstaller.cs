using System.ComponentModel;
using System.Text.RegularExpressions;
using Renci.SshNet;
using Renci.SshNet.Common;
using Towertail.WinUI.State;

namespace Towertail.WinUI.Collectors;

/// <summary>Makes the SSH key of this PC, adds it to a host and tests it. It never overwrites a key.</summary>
/// <param name="open">Opens a session. The password is null for a sign-in with the key.</param>
public sealed partial class SshKeyInstaller(IProcessRunner local, Func<Node, string?, ISamplerSession> open, string? sshDir = null)
{
    private readonly string _key = Path.Combine(
        sshDir ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".ssh"), "id_ed25519");

    [GeneratedRegex(@"^(?:ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9-]+) (?<data>[A-Za-z0-9+/]+={0,3})(?: [^\r\n]*)?\z")]
    private static partial Regex KeyLine();

    /// <summary>Returns the public key line. It makes the key only when there is none.</summary>
    public async Task<string> EnsureKeyAsync(CancellationToken ct = default)
    {
        var publicKey = _key + ".pub";
        if (File.Exists(_key))
        {
            try { using var parsed = new PrivateKeyFile(_key); }
            catch (SshPassPhraseNullOrEmptyException)
            {
                throw new HostActionException("The SSH key of this PC has a passphrase. Towertail cannot use it.", HostActionFix.UsePassword);
            }
        }
        // Some SSH agents keep only the public key on disk.
        else if (File.Exists(publicKey))
        {
            throw new HostActionException("This PC has a public SSH key with no private key. Towertail does not replace it.", HostActionFix.UsePassword);
        }
        else
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_key)!);
            await KeygenAsync(ct, "-q", "-t", "ed25519", "-N", "", "-f", _key);
        }
        var line = File.Exists(publicKey) ? await File.ReadAllTextAsync(publicKey, ct) : await KeygenAsync(ct, "-y", "-f", _key);
        return line.Trim();
    }

    /// <summary>Signs in with the password and adds the public key, if the host does not have it.</summary>
    public async Task InstallAsync(Node node, string password, CancellationToken ct = default)
    {
        var line = await EnsureKeyAsync(ct);
        if (KeyLine().Match(line) is not { Success: true } key)
            throw new HostActionException("The public SSH key of this PC is not valid.", HostActionFix.UsePassword);
        // A file with no last line break gets one first.
        var script = "umask 077; mkdir -p ~/.ssh && f=~/.ssh/authorized_keys && touch \"$f\" && "
            + $"if ! grep -qF -- {SshDiskScanner.ShellQuote(key.Groups["data"].Value)} \"$f\"; then "
            + $"[ -z \"$(tail -c 1 \"$f\")\" ] || echo >> \"$f\"; printf '%s\\n' {SshDiskScanner.ShellQuote(line)} >> \"$f\"; fi";
        try
        {
            await using var session = open(node with { AuthMethod = AuthMethod.Password }, password);
            var (code, _, error) = await session.RunAsync($"sh -c {SshDiskScanner.ShellQuote(script)}", ct);
            if (code != 0) throw new InvalidOperationException(error.Trim());
        }
        catch (SshAuthenticationException)
        {
            throw new HostActionException($"{node.DisplayName} does not accept the password.", HostActionFix.Retry);
        }
    }

    /// <summary>A new connection with the key only.</summary>
    public async Task TestAsync(Node node, CancellationToken ct = default)
    {
        try
        {
            await using var session = open(node with { AuthMethod = AuthMethod.Key }, null);
            var (code, _, error) = await session.RunAsync("true", ct);
            if (code != 0) throw new InvalidOperationException(error.Trim());
        }
        catch (SshAuthenticationException)
        {
            throw new HostActionException($"{node.DisplayName} has the key, but does not accept it for the sign-in.", HostActionFix.UsePassword);
        }
    }

    private async Task<string> KeygenAsync(CancellationToken ct, params string[] arguments)
    {
        try
        {
            // An empty stdin ends each prompt.
            var result = await local.RunAsync(new ProcessRequest("ssh-keygen.exe", arguments, Stdin: ""), ct);
            return result.Ok ? result.StdOut : throw new InvalidOperationException(result.StdErr.Trim());
        }
        catch (Win32Exception)
        {
            throw new HostActionException("This PC has no OpenSSH client", HostActionFix.UsePassword);
        }
    }
}
