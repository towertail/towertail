using System.Text.Json.Serialization;

namespace Towertail.WinUI.State;

/// <summary>Output of <c>towertail-sampler agents --pid N --start TS</c>: the full chain and subtree of one agent.</summary>
public sealed record AgentDetail(
    [property: JsonPropertyName("v")] int V,
    [property: JsonPropertyName("ts")] DateTime Ts,
    [property: JsonPropertyName("pid")] int Pid,
    [property: JsonPropertyName("start_ts")] DateTime StartTs,
    [property: JsonPropertyName("agent")] AgentItem? Agent,
    [property: JsonPropertyName("chain")] IReadOnlyList<ProcSample> Chain,
    [property: JsonPropertyName("tree")] IReadOnlyList<ProcSample> Tree,
    [property: JsonPropertyName("error")] string? Error = null)
{
    [JsonIgnore] public AgentKey Key => new(Pid, StartTs);
}

/// <summary>Output of <c>towertail-sampler kill --pid N --start TS --tree</c>.</summary>
public sealed record SamplerKillResult(
    [property: JsonPropertyName("pid")] int Pid,
    [property: JsonPropertyName("termed")] IReadOnlyList<int>? Termed = null,
    [property: JsonPropertyName("killed")] IReadOnlyList<int>? Killed = null,
    [property: JsonPropertyName("gone")] IReadOnlyList<int>? Gone = null,
    [property: JsonPropertyName("error")] string? Error = null)
{
    /// <summary>The processes that got a stop signal. A pid in both lists counts once.</summary>
    [JsonIgnore] public int Stopped => (Termed ?? []).Concat(Killed ?? []).Distinct().Count();
}

/// <summary>The process that the tree stop ends. <c>Count</c> includes the root.</summary>
public sealed record TreeStopTarget(int Pid, DateTime Start, string Name, int Count, TimeSpan Grace)
{
    public static readonly TimeSpan DefaultGrace = TimeSpan.FromSeconds(5);

    public TreeStopTarget(int pid, DateTime start, string name, int count) : this(pid, start, name, count, DefaultGrace) { }
}

/// <summary>The result of a tree stop.</summary>
public abstract record TreeStopOutcome
{
    /// <summary>The sampler ran the stop. The count is the processes that got a signal.</summary>
    public sealed record Stopped(int Count) : TreeStopOutcome;

    /// <summary>A cloud stop: the server sends the stop and gives no result.</summary>
    public sealed record Sent(int Count) : TreeStopOutcome;

    public sealed record Failure(string Message) : TreeStopOutcome;
}

public enum AgentClientError { SamplerTooOld, NotAllowed, Failed, Unavailable }

/// <summary>The message is the text for the user.</summary>
public sealed class AgentClientException(AgentClientError reason, string message) : Exception(message)
{
    public const string SamplerTooOldText = "Update the sampler to use this.";
    public const string UnavailableText = "The host did not answer.";

    public AgentClientError Reason { get; } = reason;

    public static AgentClientException TooOld() => new(AgentClientError.SamplerTooOld, SamplerTooOldText);
    public static AgentClientException Unavailable() => new(AgentClientError.Unavailable, UnavailableText);
}

/// <summary>What the Agents tab asks of a host: the detail of one session and the tree stop.</summary>
public interface IAgentHostClient
{
    /// <exception cref="AgentClientException">The host gives no detail.</exception>
    Task<AgentDetail> DetailAsync(AgentKey key, CancellationToken ct);

    /// <summary>Does not throw, except for a cancel.</summary>
    Task<TreeStopOutcome> StopAsync(TreeStopTarget target, CancellationToken ct);

    /// <summary>The command of the stop, for the confirm.</summary>
    string StopPreview(TreeStopTarget target);
}
