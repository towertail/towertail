using FluentAssertions;
using System.Text.Json;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Backend;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

/// <summary>The detail job and the tree stop of a cloud host over a real HTTP server.</summary>
public sealed class CloudAgentRoutesTests : IAsyncLifetime
{
    private static readonly DateTime Start = new(2026, 12, 1, 14, 40, 8, DateTimeKind.Utc);
    private readonly Guid _node = Guid.NewGuid();
    private readonly Guid _job = Guid.NewGuid();
    private LocalTestHttpServer _server = null!;
    private RemoteClient _client = null!;

    public ValueTask InitializeAsync()
    {
        _server = new LocalTestHttpServer();
        _client = new RemoteClient(new Uri(_server.BaseUrl), _server.ExpectedToken);
        return ValueTask.CompletedTask;
    }

    public async ValueTask DisposeAsync()
    {
        await _client.DisposeAsync();
        await _server.DisposeAsync();
    }

    private string JobBody(string state, bool detail = false, string? error = null)
        => $$"""
        {"id":"{{_job}}","node_id":"{{_node}}","pid":62092,"start_ts":"2026-12-01T14:40:08.000Z","state":"{{state}}",
        "created_at":"2026-12-01T14:46:00Z"{{(error is null ? "" : $",\"error\":\"{error}\"")}}{{(detail ? ",\"detail\":" + AgentFixtures.Text("agents-detail") : "")}}}
        """;

    private static string Envelope(string code, string message) => JsonSerializer.Serialize(new { error = new { code, message } });

    private static string Query(LocalTestHttpServer.CapturedRequest r, string name)
        => System.Web.HttpUtility.ParseQueryString(r.Query)[name]!;

    [Fact]
    public async Task RequestAgentDetailPosts()
    {
        _server.Handlers[$"POST /v1/nodes/{_node}/agents/detail"] = ctx => LocalTestHttpServer.ReplyAsync(ctx, 202, JobBody("queued"));

        var job = await _client.RequestAgentDetailAsync(_node, 62092, Start);

        job.Id.Should().Be(_job);
        job.State.Should().Be("queued");
        var req = _server.Requests.Single();
        req.Method.Should().Be("POST");
        Query(req, "pid").Should().Be("62092");
        Query(req, "start_ts").Should().Be("2026-12-01T14:40:08.000Z");
    }

    [Fact]
    public async Task AgentDetailJobRoute()
    {
        _server.Handlers[$"GET /v1/agents/details/{_job}"] = ctx => LocalTestHttpServer.ReplyAsync(ctx, 200, JobBody("done", detail: true));

        var job = await _client.AgentDetailJobAsync(_job);

        job.State.Should().Be("done");
        job.Detail!.Pid.Should().Be(62092);
        job.NodeId.Should().Be(_node);
    }

    [Fact]
    public async Task KillProcessTreeQuery()
    {
        _server.Handlers[$"POST /v1/nodes/{_node}/kill-process"] = ctx => LocalTestHttpServer.ReplyAsync(ctx, 202, "");

        await _client.KillProcessAsync(_node, 62092, Start, tree: true, graceS: 5);

        var req = _server.Requests.Single();
        Query(req, "tree").Should().Be("1");
        Query(req, "grace_s").Should().Be("5");
        Query(req, "start_ts").Should().Be("2026-12-01T14:40:08.000Z");
    }

    [Fact]
    public async Task SamplerTooOld409()
    {
        _server.Handlers[$"POST /v1/nodes/{_node}/agents/detail"] = ctx =>
            LocalTestHttpServer.ReplyAsync(ctx, 409, Envelope("sampler_too_old", "Update the sampler to use this."));

        var act = () => _client.RequestAgentDetailAsync(_node, 1, Start);

        (await act.Should().ThrowAsync<AgentClientException>()).Which.Reason.Should().Be(AgentClientError.SamplerTooOld);
    }

    [Fact]
    public async Task OtherConflictStaysRemoteError()
    {
        _server.Handlers[$"POST /v1/nodes/{_node}/kill-process"] = ctx => LocalTestHttpServer.ReplyAsync(ctx, 409, Envelope("conflict", "busy"));

        var act = () => _client.KillProcessAsync(_node, 1, Start, true, 5);

        (await act.Should().ThrowAsync<RemoteException>()).Which.Status.Should().Be(409);
    }

