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
