namespace Towertail.WinUI.State;

/// <summary>What Towertail can do with OrbStack on a host.</summary>
public enum OrbStackAction { Restart, Update }

/// <summary>One step that stops NFS resets. A step with an action has a button.</summary>
public sealed record NfsStep(string Text, OrbStackAction? Action = null);

public static class NfsSteps
{
    /// <summary><paramref name="source"/> is <c>OrbStack</c> or the host name of an NFS server.</summary>
    public static IReadOnlyList<NfsStep> For(string source) => source == "OrbStack"
        ? new[]
        {
            new NfsStep("Restart OrbStack. This resets its NFS server and stops its containers for a short time.", OrbStackAction.Restart),
            new NfsStep("If the resets come back, update OrbStack. Save your work first.", OrbStackAction.Update),
        }
        : new[] { new NfsStep($"Check the NFS server {source} and the network to it.") };
}
