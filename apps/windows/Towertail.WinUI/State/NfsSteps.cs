namespace Towertail.WinUI.State;

/// <summary>One step that the user can do to stop NFS resets.</summary>
public sealed record NfsStep(string Text, string? Command = null);

public static class NfsSteps
{
    /// <summary><paramref name="source"/> is <c>OrbStack</c> or the host name of an NFS server.</summary>
    public static IReadOnlyList<NfsStep> For(string source) => source == "OrbStack"
        ? new[]
        {
            new NfsStep("Restart OrbStack. This resets its NFS server.", "orb stop && orb start"),
            new NfsStep("If the resets come back, update OrbStack and save your work.", "brew upgrade --cask orbstack"),
        }
        : new[] { new NfsStep($"Check the NFS server {source} and the network to it.") };

    /// <summary>The commands of all steps, one line each.</summary>
    public static string Commands(string source)
        => string.Join("\n", For(source).Where(s => s.Command is not null).Select(s => s.Command));
}
