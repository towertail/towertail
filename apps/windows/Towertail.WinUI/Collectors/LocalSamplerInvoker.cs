using System.Runtime.InteropServices;
using Towertail.WinUI.State;

namespace Towertail.WinUI.Collectors;

/// <summary>
/// Runs the bundled <c>towertail-sampler.exe</c> from the Assets directory for this PC's arch.
/// Parity with Mac's LocalSamplerInvoker — resolves the triple from the runtime arch, then
/// spawns the binary with <c>--once</c>.
/// </summary>
public sealed class LocalSamplerInvoker : ISamplerInvoker
{
    private readonly IProcessRunner _runner;
    private readonly string _executablePath;

    public LocalSamplerInvoker(IProcessRunner runner, string? explicitPath = null)
    {
        _runner = runner;
        _executablePath = explicitPath ?? ResolveBundledSampler();
    }

    public async Task<Sample> RunOnceAsync(CancellationToken ct = default)
    {
        var result = await _runner.RunAsync(
            new ProcessRequest(_executablePath, new[] { "--once" }, Timeout: TimeSpan.FromSeconds(15)),
            ct).ConfigureAwait(false);
        if (!result.Ok)
            throw new InvalidOperationException($"sampler exit {result.ExitCode}: {result.StdErr.Trim()}");
        return SampleCodec.Decode(result.StdOut);
    }

    /// <summary>
    /// Pick the triple (windows-amd64 / windows-arm64) matching the current runtime and
    /// return the absolute path to the bundled executable under <c>Assets\samplers\</c>.
    /// </summary>
    public static string ResolveBundledSampler(string? bundleRoot = null)
    {
        var arch = RuntimeInformation.ProcessArchitecture switch
        {
            Architecture.X64 => "windows-amd64",
            Architecture.Arm64 => "windows-arm64",
            _ => "windows-amd64",
        };
        var root = bundleRoot ?? AppContext.BaseDirectory;
        var path = Path.Combine(root, "Assets", "samplers", arch, "towertail-sampler.exe");
        return path;
    }
}
