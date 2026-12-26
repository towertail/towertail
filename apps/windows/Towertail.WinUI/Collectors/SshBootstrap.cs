namespace Towertail.WinUI.Collectors;

/// <summary>
/// Puts the bundled sampler on a host that the app polls over SSH: detect, upload and self-check.
/// It does not stop a sampler that runs there. A remote Windows host needs cmd as its shell.
/// </summary>
public sealed class SshBootstrap(ISamplerSession session, Func<string, string?>? binary = null)
{
    private const string WindowsBin = ".towertail/towertail-sampler.exe";

    private readonly Func<string, string?> _binary = binary ?? SamplerManifest.BundledBinary;

    public enum RemoteOs { Linux, Darwin, Windows, Unknown }

    public enum InstallStep { Detecting, Uploading, Verifying }

    public enum InstallFailure { None, UnknownOs, NoBundle, SelfCheck }

    public sealed record RemoteTriple(RemoteOs Os, string Triple);

    public sealed record InstallResult(RemoteTriple Target, InstallFailure Failure)
    {
        public bool Ok => Failure == InstallFailure.None;

        public string? FailureText => Failure switch
        {
            InstallFailure.UnknownOs => $"unknown OS ({Target.Triple})",
            InstallFailure.NoBundle => $"no bundled sampler for {Target.Triple}",
            InstallFailure.SelfCheck => "self-check failed",
            _ => null,
        };
    }

    /// <summary>
    /// Reads the output of <c>uname -sm || ver</c>: <c>Linux x86_64</c> on Unix,
    /// <c>Microsoft Windows [Version 10.0.22000.1]</c> on Windows.
    /// </summary>
    internal static RemoteTriple ParseUnameOrVer(string text)
    {
        var line = text.Split('\n').FirstOrDefault(l => !string.IsNullOrWhiteSpace(l))?.Trim() ?? "";
        var arch = MapArch(line.Split(' ', 2).ElementAtOrDefault(1) ?? "");
        if (line.StartsWith("Linux", StringComparison.OrdinalIgnoreCase))
            return new RemoteTriple(RemoteOs.Linux, $"linux-{arch}");
        if (line.StartsWith("Darwin", StringComparison.OrdinalIgnoreCase))
            return new RemoteTriple(RemoteOs.Darwin, $"darwin-{arch}");
        if (line.Contains("Windows", StringComparison.OrdinalIgnoreCase) ||
            line.StartsWith("Microsoft", StringComparison.OrdinalIgnoreCase))
            return new RemoteTriple(RemoteOs.Windows, "windows-amd64");
        return new RemoteTriple(RemoteOs.Unknown, "linux-amd64");
    }

    private static string MapArch(string raw) => raw.Trim().ToLowerInvariant() switch
    {
        "aarch64" or "arm64" => "arm64",
        "armv7l" or "armv7" => "armv7",
        _ => "amd64",
    };

    /// <summary>
    /// Detect, upload and self-check. Stops at the first failed step.
    /// <paramref name="onStep"/> runs on the context of the caller.
    /// </summary>
    public async Task<InstallResult> InstallAsync(Action<InstallStep>? onStep = null, CancellationToken ct = default)
    {
        onStep?.Invoke(InstallStep.Detecting);
        var (_, text, err) = await session.RunAsync("uname -sm || ver", ct);
        var target = ParseUnameOrVer(text + "\n" + err);
        if (target.Os == RemoteOs.Unknown) return new InstallResult(target, InstallFailure.UnknownOs);

        onStep?.Invoke(InstallStep.Uploading);
        if (_binary(target.Triple) is not { } file) return new InstallResult(target, InstallFailure.NoBundle);
        var bin = SamplerLifecycle.Bin;
        if (target.Os == RemoteOs.Windows)
        {
            bin = "%USERPROFILE%/" + WindowsBin;
            // An error means that the folder is there, or the upload fails.
            await session.RunAsync(@"mkdir ""%USERPROFILE%\.towertail""", ct);
            await using var data = File.OpenRead(file);
            // SFTP starts in the home folder.
            await session.PutAsync(data, WindowsBin, ct);
        }
        else await new SamplerLifecycle(session).CopyAsync(file, ct);

        onStep?.Invoke(InstallStep.Verifying);
        var (code, reply, _) = await session.RunAsync($"{bin} --self-check", ct);
        return new InstallResult(target, code == 0 && reply.Trim() == "ok" ? InstallFailure.None : InstallFailure.SelfCheck);
    }
}
