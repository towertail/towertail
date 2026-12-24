using System.ComponentModel;
using System.Diagnostics;
using FluentAssertions;
using Renci.SshNet.Common;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class SshKeyInstallerTests : IDisposable
{
    private const string Line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample me@pc";

    private readonly string _dir = Directory.CreateTempSubdirectory("tt-key-").FullName;
    private readonly FakeSamplerSession _session = new();
    private readonly List<(AuthMethod Auth, string? Password)> _opened = [];
    private static readonly Node Web = new() { DisplayName = "web-1", Kind = NodeKind.Ssh, SshUser = "ubuntu", SshHost = "web-1" };

    public void Dispose() => Directory.Delete(_dir, recursive: true);

    /// <summary>A fake <c>ssh-keygen</c>. It writes the public key file.</summary>
    private sealed class FakeKeygen(Action? onRun = null) : IProcessRunner
    {
        public Task<ProcessResult> RunAsync(ProcessRequest request, CancellationToken ct = default)
        {
            onRun?.Invoke();
            var key = request.Arguments[^1];
            File.WriteAllText(key, "private");
            File.WriteAllText(key + ".pub", Line + "\n");
            return Task.FromResult(new ProcessResult(0, "", ""));
        }

        public Task<IStreamingProcess> StartStreamingAsync(ProcessRequest request, CancellationToken ct = default)
            => throw new NotSupportedException();
    }

    private SshKeyInstaller Installer(IProcessRunner? local = null) => new(local ?? new FakeKeygen(), (node, password) =>
    {
        _opened.Add((node.AuthMethod, password));
        return _session;
    }, _dir);

    private byte[] PrivateKey => File.ReadAllBytes(Path.Combine(_dir, "id_ed25519"));

    // The real ssh-keygen. Windows has it in the OpenSSH client.
    [Fact]
    public async Task MakesAKeyOneTimeAndKeepsIt()
    {
        var installer = Installer(new DefaultProcessRunner());

        var first = await installer.EnsureKeyAsync();
        var key = PrivateKey;
        var second = await installer.EnsureKeyAsync();

        first.Should().StartWith("ssh-ed25519 ").And.Be(second);
        PrivateKey.Should().Equal(key);
    }

    [Fact]
    public async Task KeepsAKeyWithAPassphrase()
    {
        var path = Path.Combine(_dir, "id_ed25519");
        await new DefaultProcessRunner().RunAsync(new ProcessRequest(
            "ssh-keygen.exe", ["-q", "-t", "ed25519", "-N", "secret phrase", "-f", path], Stdin: ""));
        var key = PrivateKey;

        var run = () => Installer().EnsureKeyAsync();

        (await run.Should().ThrowAsync<HostActionException>()).Which.Fix.Should().Be(HostActionFix.UsePassword);
        PrivateKey.Should().Equal(key);
    }

    [Fact]
    public async Task DoesNotReplaceAPublicKeyWithNoPrivateKey()
    {
        File.WriteAllText(Path.Combine(_dir, "id_ed25519.pub"), "ssh-ed25519 AAAAother");

        var run = () => Installer(new FakeKeygen(() => Assert.Fail("ssh-keygen ran"))).EnsureKeyAsync();

        (await run.Should().ThrowAsync<HostActionException>()).Which.Fix.Should().Be(HostActionFix.UsePassword);
    }

    [Fact]
    public async Task APcWithNoOpenSshGetsThePasswordChoice()
    {
        var run = () => Installer(new FakeKeygen(() => throw new Win32Exception(2))).EnsureKeyAsync();

        (await run.Should().ThrowAsync<HostActionException>().WithMessage("This PC has no OpenSSH client"))
            .Which.Fix.Should().Be(HostActionFix.UsePassword);
    }

    [Fact]
    public async Task InstallSignsInWithThePasswordAndTestsWithTheKey()
    {
        var installer = Installer();

        await installer.InstallAsync(Web, "pw", default);
        await installer.TestAsync(Web);

        _opened.Should().Equal((AuthMethod.Password, "pw"), (AuthMethod.Key, null));
        _session.Commands.Should().Equal(
            """sh -c 'umask 077; mkdir -p ~/.ssh && f=~/.ssh/authorized_keys && touch "$f" && if ! grep -qF -- AAAAC3NzaC1lZDI1NTE5AAAAIExample "$f"; then [ -z "$(tail -c 1 "$f")" ] || echo >> "$f"; printf '\''%s\n'\'' '\''ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample me@pc'\'' >> "$f"; fi'""",
            "true");
    }

    [Fact]
    public async Task TheInstallCommandAddsTheLineOneTime()
    {
        await Installer().InstallAsync(Web, "pw", default);
        var keys = Path.Combine(_dir, ".ssh", "authorized_keys");
        Directory.CreateDirectory(Path.GetDirectoryName(keys)!);
        File.WriteAllText(keys, "ssh-rsa AAAAold"); // No last line break.

        for (var i = 0; i < 2; i++)
        {
            // Not "bash": on Windows that can be WSL.
            var psi = new ProcessStartInfo("sh") { UseShellExecute = false };
            psi.ArgumentList.Add("-c");
            psi.ArgumentList.Add(_session.Commands[0]);
            psi.Environment["HOME"] = _dir;
            using var sh = Process.Start(psi)!;
            await sh.WaitForExitAsync();
            sh.ExitCode.Should().Be(0);
        }

        File.ReadAllText(keys).Should().Be($"ssh-rsa AAAAold\n{Line}\n");
    }

    [Theory]
    [InlineData(false, HostActionFix.Retry, "web-1 does not accept the password.")]
    [InlineData(true, HostActionFix.UsePassword, "web-1 has the key, but does not accept it for the sign-in.")]
    public async Task ARefusedSignInNamesTheFix(bool test, HostActionFix fix, string message)
    {
        _session.Before = _ => throw new SshAuthenticationException("denied");
        var installer = Installer();

        var run = () => test ? installer.TestAsync(Web) : installer.InstallAsync(Web, "bad", default);

        (await run.Should().ThrowAsync<HostActionException>().WithMessage(message)).Which.Fix.Should().Be(fix);
    }
}
