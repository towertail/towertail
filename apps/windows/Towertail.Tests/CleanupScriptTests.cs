using System.Diagnostics;
using System.Net;
using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class CleanupScriptTests
{
    private static readonly DateTime Now = new(2026, 10, 2, 9, 30, 0, DateTimeKind.Local);
    private static readonly Node Pc = Node.LocalWindows();

    private static Node Ssh(string user = "ubuntu")
        => new() { DisplayName = "web-1", Kind = NodeKind.Ssh, SshUser = user, SshHost = "web-1" };

    private static HashSet<string> All(DiskScanResult r) => r.Recommendations.Select(x => x.Id).ToHashSet();

    private static DiskScanResult WithCommand(string os, string command, bool elevated = false)
    {
        var result = ScanFixture.Result(os);
        var cmd = os == "windows" ? new DiskRecCmd(null, new[] { command }) : new DiskRecCmd(new[] { command }, null);
        return result with { Recs = new[] { result.Recommendations[0] with { Elevated = elevated, Cmd = cmd } } };
    }

    [Fact]
    public void PowerShellScriptForThisPc()
    {
        var result = ScanFixture.Result("windows");
        var script = new CleanupScript(result, Pc, All(result), Now);

        script.Shell.Should().Be(CleanupShell.PowerShell);
        script.NeedsPassword.Should().BeFalse();
        var text = script.Text;
        text.Should().StartWith("# Towertail runs this script on this PC.\n# 2026-10-02 09:30. ");
        text.Should().Contain("& {\nif ([System.Net.Dns]::GetHostName() -ne 'dev-windows') { Write-Host 'wrong host'; exit 1 }\n");
        text.Should().EndWith("if ($Error.Count -gt 0) { exit 1 }; exit 0\n}\n");
        foreach (var (rec, n) in script.Chosen.Select((r, i) => (r, i + 1)))
        {
            text.Should().Contain($"Write-Output '[{n}/{script.Count}] {rec.Label}'\n");
            foreach (var c in rec.Cmd.Pwsh!) text.Should().Contain(c);
        }
        text.Should().NotContain("rm -rf");
    }

    [Fact]
    public void BashScriptKeepsListOrder()
    {
        var result = ScanFixture.Result("linux");
        var script = new CleanupScript(result, Ssh(), All(result).Reverse().ToHashSet(), Now);

        script.Shell.Should().Be(CleanupShell.Bash);
        script.Chosen.Select(r => r.Id).Should().Equal(result.Recommendations.Select(r => r.Id));
        script.TotalBytes.Should().Be(result.Recommendations.Sum(r => r.Bytes));
        var text = script.Text;
        text.Should().StartWith("# Towertail runs this script on dev-linux over SSH.\n");
        text.Should().Contain("set -u\n[ \"$(hostname)\" = 'dev-linux' ] || { echo 'wrong host' >&2; exit 1; }\n");
        text.Should().EndWith("exit \"$rc\"\n");
        var positions = script.Chosen.Select(r => text.IndexOf("] " + r.Label, StringComparison.Ordinal)).ToList();
        positions.Should().BeInAscendingOrder().And.NotContain(-1);
    }

    [Theory]
    [InlineData("linux", "ubuntu", true)]
    [InlineData("darwin", "fritz", true)]
    [InlineData("linux", "root", false)]
    public void AnAdminItemOverSshNeedsThePasswordOfAUser(string os, string user, bool needed)
    {
        var result = WithCommand(os, "sudo rm -rf -- '/var/cache/x'", elevated: true);
        var script = new CleanupScript(result, Ssh(user), All(result), Now);

        script.NeedsPassword.Should().Be(needed);
        script.Text.Contains("sudo() { printf '%s\\n' \"$TT_PW\" | command sudo -k -S -p '' sh -c 'exec \"$@\" </dev/null' sh \"$@\"; }\n")
            .Should().Be(needed);
        script.Text.Contains("sudo true || exit 77\n").Should().Be(needed);
        script.Text.Should().Contain("sudo rm -rf -- '/var/cache/x' || rc=1\n");
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AnAdminItemOnThisPcRunsOnlyAsAdministrator(bool admin)
    {
        var result = WithCommand("windows", "Remove-Item -LiteralPath 'C:\\Windows\\Temp\\x'  # admin", elevated: true);
        var script = new CleanupScript(result, Pc, All(result), Now, admin: admin);

        script.Count.Should().Be(admin ? 1 : 0);
        script.Skipped.Should().HaveCount(admin ? 0 : 1);
        script.Text.Contains("Remove-Item").Should().Be(admin);
        script.Text.Contains("# Not included, needs admin rights: ").Should().Be(!admin);
    }

    [Fact]
    public void EmptySelectionIsAValidStub()
    {
        var result = ScanFixture.Result("linux");
        var script = new CleanupScript(result, Ssh(), new HashSet<string>(), Now);
        script.Chosen.Should().BeEmpty();
        script.TotalBytes.Should().Be(0);
        script.Text.Should().Contain("0 items, 0 B.\n# Select items to build the script.");
    }

    [Fact]
    public void QuotesInHostnameAreEscaped()
    {
        var linux = WithCommand("linux", "true") with { Hostname = "o'brien" };
        new CleanupScript(linux, Ssh(), All(linux), Now).Text.Should().Contain("= 'o'\\''brien' ]");
        var win = WithCommand("windows", "$null") with { Hostname = "o'brien" };
        new CleanupScript(win, Pc, All(win), Now).Text.Should().Contain("-ne 'o''brien')");
    }

    [Fact]
    public void UserItemsInPowerShell()
    {
        var result = ScanFixture.Result("windows");
        var script = new CleanupScript(result, Pc, new HashSet<string>(), Now,
            new[] { "C:\\Users\\dev\\Videos\\Captures", "C:\\Users\\dev\\Gone", "C:\\Users\\dev" });
        script.Mine.Select(i => i.Path).Should().Equal("C:\\Users\\dev\\Videos\\Captures", "C:\\Users\\dev");
        script.Count.Should().Be(2);
        script.TotalBytes.Should().Be(3_000_000_000 + result.Tree.B);
        script.Text.Should().Contain("\nRemove-Item -LiteralPath 'C:\\Users\\dev\\Videos\\Captures' -Recurse -Force\n");
        script.Text.Should().Contain("\nRemove-Item -LiteralPath 'C:\\Users\\dev' -Recurse -Force\n");
    }

    [Fact]
    public void UserItemsInBash()
    {
        var result = ScanFixture.Result("linux");
        var script = new CleanupScript(result, Ssh(), new HashSet<string>(), Now,
            new[] { "/home/dev/My Project's \"data\"", "/var/log" });
        script.Mine.Should().HaveCount(2);
        script.NeedsPassword.Should().BeFalse();
        script.Text.Should().Contain("\nrm -rf -- \"$HOME\"/'My Project'\\''s \"data\"' || rc=1\n");
        script.Text.Should().Contain("\nrm -rf -- '/var/log' || rc=1\n");
        var (code, _, err) = Run("bash", new[] { "-n" }, script.Text);
        code.Should().Be(0, err);
    }

    // The shells, when this machine has them, check the syntax, the guard and the sudo part.

    [Theory]
    [InlineData("linux")]
    [InlineData("darwin")]
    public void BashParsesTheScript(string os)
    {
        var result = ScanFixture.Result(os);
        var (code, _, err) = Run("bash", new[] { "-n" }, new CleanupScript(result, Ssh(), All(result), Now).Text);
        code.Should().Be(0, err);
    }

    // The fake sudo takes the password "good". The command that it runs reads stdin.
    [Theory]
    [InlineData("good", 0, true)]
    [InlineData("bad", 77, false)]
    public void TheSudoPartTestsThePasswordFirst(string password, int exit, bool ran)
    {
        var result = WithCommand("linux", "sudo sh -c 'cat; echo deleted'", elevated: true);
        var script = new CleanupScript(result, Ssh(), All(result), Now);
        var fakes = "hostname() { echo dev-linux; }\n"
            + "command() { IFS= read -r pw; [ \"$pw\" = good ] || return 1; shift 5; \"$@\"; }\n";

        var (code, output, _) = Run("bash", new[] { "-c", "IFS= read -r TT_PW; eval \"$(cat)\"" }, $"{password}\n{fakes}{script.Text}");

        code.Should().Be(exit);
        output.Contains("deleted").Should().Be(ran);
        output.Should().NotContain(password);
    }

    [Fact]
    public void BashGuardStopsOnOtherHost()
    {
        var result = WithCommand("linux", "echo deleted") with { Hostname = "no-such-host" };
        var (code, output, err) = Run("bash", Array.Empty<string>(), new CleanupScript(result, Ssh(), All(result), Now).Text);
        code.Should().Be(1);
        err.Should().Contain("wrong host");
        output.Should().NotContain("deleted");
    }

    [Fact]
    public void PowerShellParsesTheScript()
    {
        var result = ScanFixture.Result("windows");
        var text = new CleanupScript(result, Pc, All(result), Now).Text;
        const string check =
            "$e=$null; [void][System.Management.Automation.Language.Parser]::ParseInput([Console]::In.ReadToEnd(), [ref]$null, [ref]$e); " +
            "if ($e.Count) { $e | ForEach-Object { $_.Message }; exit 1 }";
        var (code, output, err) = Run("pwsh", new[] { "-NoProfile", "-NonInteractive", "-Command", check }, text);
        code.Should().Be(0, output + err);
    }

    [Theory]
    [InlineData(true, "Write-Output done", 0, "done")]
    [InlineData(true, "Remove-Item -LiteralPath 'C:\\no-such-item-tt'", 1, "[1/1]")]
    [InlineData(false, "Write-Output done", 1, "wrong host")]
    public void PowerShellRunsTheScriptFromStdin(bool sameHost, string command, int exit, string text)
    {
        var result = WithCommand("windows", command) with { Hostname = sameHost ? Dns.GetHostName() : "no-such-host" };
        var script = new CleanupScript(result, Pc, All(result), Now);

        var (code, output, err) = Run("powershell", CleanupRunPlan.LocalArguments.ToArray(), script.Text);

        code.Should().Be(exit, output + err);
        output.Should().Contain(text);
        if (!sameHost) output.Should().NotContain("done");
    }

    private static (int Code, string Out, string Err) Run(string shell, string[] args, string stdin)
    {
        var path = Find(shell);
        if (path is null) Assert.Skip($"{shell} is not on this machine");
        var psi = new ProcessStartInfo(path!)
        {
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
        };
        foreach (var a in args) psi.ArgumentList.Add(a);
        using var p = Process.Start(psi)!;
        var outTask = p.StandardOutput.ReadToEndAsync();
        var errTask = p.StandardError.ReadToEndAsync();
        p.StandardInput.Write(stdin);
        p.StandardInput.Close();
        if (!p.WaitForExit(60_000)) { p.Kill(true); throw new TimeoutException($"{shell} did not exit"); }
        return (p.ExitCode, outTask.Result, errTask.Result);
    }

    private static string? Find(string name)
    {
        var exts = OperatingSystem.IsWindows() ? new[] { ".exe", "" } : new[] { "" };
        foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
        foreach (var ext in exts)
        {
            var path = Path.Combine(dir, name + ext);
            if (File.Exists(path)) return path;
        }
        return null;
    }
}
