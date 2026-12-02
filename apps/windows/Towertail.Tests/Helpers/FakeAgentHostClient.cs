using Towertail.WinUI.State;

namespace Towertail.Tests.Helpers;

/// <summary>A host client with a scripted answer. It records the calls.</summary>
internal sealed class FakeAgentHostClient : IAgentHostClient
{
    public Func<AgentKey, AgentDetail> Detail { get; set; } = _ => AgentFixtures.Detail();
    public TreeStopOutcome StopResult { get; set; } = new TreeStopOutcome.Stopped(1);
    public List<AgentKey> Details { get; } = [];
    public List<TreeStopTarget> Stops { get; } = [];

    public Task<AgentDetail> DetailAsync(AgentKey key, CancellationToken ct)
    {
        Details.Add(key);
        try { return Task.FromResult(Detail(key)); }
        catch (Exception ex) { return Task.FromException<AgentDetail>(ex); }
    }

    public Task<TreeStopOutcome> StopAsync(TreeStopTarget target, CancellationToken ct)
    {
        Stops.Add(target);
        return Task.FromResult(StopResult);
    }

    public string StopPreview(TreeStopTarget target) => $"fake stop {target.Pid}";
}
