using System.Globalization;
using System.Text.Json;
using Towertail.WinUI.Backend;
using Towertail.WinUI.State;

namespace Towertail.WinUI.Collectors;

/// <summary>The detail and the tree stop of a local or SSH host, through the sampler <c>agents</c> and <c>kill</c> commands.</summary>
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
        try
        {
            var output = await RunAsync(KillArguments(target), ct).ConfigureAwait(false);
            if (output.ExitCode != 0) return new TreeStopOutcome.Failure(Failure(output).Message);
            SamplerKillResult? result;
            try { result = JsonSerializer.Deserialize<SamplerKillResult>(output.Stdout, SampleCodec.Options); }
            catch (JsonException) { result = null; }
            if (result is null) return new TreeStopOutcome.Failure("The sampler gave no result.");
            return string.IsNullOrEmpty(result.Error)
                ? new TreeStopOutcome.Stopped(result.Stopped)
                : new TreeStopOutcome.Failure(result.Error);
        }
        catch (AgentClientException ex) { return new TreeStopOutcome.Failure(ex.Message); }
    }

    public string StopPreview(TreeStopTarget target)
    {
        var args = string.Join(" ", KillArguments(target));
        return node.Kind == NodeKind.Ssh
            ? $"ssh {node.UserAtHost} '{SshSamplerInvoker.DefaultRemotePath} {args}'"
            : $"towertail-sampler {args}";
    }

    public static IReadOnlyList<string> KillArguments(TreeStopTarget t) =>
    [
        "kill", "--pid", t.Pid.ToString(CultureInfo.InvariantCulture), "--start", FormatStart(t.Start),
        "--tree", "--grace", ((int)t.Grace.TotalSeconds).ToString(CultureInfo.InvariantCulture),
    ];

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
            throw new AgentClientException(AgentClientError.Failed, ex.Message);
        }
    }

    /// <summary>The error of a non-zero exit: the JSON line, else an old sampler, else the text of stderr.</summary>
    private static AgentClientException Failure(SamplerCommandOutput o)
    {
        if (JsonErrorText(o.Stdout) is { Length: > 0 } text) return new AgentClientException(AgentClientError.Failed, text);
        var err = o.Stderr.Trim();
        if (UnknownCommandMarkers.Any(m => err.Contains(m, StringComparison.OrdinalIgnoreCase))) return AgentClientException.TooOld();
        return new AgentClientException(AgentClientError.Failed, err.Length > 0 ? err : $"The sampler exited with code {o.ExitCode}.");
    }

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
    /// <summary>Null when the app cannot stop or inspect on the host.</summary>
    public static IAgentHostClient? Create(Node? node, CloudHistoryCache? cloud, Func<Node, ISamplerSession>? open = null)
    {
        if (node is null) return null;
        if (node.IsCloud) return cloud is null ? null : new CloudAgentClient(node.Id, cloud);
        return SamplerCommandRunnerFactory.Create(node, open) is { } runner ? new SamplerAgentClient(node, runner) : null;
    }
}
