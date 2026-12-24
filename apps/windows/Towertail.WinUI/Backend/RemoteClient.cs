using System.IO.Compression;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Towertail.WinUI.SystemServices;

namespace Towertail.WinUI.Backend;

/// <summary>Makes the cloud node and the sampler token. <see cref="RemoteClient"/> is the real one.</summary>
public interface IEnroller
{
    Task<EnrollResponse> EnrollSamplerAsync(EnrollRequest req, CancellationToken ct = default);
}

/// <summary>
/// REST + WebSocket client for the Towertail server. Mirrors RemoteClient.swift — bearer token
/// on every request, a matching <see cref="RemoteException"/> for 4xx/5xx, and a factory for
/// the self-reconnecting <see cref="RemoteStream"/>.
/// </summary>
public sealed class RemoteClient : IEnroller, IHistorySource, IAsyncDisposable
{
    private readonly HttpClient _http;
    private readonly Uri _baseUri;
    private readonly string _token;
    private readonly JsonSerializerOptions _json;

    /// <summary>The options of the wire. Explicit <c>JsonPropertyName</c> names, and no null keys.</summary>
    public static readonly JsonSerializerOptions WireJson = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        PropertyNamingPolicy = null,
    };

    public RemoteClient(Uri baseUri, string token, HttpClient? http = null)
    {
        _baseUri = baseUri;
        _token = token;
        _http = http ?? new HttpClient();
        _json = WireJson;
    }

    public Uri BaseUri => _baseUri;

    public async Task<IReadOnlyList<RemoteNode>> ListNodesAsync(CancellationToken ct = default)
        => await GetJsonAsync<List<RemoteNode>>("/v1/nodes", ct).ConfigureAwait(false) ?? new();

    public Task<RemoteNode> CreateNodeAsync(RemoteNode node, CancellationToken ct = default)
        => SendJsonAsync<RemoteNode, RemoteNode>(HttpMethod.Post, "/v1/nodes", node, ct);

    public Task<RemoteNode> UpdateNodeAsync(RemoteNode node, CancellationToken ct = default)
        => SendJsonAsync<RemoteNode, RemoteNode>(HttpMethod.Put, $"/v1/nodes/{node.Id}", node, ct);

    /// <summary>Sets the server switch for disk scans. It reads the node first, because PUT replaces the other fields.</summary>
    public async Task SetAllowDiskScanAsync(Guid nodeId, bool allow, CancellationToken ct = default)
    {
        var node = (await ListNodesAsync(ct).ConfigureAwait(false)).FirstOrDefault(n => n.Id == nodeId)
            ?? throw new RemoteException(404, "The server does not know this host.");
        await UpdateNodeAsync(node with { AllowDiskScan = allow }, ct).ConfigureAwait(false);
    }

    public Task DeleteNodeAsync(Guid id, CancellationToken ct = default)
        => SendAsync(HttpMethod.Delete, $"/v1/nodes/{id}", null, ct);

    public Task<RemoteServerSettings> GetSettingsAsync(CancellationToken ct = default)
        => GetJsonAsync<RemoteServerSettings>("/v1/settings", ct)!;

    public Task<RemoteServerSettings> PutSettingsAsync(RemoteServerSettings s, CancellationToken ct = default)
        => SendJsonAsync<RemoteServerSettings, RemoteServerSettings>(HttpMethod.Put, "/v1/settings", s, ct);

    /// <summary>The org rules and the rules of each host.</summary>
    public Task<RemoteRulesView> GetRulesAsync(CancellationToken ct = default)
        => GetJsonAsync<RemoteRulesView>("/v1/rules", ct)!;

    /// <summary>
    /// Replaces all rule fields of a host and returns the rules that the server stored. A 403
    /// gives a plain message in <see cref="RemoteException.UserMessage"/>.
    /// </summary>
    public async Task<RemoteHostRules> PutHostRulesAsync(Guid nodeId, RemoteHostRules rules, CancellationToken ct = default)
    {
        var text = await RulesCallAsync(HttpMethod.Put, $"/v1/nodes/{nodeId}/rules", rules, ct).ConfigureAwait(false);
        return JsonNode.Parse(text) is JsonObject node ? RemoteHostRules.FromNode(node) : rules;
    }

    /// <summary>
    /// Sets or clears a mute. A null <paramref name="nodeId"/> mutes for the org. The signal
    /// <see cref="AlertSignal.Long"/> mutes long-running process alerts.
    /// </summary>
    public Task SetMuteAsync(AlertSignal metric, Guid? nodeId, bool muted, CancellationToken ct = default)
        => RulesCallAsync(HttpMethod.Put, "/v1/mutes", new RemoteMuteRequest(MutedSignals.Name(metric), nodeId, muted), ct);

    /// <summary>Replaces the org rules (when set) and the rules of the named hosts at once. Needs the admin role.</summary>
    public async Task<RemoteRulesImportResult> ImportRulesAsync(RemoteRulesImport body, CancellationToken ct = default)
    {
        var text = await RulesCallAsync(HttpMethod.Post, "/v1/rules/import", body, ct).ConfigureAwait(false);
        return JsonSerializer.Deserialize<RemoteRulesImportResult>(text, _json)
               ?? throw new RemoteException(200, text, "The cloud sent no answer.");
    }

    /// <summary>A 403 means the role of the user is too low. Other errors carry the message of the server.</summary>
    private async Task<string> RulesCallAsync<T>(HttpMethod method, string path, T body, CancellationToken ct)
    {
        using var req = Build(method, path);
        req.Content = new StringContent(JsonSerializer.Serialize(body, _json), Encoding.UTF8, "application/json");
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        var text = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        if (resp.IsSuccessStatusCode) return text;
        var status = (int)resp.StatusCode;
        throw new RemoteException(status, text, status == 403 ? "Only an org admin can change this." : RemoteException.ErrorText(text));
    }

    public Task<EnrollResponse> EnrollSamplerAsync(EnrollRequest req, CancellationToken ct = default)
        => SendJsonAsync<EnrollRequest, EnrollResponse>(HttpMethod.Post, "/v1/sampler/enroll", req, ct);

    /// <summary>
    /// Start a disk scan. When a job of the node is queued or running (409), returns that
    /// job, so that the caller follows it. A 403 means that disk scans are off for the node.
    /// </summary>
    public async Task<DiskScanJob> StartDiskScanAsync(Guid nodeId, DiskScanRequest request, CancellationToken ct = default)
    {
        try
        {
            return await SendJsonAsync<DiskScanRequest, DiskScanJob>(
                HttpMethod.Post, $"/v1/nodes/{nodeId}/disk-scans", request, ct).ConfigureAwait(false);
        }
        catch (RemoteException ex) when (ex.Status == 409)
        {
            DiskScanConflict? conflict = null;
            try { conflict = JsonSerializer.Deserialize<DiskScanConflict>(ex.Body, _json); } catch { }
            if (conflict?.Job is { } job) return job;
            throw;
        }
    }

    /// <summary>The disk-scan jobs of a node, the newest first.</summary>
    public async Task<IReadOnlyList<DiskScanJob>> ListDiskScansAsync(Guid nodeId, CancellationToken ct = default)
        => (await GetJsonAsync<DiskScanJobList>($"/v1/nodes/{nodeId}/disk-scans", ct).ConfigureAwait(false))?.Jobs
           ?? Array.Empty<DiskScanJob>();

    public async Task<DiskScanJob> GetDiskScanAsync(Guid jobId, CancellationToken ct = default)
        => (await GetJsonAsync<DiskScanJob>($"/v1/disk-scans/{jobId}", ct).ConfigureAwait(false))
           ?? throw new RemoteException(200, "empty job");

    public async Task<DiskScanJob> CancelDiskScanAsync(Guid jobId, CancellationToken ct = default)
    {
        using var req = Build(HttpMethod.Post, $"/v1/disk-scans/{jobId}/cancel");
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        await EnsureOkAsync(resp, ct).ConfigureAwait(false);
        var text = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        return JsonSerializer.Deserialize<DiskScanJob>(text, _json)!;
    }

    /// <summary>The result line of a done job. The server sends it gzip.</summary>
    public async Task<DiskScanResult> GetDiskScanResultAsync(Guid jobId, CancellationToken ct = default)
    {
        using var req = Build(HttpMethod.Get, $"/v1/disk-scans/{jobId}/result");
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        await EnsureOkAsync(resp, ct).ConfigureAwait(false);
        var bytes = await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
        // The handler can decode the gzip already; look at the magic bytes, not the header.
        if (bytes.Length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b)
        {
            using var gz = new GZipStream(new MemoryStream(bytes), CompressionMode.Decompress);
            using var ms = new MemoryStream();
            await gz.CopyToAsync(ms, ct).ConfigureAwait(false);
            bytes = ms.ToArray();
        }
        return DiskScanCodec.DecodeResult(Encoding.UTF8.GetString(bytes));
    }

    /// <summary>
    /// Makes a stream for <c>/v1/stream</c> (<c>?lease=1</c> in lease mode, docs/wire.md §4).
    /// Attach the handlers, then call <see cref="RemoteStream.Start"/>.
    /// </summary>
    public RemoteStream OpenStream(bool lease, Logger? log = null)
    {
        var wsUri = new UriBuilder(_baseUri)
        {
            Scheme = _baseUri.Scheme == "https" ? "wss" : "ws",
            Path = "/v1/stream",
            Query = lease ? "lease=1" : "",
        }.Uri;
        return new RemoteStream(wsUri, _token, log: log);
    }

    /// <summary>The open alerts of the org. The cloud feed reads the reachability ones.</summary>
    public async Task<IReadOnlyList<RemoteAlert>> OpenAlertsAsync(CancellationToken ct = default)
        => (await GetJsonAsync<RemoteAlertList>("/v1/alerts", ct).ConfigureAwait(false))?.Alerts
           ?? Array.Empty<RemoteAlert>();

    /// <summary>Acks the alert. The server stops all notifications of it until it recovers.</summary>
    public Task<RemoteAlert> AckAlertAsync(Guid id, CancellationToken ct = default)
        => SendJsonAsync<object, RemoteAlert>(HttpMethod.Post, $"/v1/alerts/{id}/ack", new { }, ct);

    /// <summary>Snoozes the alert until the time. The server stops its notifications until then.</summary>
    public Task<RemoteAlert> SnoozeAlertAsync(Guid id, DateTimeOffset until, CancellationToken ct = default)
    {
        var stamp = Uri.EscapeDataString(until.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"));
        return SendJsonAsync<object, RemoteAlert>(HttpMethod.Post, $"/v1/alerts/{id}/snooze?until={stamp}", new { }, ct);
    }

    /// <summary>The history of the named metrics (16 at most). <paramref name="step"/> is the point spacing.</summary>
    public Task<RemoteHistoryResponse> HistoryAsync(
        Guid nodeId, IReadOnlyList<string> metrics, DateTime from, DateTime to, TimeSpan? step = null, CancellationToken ct = default)
    {
        var q = "metrics=" + string.Join(",", metrics.Select(Uri.EscapeDataString)) + "&" + Range(from, to);
        if (step is { } s) q += "&step=" + StepText(s);
        return GetRequiredAsync<RemoteHistoryResponse>($"/v1/nodes/{nodeId}/history?{q}", ct);
    }

    /// <summary>The used space of each mount over time.</summary>
    public Task<RemoteDiskHistory> DiskHistoryAsync(Guid nodeId, DateTime from, DateTime to, CancellationToken ct = default)
        => GetRequiredAsync<RemoteDiskHistory>($"/v1/nodes/{nodeId}/disks?{Range(from, to)}", ct);

    /// <summary>The process snapshot at a time. The server picks the tier from the age of <paramref name="ts"/>.</summary>
    public async Task<RemoteProcessSnapshot> ProcessesAtAsync(
        Guid nodeId, DateTime ts, ProcSort by, int limit, CancellationToken ct = default)
    {
        var path = $"/v1/nodes/{nodeId}/processes/at?ts={Uri.EscapeDataString(Stamp(ts))}&by={SortName(by)}&limit={limit}";
        var (text, size) = await GetTextAsync(path, ct).ConfigureAwait(false);
        return Decode<RemoteProcessSnapshot>(text) with { Bytes = size };
    }

    /// <summary>The worst processes of a window, with <paramref name="series"/> points for each.</summary>
    public Task<RemoteOffenders> OffendersAsync(
        Guid nodeId, DateTime from, DateTime to, ProcSort by, int limit, int series, CancellationToken ct = default)
        => GetRequiredAsync<RemoteOffenders>(
            $"/v1/nodes/{nodeId}/processes?{Range(from, to)}&by={SortName(by)}&limit={limit}&series={series}", ct);

    /// <summary>One process over a window. The key is percent-encoded.</summary>
    public Task<RemoteProcessDetail> ProcessAsync(
        Guid nodeId, string key, DateTime from, DateTime to, TimeSpan step, CancellationToken ct = default)
        => GetRequiredAsync<RemoteProcessDetail>(
            $"/v1/nodes/{nodeId}/processes/{Uri.EscapeDataString(key)}?{Range(from, to)}&step={StepText(step)}", ct);

    /// <summary>Asks the sampler of the node for the detail of one session. The server gives a job (202).</summary>
    public async Task<AgentDetailJob> RequestAgentDetailAsync(Guid nodeId, int pid, DateTime start, CancellationToken ct = default)
        => DecodeJob(await AgentCallAsync(HttpMethod.Post, $"/v1/nodes/{nodeId}/agents/detail?{AgentQuery(pid, start)}", ct).ConfigureAwait(false));

    public async Task<AgentDetailJob> AgentDetailJobAsync(Guid jobId, CancellationToken ct = default)
        => DecodeJob(await AgentCallAsync(HttpMethod.Get, $"/v1/agents/details/{jobId}", ct).ConfigureAwait(false));

    private static string AgentQuery(int pid, DateTime start)
        => $"pid={pid}&start_ts={Uri.EscapeDataString(SamplerAgentClient.FormatStart(start))}";

    private static AgentDetailJob DecodeJob(string text)
    {
        try { return JsonSerializer.Deserialize<AgentDetailJob>(text, SampleCodec.Options) ?? throw new JsonException("empty body"); }
        catch (JsonException ex) { throw new RemoteException(200, text, "The cloud sent an answer that the app cannot read: " + ex.Message); }
    }

    /// <summary>A 403 gives <see cref="AgentClientError.NotAllowed"/> with the server text. A 409 <c>sampler_too_old</c> gives <see cref="AgentClientError.SamplerTooOld"/>.</summary>
    private async Task<string> AgentCallAsync(HttpMethod method, string path, CancellationToken ct)
    {
        using var req = Build(method, path);
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        var text = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        var status = (int)resp.StatusCode;
        if (resp.IsSuccessStatusCode) return text;
        var (code, message) = ErrorEnvelope(text);
        if (status == 403) throw new AgentClientException(AgentClientError.NotAllowed, message ?? "Your role does not allow this.");
        if (status == 409 && code == "sampler_too_old") throw AgentClientException.TooOld();
        throw new RemoteException(status, text);
    }

    internal static (string? Code, string? Message) ErrorEnvelope(string body)
    {
        try
        {
            var e = JsonNode.Parse(body)?["error"];
            return (e?["code"]?.GetValue<string>(), e?["message"]?.GetValue<string>() is { Length: > 0 } m ? m : null);
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException) { return (null, null); }
    }

    internal static string SortName(ProcSort by) => by switch { ProcSort.Rss => "mem", ProcSort.Io => "io", _ => "cpu" };

    /// <summary>Go duration text, for example <c>"60s"</c>.</summary>
    private static string StepText(TimeSpan step) => $"{(long)Math.Max(1, Math.Round(step.TotalSeconds))}s";

    private static string Stamp(DateTime t) => t.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'");

    private static string Range(DateTime from, DateTime to)
        => $"from={Uri.EscapeDataString(Stamp(from))}&to={Uri.EscapeDataString(Stamp(to))}";

    private async Task<T> GetRequiredAsync<T>(string path, CancellationToken ct)
    {
        var (text, _) = await GetTextAsync(path, ct).ConfigureAwait(false);
        return Decode<T>(text);
    }

    private T Decode<T>(string text)
    {
        try { return JsonSerializer.Deserialize<T>(text, _json) ?? throw new JsonException("empty body"); }
        catch (JsonException ex) { throw new RemoteException(200, text, "The cloud sent an answer that the app cannot read: " + ex.Message); }
    }

    private async Task<(string Text, int Size)> GetTextAsync(string path, CancellationToken ct)
    {
        using var req = Build(HttpMethod.Get, path);
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        await EnsureOkAsync(resp, ct).ConfigureAwait(false);
        var bytes = await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
        return (Encoding.UTF8.GetString(bytes), bytes.Length);
    }

    private async Task<T?> GetJsonAsync<T>(string path, CancellationToken ct)
    {
        using var req = Build(HttpMethod.Get, path);
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        await EnsureOkAsync(resp, ct).ConfigureAwait(false);
        var text = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        return JsonSerializer.Deserialize<T>(text, _json);
    }

    private async Task<TResp> SendJsonAsync<TReq, TResp>(HttpMethod method, string path, TReq body, CancellationToken ct)
    {
        using var req = Build(method, path);
        req.Content = new StringContent(JsonSerializer.Serialize(body, _json), Encoding.UTF8, "application/json");
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        await EnsureOkAsync(resp, ct).ConfigureAwait(false);
        var text = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        return JsonSerializer.Deserialize<TResp>(text, _json)!;
    }

    private async Task SendAsync(HttpMethod method, string path, HttpContent? content, CancellationToken ct)
    {
        using var req = Build(method, path);
        req.Content = content;
        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        await EnsureOkAsync(resp, ct).ConfigureAwait(false);
    }

    private HttpRequestMessage Build(HttpMethod method, string path)
    {
        var req = new HttpRequestMessage(method, new Uri(_baseUri, path));
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _token);
        return req;
    }

    private static async Task EnsureOkAsync(HttpResponseMessage resp, CancellationToken ct)
    {
        if (resp.IsSuccessStatusCode) return;
        var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        throw new RemoteException((int)resp.StatusCode, body);
    }

    public async ValueTask DisposeAsync()
    {
        _http.Dispose();
        await Task.Yield();
    }
}

public sealed class RemoteException : Exception
{
    public int Status { get; }
    public string Body { get; }
    /// <summary>The <c>error.code</c> of the body, or null.</summary>
    public string? Code => RemoteClient.ErrorEnvelope(Body).Code;

    /// <summary>A short text for the user. It is the message of the exception when nothing better exists.</summary>
    public string UserMessage { get; }

    public RemoteException(int status, string body, string? userMessage = null)
        : base($"remote error {status}: {body}")
    {
        Status = status;
        Body = body;
        UserMessage = userMessage ?? Message;
    }

    /// <summary>The <c>error.message</c> of a server error body, or the body.</summary>
    public static string ErrorText(string body)
    {
        try
        {
            if (System.Text.Json.Nodes.JsonNode.Parse(body)?["error"]?["message"]?.GetValue<string>() is { Length: > 0 } m) return m;
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException) { }
        return body;
    }
}
