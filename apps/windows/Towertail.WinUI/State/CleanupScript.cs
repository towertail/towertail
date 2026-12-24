using System.Globalization;
using System.Text;

namespace Towertail.WinUI.State;

public enum CleanupShell { Bash, PowerShell }

/// <summary>
/// The cleanup script of one run: the selected recommendations of a scan, then the items that the user added.
/// It starts with a hostname guard and writes an <c>[n/m]</c> mark before each item. A failed item gives exit code 1.
/// </summary>
public sealed class CleanupScript
{
    /// <summary>A folder or file that the user added, with its size in the tree.</summary>
    public sealed record Item(string Path, long Bytes);

    // The password goes to sudo through a shell builtin, so that no process gets it as an argument.
    // The deleted command reads no stdin.
    private const string SudoFunction =
        "sudo() { printf '%s\\n' \"$TT_PW\" | command sudo -k -S -p '' sh -c 'exec \"$@\" </dev/null' sh \"$@\"; }";

    private readonly bool _local;

    public DiskScanResult Result { get; }
    /// <summary>The selected recommendations, in list order.</summary>
    public IReadOnlyList<DiskRec> Chosen { get; }
    /// <summary>The selected recommendations that need admin rights and are not in the run.</summary>
    public IReadOnlyList<DiskRec> Skipped { get; }
    /// <summary>The items that the user added. Paths that are not in the tree are left out.</summary>
    public IReadOnlyList<Item> Mine { get; }
    public CleanupShell Shell { get; }
    public long TotalBytes { get; }
    /// <summary>A sudo password goes before the script on stdin.</summary>
    public bool NeedsPassword { get; }
    public string Text { get; }

    /// <param name="node">The host that runs the script.</param>
    /// <param name="admin">False leaves out the items that need admin rights.</param>
    public CleanupScript(DiskScanResult result, Node node, IReadOnlySet<string> selected, DateTime now,
        IEnumerable<string>? mine = null, bool admin = true)
    {
        _local = node.Kind == NodeKind.Local;
        Result = result;
        Shell = result.IsWindows ? CleanupShell.PowerShell : CleanupShell.Bash;
        var picked = result.Recommendations.Where(r => selected.Contains(r.Id)).ToList();
        Skipped = picked.Where(r => !admin && NeedsAdmin(r)).ToList();
        Chosen = picked.Except(Skipped).ToList();
        Mine = (mine ?? Array.Empty<string>())
            .Select(p => result.NamesOf(p) is { } names && result.Tree.NodeAt(names) is { } n ? new Item(p, n.B) : null)
            .OfType<Item>().ToList();
        TotalBytes = Chosen.Sum(r => r.Bytes) + Mine.Sum(i => i.Bytes);
        NeedsPassword = Shell == CleanupShell.Bash && node.SshUser != "root" && Chosen.Any(NeedsAdmin);
        Text = Build(now);
    }

    public int Count => Chosen.Count + Mine.Count;

    public static bool NeedsAdmin(DiskRec r)
        => r.Elevated || r.Cmd.Sh?.Any(c => c.StartsWith("sudo ", StringComparison.Ordinal)) == true;

    private string Build(DateTime now)
    {
        var sb = new StringBuilder();
        var ps = Shell == CleanupShell.PowerShell;
        var host = ps ? PsQuote(Result.Hostname) : ShQuote(Result.Hostname);
        var stamp = now.ToLocalTime().ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture);
        void Line(string text) => sb.Append(text).Append('\n');

        Line(_local ? "# Towertail runs this script on this PC." : $"# Towertail runs this script on {Result.Hostname} over SSH.");
        Line($"# {stamp}. {Count} {(Count == 1 ? "item" : "items")}, {DiskSize.Format(TotalBytes)}.");
        foreach (var r in Skipped) Line($"# Not included, needs admin rights: {r.Label}");
        if (Count == 0)
        {
            Line("# Select items to build the script.");
            return sb.ToString();
        }

        var steps = Chosen.Select(r => (r.Label, Commands: (ps ? r.Cmd.Pwsh : r.Cmd.Sh) ?? Array.Empty<string>()))
            .Concat(Mine.Select(i => (Label: Result.DisplayPath(i.Path), Commands: (IReadOnlyList<string>)new[]
            {
                ps ? $"Remove-Item -LiteralPath {PsQuote(i.Path)} -Recurse -Force" : $"rm -rf -- {ShPath(i.Path)}",
            })))
            .Select((step, n) => (Mark: $"[{n + 1}/{Count}] {step.Label}", step.Commands));
        if (ps)
        {
            // No blank lines in the block: a console reader can end it early there.
            Line("& {");
            // The DNS host name, as the sampler reports it. COMPUTERNAME is cut to 15 characters.
            Line($"if ([System.Net.Dns]::GetHostName() -ne {host}) {{ Write-Host 'wrong host'; exit 1 }}");
            Line("$Error.Clear()");
            foreach (var (mark, commands) in steps)
            {
                Line($"Write-Output {PsQuote(mark)}");
                foreach (var c in commands) Line(c);
            }
            Line("if ($Error.Count -gt 0) { exit 1 }; exit 0");
            Line("}");
        }
        else
        {
            if (NeedsPassword) Line(SudoFunction);
            Line("set -u");
            Line($"[ \"$(hostname)\" = {host} ] || {{ echo 'wrong host' >&2; exit 1; }}");
            // A bad password stops the script before the first delete.
            if (NeedsPassword) Line("sudo true || exit 77");
            Line("rc=0");
            foreach (var (mark, commands) in steps)
            {
                Line($"echo {ShQuote(mark)}");
                foreach (var c in commands) Line(c + " || rc=1");
            }
            Line("exit \"$rc\"");
        }
        return sb.ToString();
    }

    private bool IsBelowHome(string path)
        => Result.Home.Length > 0 && path.StartsWith(Result.Home + Result.Separator, StringComparison.Ordinal);

    // "$HOME"/'rest' below home, so that the line is easy to read.
    private string ShPath(string path)
        => IsBelowHome(path) ? "\"$HOME\"/" + ShQuote(path[(Result.Home.Length + 1)..]) : ShQuote(path);

    private static string ShQuote(string s) => "'" + s.Replace("'", "'\\''") + "'";

    private static string PsQuote(string s) => "'" + s.Replace("'", "''") + "'";
}
