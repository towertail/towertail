using System.Text;
using System.Text.RegularExpressions;
using Towertail.WinUI.Collectors;

namespace Towertail.WinUI.State;

/// <summary>What the dialog shows and the runner runs. The password is not part of it.</summary>
public sealed record CleanupRunPlan(Node Node, CleanupScript Script)
{
    private const string SudoCommand = """sh -c 'IFS= read -r TT_PW; eval "$(cat)"'""";

    // Reads all of stdin as UTF-8, then runs it. It has no $, so each SSH shell of Windows reads it the same.
    private const string Loader =
        "[Console]::InputEncoding = [Console]::OutputEncoding = [Text.UTF8Encoding]::new(); [Console]::In.ReadToEnd() | Invoke-Expression";

    /// <summary>The arguments of PowerShell on this PC.</summary>
    public static readonly IReadOnlyList<string> LocalArguments = ["-NoProfile", "-NonInteractive", "-Command", Loader];

    /// <summary>The remote command. The script goes on stdin.</summary>
    public string Command => Script.Shell == CleanupShell.PowerShell
        ? $"powershell -NoProfile -NonInteractive -Command \"{Loader}\""
        : Script.NeedsPassword ? SudoCommand : "sh -s";

    public string Preview => Node.Kind == NodeKind.Local
        ? Script.Text
        : $"{Node.SshCommand} {SshDiskScanner.ShellQuote(Command)}\n\n{Script.Text}";
}

/// <summary>Runs a cleanup script on this PC or over SSH.</summary>
public sealed partial class CleanupRunner(Func<Node, ISamplerSession> open, IProcessRunner local)
{
    private const int BadPassword = 77;
    private const int OutputTail = 4000;

    /// <summary>A failure throws a <see cref="HostActionException"/>.</summary>
    /// <param name="step">Gets the <c>[n/m]</c> mark of the item that starts.</param>
    public async Task RunAsync(CleanupRunPlan plan, string? password, IProgress<string>? step = null, CancellationToken ct = default)
    {
        var needsPassword = plan.Script.NeedsPassword;
        if (needsPassword && password?.AsSpan().ContainsAny('\r', '\n') == true)
            throw new HostActionException("The password cannot contain a line break.", HostActionFix.Retry);
        var stdin = needsPassword ? $"{password}\n{plan.Script.Text}" : plan.Script.Text;
        void Read(string line)
        {
            if (Mark().IsMatch(line)) step?.Report(line);
        }

        int code;
        string output;
        try
        {
            if (plan.Node.Kind == NodeKind.Local)
            {
                var done = await local.RunAsync(
                    new ProcessRequest("powershell", CleanupRunPlan.LocalArguments, Stdin: stdin, OnLine: Read), ct).ConfigureAwait(false);
                (code, output) = (done.ExitCode, done.StdOut + done.StdErr);
            }
            else
            {
                await using var session = open(plan.Node);
                var done = await session.RunAsync(plan.Command, Encoding.UTF8.GetBytes(stdin), Read, ct).ConfigureAwait(false);
                (code, output) = (done.Code, done.Out + done.Err);
            }
        }
        catch (OperationCanceledException)
        {
            throw new HostActionException("The run stopped. A command that already started can continue to its end.", HostActionFix.Retry);
        }
        if (code == 0) return;

        output = output.Trim();
        var reason = code == BadPassword && needsPassword ? "The password is not correct. Nothing was deleted."
            : output.Contains("wrong host") ? "This computer is not the computer of the scan. Nothing was deleted."
            : "Some items were not deleted.";
        throw new HostActionException(reason, HostActionFix.Retry, output[Math.Max(0, output.Length - OutputTail)..]);
    }

    [GeneratedRegex(@"^\[\d+/\d+\] ")]
    private static partial Regex Mark();
}
