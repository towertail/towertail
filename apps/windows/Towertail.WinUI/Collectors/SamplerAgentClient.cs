using System.Globalization;
using System.Text.Json;
using Towertail.WinUI.Backend;
using Towertail.WinUI.State;

namespace Towertail.WinUI.Collectors;

/// <summary>The detail and the stops of a local or SSH host, through the sampler <c>agents</c> and <c>kill</c> commands.</summary>
public sealed class SamplerAgentClient(Node node, ISamplerCommandRunner runner, TimeSpan? timeout = null) : IAgentHostClient
{
    public static readonly TimeSpan DefaultTimeout = TimeSpan.FromSeconds(20);

    private static readonly string[] UnknownCommandMarkers =
        ["flag provided but not defined", "no help topic", "unknown command", "unknown flag", "unknown subcommand"];

    private readonly TimeSpan _timeout = timeout ?? DefaultTimeout;

    public async Task<AgentDetail> DetailAsync(AgentKey key, CancellationToken ct)
    {
        var output = await RunAsync(["agents", "--pid", key.Pid.ToString(CultureInfo.InvariantCulture), "--start", FormatStart(key.Start)], ct)
            .ConfigureAwait(false);
        if (output.ExitCode != 0) throw Failure(output);
        AgentDetail? detail;
        try { detail = JsonSerializer.Deserialize<AgentDetail>(output.Stdout, SampleCodec.Options); }
        catch (JsonException) { detail = null; }
        if (detail is null) throw new AgentClientException(AgentClientError.Failed, "The sampler gave no result.");
        if (!string.IsNullOrEmpty(detail.Error)) throw new AgentClientException(AgentClientError.Failed, detail.Error);
        return detail;
    }

    public async Task<TreeStopOutcome> StopAsync(TreeStopTarget target, CancellationToken ct)
    {
        try { return new TreeStopOutcome.Stopped((await RunKillAsync(KillArguments(target), ct).ConfigureAwait(false)).Stopped); }
        catch (AgentClientException ex) { return new TreeStopOutcome.Failure(ex.Message, ex); }
    }

    /// <summary>A hard stop of one process.</summary>
    /// <exception cref="AgentClientException">The process did not stop.</exception>
    public Task KillAsync(int pid, DateTime start, CancellationToken ct) => RunKillAsync(KillArguments(pid, start), ct);

    public string StopPreview(TreeStopTarget target) => Preview(KillArguments(target));

    /// <summary>The command of the arguments, for "Show details".</summary>
    public string Preview(IReadOnlyList<string> args)
    {
        var line = string.Join(" ", args);
        return node.Kind == NodeKind.Local
            ? $"towertail-sampler {line}"
            : $"ssh {node.UserAtHost} '{SshSamplerInvoker.DefaultRemotePath} {line}'";
    }

    public static IReadOnlyList<string> KillArguments(TreeStopTarget t) =>
    [
        .. KillArguments(t.Pid, t.Start, t.Grace)[..^2], "--tree", "--grace", Seconds(t.Grace),
    ];

    public static string[] KillArguments(int pid, DateTime start, TimeSpan grace = default) =>
    [
        "kill", "--pid", pid.ToString(CultureInfo.InvariantCulture), "--start", FormatStart(start), "--grace", Seconds(grace),
    ];

    private static string Seconds(TimeSpan t) => ((int)t.TotalSeconds).ToString(CultureInfo.InvariantCulture);

    private async Task<SamplerKillResult> RunKillAsync(IReadOnlyList<string> args, CancellationToken ct)
    {
        var output = await RunAsync(args, ct).ConfigureAwait(false);
        if (output.ExitCode != 0) throw Failure(output);
        SamplerKillResult? result;
        try { result = JsonSerializer.Deserialize<SamplerKillResult>(output.Stdout, SampleCodec.Options); }
        catch (JsonException) { result = null; }
        if (result is null) throw new AgentClientException(AgentClientError.Failed, "The sampler gave no result.");
        if (!string.IsNullOrEmpty(result.Error)) throw new AgentClientException(AgentClientError.Failed, result.Error);
        return result;
    }

    /// <summary>The sampler compares the start time to the millisecond.</summary>
    public static string FormatStart(DateTime t)
        => t.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture);

    private async Task<SamplerCommandOutput> RunAsync(IReadOnlyList<string> args, CancellationToken ct)
    {
        try { return await runner.RunAsync(args, node, _timeout, ct).ConfigureAwait(false); }
        catch (Exception ex) when (ex is OperationCanceledException or TimeoutException && !ct.IsCancellationRequested)
        {
            throw AgentClientException.Unavailable();
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            throw new AgentClientException(AgentClientError.Failed, ex.Message, ex);
        }
    }

    /// <summary>The error of a non-zero exit: the JSON line, else an old sampler, else the text of stderr.</summary>
    private static AgentClientException Failure(SamplerCommandOutput o)
    {
        if (JsonErrorText(o.Stdout) is { Length: > 0 } text) return new AgentClientException(AgentClientError.Failed, text);
        var err = o.Stderr.Trim();
        if (IsUnknownCommand(err)) return AgentClientException.TooOld();
        return new AgentClientException(AgentClientError.Failed, err.Length > 0 ? err : $"The sampler exited with code {o.ExitCode}.");
    }

    /// <summary>An old sampler does not know a command or a flag.</summary>
    public static bool IsUnknownCommand(string text)
        => UnknownCommandMarkers.Any(m => text.Contains(m, StringComparison.OrdinalIgnoreCase));

    private static string? JsonErrorText(string stdout)
    {
        var line = stdout.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).FirstOrDefault();
        if (line is null) return null;
        try
        {
            using var doc = JsonDocument.Parse(line);
            return doc.RootElement.ValueKind == JsonValueKind.Object
                && doc.RootElement.TryGetProperty("error", out var e) && e.ValueKind == JsonValueKind.String
                ? e.GetString() : null;
        }
        catch (JsonException) { return null; }
    }
}

public static class AgentHostClientFactory
{
    /// <summary>Null when the app cannot stop or inspect on the host. A Cloud host with SSH stops over SSH.</summary>
    public static IAgentHostClient? Create(Node? node, CloudHistoryCache? cloud, Func<Node, ISamplerSession>? open = null)
    {
        if (node is null) return null;
        var sampler = SamplerCommandRunnerFactory.Create(node, open) is { } runner ? new SamplerAgentClient(node, runner) : null;
        if (!node.IsCloud) return sampler;
        return cloud is null ? null : new CloudAgentClient(node.Id, cloud, node.Kind == NodeKind.Local || node.HasSsh ? sampler : null);
    }
}
