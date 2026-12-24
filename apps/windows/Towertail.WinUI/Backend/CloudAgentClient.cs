using Towertail.WinUI.State;

namespace Towertail.WinUI.Backend;

/// <summary>The detail of a cloud host comes through the server API. The stop goes over SSH.</summary>
public sealed class CloudAgentClient(Guid host, CloudHistoryCache cache, IAgentHostClient? ssh = null) : IAgentHostClient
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

    public Task<TreeStopOutcome> StopAsync(TreeStopTarget target, CancellationToken ct)
    {
        if (ssh is not null) return ssh.StopAsync(target, ct);
        var reason = "This PC has no SSH connection to the host.";
        return Task.FromResult<TreeStopOutcome>(
            new TreeStopOutcome.Failure(reason, new HostActionException(reason, HostActionFix.Connect)));
    }

    public string StopPreview(TreeStopTarget target) => ssh?.StopPreview(target) ?? "";

    private static string Message(Exception ex) => ex is RemoteException r ? r.UserMessage : ex.Message;
}