    [Fact]
    public async Task ForbiddenGivesServerText()
    {
        _server.Handlers[$"POST /v1/nodes/{_node}/kill-process"] = ctx => LocalTestHttpServer.ReplyAsync(ctx, 403, Envelope("forbidden", "admin role required"));

        var act = () => _client.KillProcessAsync(_node, 1, Start, true, 5);

        var ex = (await act.Should().ThrowAsync<AgentClientException>()).Which;
        ex.Reason.Should().Be(AgentClientError.NotAllowed);
        ex.Message.Should().Be("admin role required");
    }
}

public sealed class CloudAgentClientTests
{
    private static readonly DateTime Start = new(2026, 12, 1, 14, 40, 8, DateTimeKind.Utc);
    private readonly Guid _host = Guid.NewGuid();
    private readonly FakeHistorySource _source = new();
    private readonly List<TimeSpan> _delays = new();
    private readonly CloudHistoryCache _cache;
    private readonly AgentKey _key = new(62092, Start);
    private TreeStopTarget Target => new(_key.Pid, _key.Start, "claude", 4);

    public CloudAgentClientTests()
        => _cache = new CloudHistoryCache(_source, delay: (d, _) => { _delays.Add(d); return Task.CompletedTask; });

    private CloudAgentClient Client => new(_host, _cache);

    private AgentDetailJob Job(string state, AgentDetail? detail = null, string? error = null)
        => new(Guid.NewGuid(), _host, _key.Pid, Start, state, error, Start, null, detail);

    [Fact]
    public async Task StopGivesSent()
    {
        var outcome = await Client.StopAsync(Target, default);

        outcome.Should().Be(new TreeStopOutcome.Sent(4));
        _source.KillRequests.Should().Equal((62092, Start, true, 5));
    }

    [Fact]
    public async Task StopForbiddenGivesServerText()
    {
        _source.KillFail = new AgentClientException(AgentClientError.NotAllowed, "admin role required");

        (await Client.StopAsync(Target, default)).Should().Be(new TreeStopOutcome.Failure("admin role required"));
    }

    [Fact]
    public async Task StopOldSamplerText()
    {
        _source.KillFail = AgentClientException.TooOld();

        (await Client.StopAsync(Target, default)).Should().Be(new TreeStopOutcome.Failure("Update the sampler to use this."));
    }

    [Fact]
    public async Task DetailPollsUntilDone()
    {
        var detail = AgentFixtures.Detail();
        _source.RequestJob = () => Job("queued");
        _source.PollJob = n => n < 3 ? Job("queued") : Job("done", detail);

        var result = await Client.DetailAsync(_key, default);

        result.Pid.Should().Be(detail.Pid);
        _source.PollCalls.Should().Be(3);
        _delays.Should().OnlyContain(d => d == TimeSpan.FromSeconds(1));
        _source.DetailRequests.Should().Equal((62092, Start));
    }

    [Fact]
    public async Task DetailFailedJobGivesError()
    {
        _source.RequestJob = () => Job("failed", error: "process gone");

        var act = () => Client.DetailAsync(_key, default);

        var ex = (await act.Should().ThrowAsync<AgentClientException>()).Which;
        ex.Reason.Should().Be(AgentClientError.Failed);
        ex.Message.Should().Be("process gone");
    }

    [Fact]
    public async Task DetailGivesUpAfter50Polls()
    {
        _source.RequestJob = () => Job("queued");
        _source.PollJob = _ => Job("queued");

        var act = () => Client.DetailAsync(_key, default);

        (await act.Should().ThrowAsync<AgentClientException>()).Which.Reason.Should().Be(AgentClientError.Unavailable);
        _source.PollCalls.Should().Be(CloudHistoryCache.DetailPolls);
    }

    [Fact]
    public async Task DetailOldSamplerText()
    {
        _source.RequestJob = () => throw AgentClientException.TooOld();

        var act = () => Client.DetailAsync(_key, default);

        (await act.Should().ThrowAsync<AgentClientException>()).Which.Message.Should().Be("Update the sampler to use this.");
    }

    [Fact]
    public void StopPreviewText()
        => Client.StopPreview(new TreeStopTarget(62337, Start, "x", 2))
            .Should().Be("Cloud asks the sampler to stop pid 62337 and its children.");
}
