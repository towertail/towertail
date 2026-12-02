using Towertail.WinUI.State;

namespace Towertail.WinUI.Backend;

/// <summary>The detail and the tree stop of a cloud host, through the server API.</summary>
public sealed class CloudAgentClient(Guid host, CloudHistoryCache cache) : IAgentHostClient
{
    public async Task<AgentDetail> DetailAsync(AgentKey key, CancellationToken ct)
    {
        try
        {
            var detail = await cache.AgentDetailAsync(host, key, ct).ConfigureAwait(false);
            if (!string.IsNullOrEmpty(detail.Error)) throw new AgentClientException(AgentClientError.Failed, detail.Error);
            return detail;
        }
        catch (Exception ex) when (ex is not (AgentClientException or OperationCanceledException))
        {
            throw new AgentClientException(AgentClientError.Failed, Message(ex));
        }
    }

    public async Task<TreeStopOutcome> StopAsync(TreeStopTarget target, CancellationToken ct)
    {
        try
        {
            await cache.StopTreeAsync(host, target, ct).ConfigureAwait(false);
            return new TreeStopOutcome.Sent(target.Count);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            return new TreeStopOutcome.Failure(Message(ex));
        }
    }

    public string StopPreview(TreeStopTarget target)
        => $"Cloud asks the sampler to stop pid {target.Pid} and its children.";

    private static string Message(Exception ex) => ex is RemoteException r ? r.UserMessage : ex.Message;
}
