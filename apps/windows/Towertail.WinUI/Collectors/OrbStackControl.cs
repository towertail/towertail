using Towertail.WinUI.State;

namespace Towertail.WinUI.Collectors;

/// <summary>Restarts or updates OrbStack on a Mac over SSH.</summary>
public static class OrbStackControl
{
    // An SSH session can have a short PATH.
    private const string Restart = "for o in /usr/local/bin/orb /opt/homebrew/bin/orb \"$HOME/.orbstack/bin/orb\"; do [ -x \"$o\" ] && { \"$o\" stop && \"$o\" start; exit; }; done; echo 'OrbStack is not installed on this host' >&2; exit 127";
    // Exit code 3: Homebrew did not install OrbStack.
    private const string Update = "for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do \"$b\" list --cask orbstack >/dev/null 2>&1 && exec \"$b\" upgrade --cask orbstack; done; exit 3";

    public static async Task RunAsync(OrbStackAction action, ISamplerSession session, CancellationToken ct = default)
    {
        var script = action == OrbStackAction.Restart ? Restart : Update;
        var (code, _, error) = await session.RunAsync($"sh -c {SshDiskScanner.ShellQuote(script)}", ct);
        if (code == 3 && action == OrbStackAction.Update)
            throw new HostActionException("Update OrbStack in the OrbStack app.", HostActionFix.Retry);
        if (code != 0) throw new InvalidOperationException(error.Trim());
    }
}
