import Foundation

/// Minimal HTTP + WebSocket client for the Towertail server. Not a
/// generic SDK — it only covers the endpoints the Mac client needs. All calls are async and throw; callers route
/// failures to the UI.
@MainActor
final class RemoteClient {
    struct Config {
        var endpoint: URL
        var token: String
    }

    enum RemoteError: Error, LocalizedError {
        case http(Int, String)
        case decode(String)
        case transport(Error)
        /// The role of the user is too low. The text is for the user.
        case forbidden(String)

        var errorDescription: String? {
            switch self {
            case .forbidden(let msg): return msg
            case .http(let code, let body): return "HTTP \(code): \(body)"
            case .decode(let msg): return "decode: \(msg)"
            case .transport(let err): return "transport: \(err.localizedDescription)"
            }
        }
    }

    var config: Config
    private let urlSession: URLSession
    private let encoder: JSONEncoder

    init(config: Config) {
        self.config = config
        let sconfig = URLSessionConfiguration.default
        sconfig.waitsForConnectivity = true
        sconfig.timeoutIntervalForRequest = 30
        self.urlSession = URLSession(configuration: sconfig)
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
    }

    // MARK: - Nodes

    func listNodes() async throws -> [RemoteNode] {
        try await call("GET", "/v1/nodes")
    }

    func getNode(id: UUID) async throws -> RemoteNode {
        try await call("GET", "/v1/nodes/\(id.uuidString)")
    }

    /// Changes a node on the server. It reads the node first, because `PUT`
    /// replaces all fields. It needs the admin role.
    @discardableResult
    func changeNode(id: UUID, _ edit: (inout RemoteNode) -> Void) async throws -> RemoteNode {
        var node = try await getNode(id: id)
        edit(&node)
        // An origin in the body marks a change of the rules. This is no rules change.
        node.rulesOrigin = nil
        return try await call("PUT", "/v1/nodes/\(id.uuidString)", body: node, failure: Self.adminOnly)
    }

    func setAllowDiskScan(nodeID: UUID, allow: Bool) async throws {
        try await changeNode(id: nodeID) { $0.allowDiskScan = allow }
    }

    func setAllowCleanup(nodeID: UUID, allow: Bool) async throws {
        try await changeNode(id: nodeID) { $0.allowCleanup = allow }
    }

    /// Sets "Send working folders" on the server node. The sampler of a push
    /// host gets the value in the reply of its next push.
    func setHideProcFolders(nodeID: UUID, hide: Bool) async throws {
        try await changeNode(id: nodeID) { $0.hideProcFolders = hide }
    }

    /// Sets or clears (nil) the snooze of a host. The reply is the node.
    func snoozeNode(id: UUID, until: Date?) async throws -> RemoteNode {
        try await call(until == nil ? "DELETE" : "POST", "/v1/nodes/\(id.uuidString)/snooze", query: Self.untilItems(until)) {
            $0.status == 403 ? RemoteError.forbidden("Your role cannot snooze this host.") : $0.plain
        }
    }

    func deleteNode(id: UUID) async throws {
        try await call("DELETE", "/v1/nodes/\(id.uuidString)")
    }

    // MARK: - Rules (docs/wire.md §3, `HostRules`, `RulesView`)

    func rules() async throws -> RemoteRulesView {
        try await call("GET", "/v1/rules")
    }

    /// Replaces all rule fields of the host. The reply is the node, which
    /// the caller does not need: `rules()` gives the effective rules.
    func putHostRules(nodeID: UUID, _ rules: RemoteHostRules) async throws {
        try await call("PUT", "/v1/nodes/\(nodeID.uuidString)/rules", body: rules, failure: Self.adminOnly)
    }

    func setMute(_ metric: String, nodeID: UUID?, muted: Bool) async throws {
        struct Body: Encodable { let metric: String; let nodeId: UUID?; let muted: Bool }
        try await call("PUT", "/v1/mutes", body: Body(metric: metric, nodeId: nodeID, muted: muted), failure: Self.adminOnly)
    }

    func importRules(_ body: RemoteRulesImport) async throws -> RemoteRulesImportResult {
        try await call("POST", "/v1/rules/import", body: body, failure: Self.adminOnly)
    }

    /// Sets the org long-running rule. The server keeps the other settings.
    func putOrgLongProc(_ rule: LongProcRule, origin: RemoteRulesOrigin) async throws {
        struct Body: Encodable { let longProc: LongProcRule; let rulesOrigin: RemoteRulesOrigin }
        try await call("PUT", "/v1/settings", body: Body(longProc: rule, rulesOrigin: origin), failure: Self.adminOnly)
    }

    private static func adminOnly(_ f: Failure) -> Error {
        f.status == 403 ? RemoteError.forbidden("Only an org admin can change this.") : f.plain
    }

    // MARK: - History (docs/wire.md §3.1)

    func history(nodeID: UUID, metrics: [String], from: Date, to: Date, step: Duration? = nil) async throws -> RemoteHistoryResponse {
        var query = [URLQueryItem(name: "metrics", value: metrics.joined(separator: ","))]
        query += Self.rangeItems(from: from, to: to)
        if let step { query.append(URLQueryItem(name: "step", value: "\(step.components.seconds)s")) }
        return try await call("GET", "/v1/nodes/\(nodeID.uuidString)/history", query: query)
    }

    /// The server takes 200 nodes at most for each request.
    func fleetHistory(nodeIDs: [UUID], metrics: [String], from: Date, to: Date) async throws -> RemoteFleetHistory {
        var merged: RemoteFleetHistory?
        for start in stride(from: 0, to: nodeIDs.count, by: Self.fleetGroupSize) {
            let group = nodeIDs[start..<min(start + Self.fleetGroupSize, nodeIDs.count)]
            let query = [
                URLQueryItem(name: "nodes", value: group.map(\.uuidString).joined(separator: ",")),
                URLQueryItem(name: "metrics", value: metrics.joined(separator: ",")),
            ] + Self.rangeItems(from: from, to: to)
            let part: RemoteFleetHistory = try await call("GET", "/v1/history", query: query)
            merged = merged.map {
                RemoteFleetHistory(
                    from: $0.from, to: $0.to, resolution: $0.resolution,
                    clamped: ($0.clamped ?? false) || (part.clamped ?? false) ? true : nil,
                    nodes: $0.nodes + part.nodes
                )
            } ?? part
        }
        return merged ?? RemoteFleetHistory(from: from, to: to, resolution: "raw", clamped: nil, nodes: [])
    }

    func processesAt(nodeID: UUID, ts: Date, by: ProcSort, limit: Int) async throws -> RemoteProcessSnapshot {
        let data: Data = try await call("GET", "/v1/nodes/\(nodeID.uuidString)/processes/at", query: [
            URLQueryItem(name: "ts", value: Self.rangeFormatter.string(from: ts)),
            URLQueryItem(name: "by", value: by.rawValue),
            URLQueryItem(name: "limit", value: String(limit)),
        ])
        var snapshot: RemoteProcessSnapshot = try decode(data)
        snapshot.bytes = data.count
        return snapshot
    }

    func offenders(
        nodeID: UUID, from: Date, to: Date, by: ProcSort, limit: Int, series: Int
    ) async throws -> RemoteOffenders {
        let query = Self.rangeItems(from: from, to: to) + [
            URLQueryItem(name: "by", value: by.rawValue),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "series", value: String(series)),
        ]
        return try await call("GET", "/v1/nodes/\(nodeID.uuidString)/processes", query: query)
    }

    func process(nodeID: UUID, key: String, from: Date, to: Date, step: Duration) async throws -> RemoteProcessDetail {
        let query = Self.rangeItems(from: from, to: to) + [
            URLQueryItem(name: "step", value: "\(step.components.seconds)s"),
        ]
        let safe = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? key
        return try await call("GET", "/v1/nodes/\(nodeID.uuidString)/processes/\(safe)", query: query)
    }

    func diskHistory(nodeID: UUID, from: Date, to: Date) async throws -> RemoteDiskHistory {
        try await call("GET", "/v1/nodes/\(nodeID.uuidString)/disks", query: Self.rangeItems(from: from, to: to))
    }

    private static let fleetGroupSize = 200

    private static let rangeFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func rangeItems(from: Date, to: Date) -> [URLQueryItem] {
        [
            URLQueryItem(name: "from", value: rangeFormatter.string(from: from)),
            URLQueryItem(name: "to", value: rangeFormatter.string(from: to)),
        ]
    }

    // MARK: - Disk scans (docs/wire.md §3.1)

    /// Starts a scan job. 403 gives `scansOff`, 409 gives `alreadyRunning`
    /// with the job that runs. 402 `plan_limit` gives the text of the server.
    func startDiskScan(nodeId: UUID, request: DiskScanRequest) async throws -> DiskScanJob {
        try await call("POST", "/v1/nodes/\(nodeId.uuidString)/disk-scans", body: request) { f in
            switch (f.status, f.code) {
            case (402, _):
                return DiskScanError.remote(Self.sentence(f.message ?? "this scan needs a paid plan"))
            case (403, _):
                return DiskScanError.scansOff(Self.sentence(f.message ?? "disk scans are off for this node"))
            case (409, "sampler_old"):
                return DiskScanError.noScanCommand
            case (409, "sampler_scan_off"):
                return DiskScanError.samplerScanOff
            case (409, _):
                struct Conflict: Decodable { let job: DiskScanJob? }
                return DiskScanError.alreadyRunning(try? JSONDecoder().decode(Conflict.self, from: f.body).job)
            default:
                return f.raw
            }
        }
    }

    /// Jobs of a node, newest first.
    func diskScans(nodeId: UUID) async throws -> [DiskScanJob] {
        struct List: Decodable { let jobs: [DiskScanJob] }
        let list: List = try await call("GET", "/v1/nodes/\(nodeId.uuidString)/disk-scans")
        return list.jobs
    }

    func diskScan(jobId: String) async throws -> DiskScanJob {
        try await call("GET", "/v1/disk-scans/\(jobId)")
    }

    func cancelDiskScan(jobId: String) async throws -> DiskScanJob {
        try await call("POST", "/v1/disk-scans/\(jobId)/cancel")
    }

    /// The result of a done job, or nil when the server has none (404).
    func diskScanResult(jobId: String) async throws -> DiskScanResult? {
        var body: Data
        do {
            body = try await call("GET", "/v1/disk-scans/\(jobId)/result")
        } catch RemoteError.http(404, _) {
            return nil
        }
        // URLSession decodes gzip when it sees Content-Encoding. Decode here
        // when a proxy removed the header.
        if GzipDecoder.isGzip(body) {
            guard let plain = GzipDecoder.decode(body) else { throw RemoteError.decode("bad gzip result") }
            body = plain
        }
        guard case .result(let r) = try DiskScanEvent.decodeLine(body) else {
            throw RemoteError.decode("the result is not a scan result line")
        }
        return r
    }

    /// Compares two stored results of the node. `from` is a job id,
    /// `previous` or a span such as `24h`. A nil `to` is the newest job.
    /// A nil `path` is the root of the scans.
    func diskScanDiff(nodeId: UUID, from: String, to: String?, path: String?, depth: Int) async throws -> DiskScanDiff {
        let query = [URLQueryItem(name: "from", value: from), URLQueryItem(name: "depth", value: String(depth))]
            + (to.map { [URLQueryItem(name: "to", value: $0)] } ?? [])
            + (path.map { [URLQueryItem(name: "path", value: $0)] } ?? [])
        return try await call("GET", "/v1/nodes/\(nodeId.uuidString)/disk-scans/diff", query: query) { f in
            switch (f.status, f.code) {
            case (409, "no_base"): return DiskScanDiffError.noBase
            case (422, "root_mismatch"): return DiskScanDiffError.rootMismatch
            case (422, "path_not_in_scan"): return DiskScanDiffError.pathNotInScan
            default: return DiskScanDiffError.server(f.sentence)
            }
        }
    }

    // MARK: - Daily scan (docs/wire.md §3.1)

    func dailyScan(nodeId: UUID) async throws -> DailyScanState {
        try await call("GET", "/v1/nodes/\(nodeId.uuidString)/daily-scan") {
            Self.dailyError($0, forbidden: "Your role does not allow this.")
        }
    }

    /// Always sends `on`: null follows the org. A nil `hourUtc` keeps the stored hour.
    func setDailyScan(nodeId: UUID, on: Bool?, hourUtc: Int?) async throws -> DailyScanState {
        struct Body: Encodable {
            let on: Bool?
            let hourUtc: Int?
            enum CodingKeys: String, CodingKey { case on, hourUtc = "hour_utc" }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                if let on { try c.encode(on, forKey: .on) } else { try c.encodeNil(forKey: .on) }
                try c.encodeIfPresent(hourUtc, forKey: .hourUtc)
            }
        }
        return try await call("PUT", "/v1/nodes/\(nodeId.uuidString)/daily-scan", body: Body(on: on, hourUtc: hourUtc)) {
            Self.dailyError($0, forbidden: "Only an org admin can change this.")
        }
    }

    /// "Not now" (30 days) or "Never" for the low-disk suggestion.
    func dailyScanHint(nodeId: UUID, never: Bool) async throws {
        try await call("POST", "/v1/nodes/\(nodeId.uuidString)/daily-scan/hint", body: ["action": never ? "never" : "later"]) {
            Self.dailyError($0, forbidden: "Your role does not allow this.")
        }
    }

    private static func dailyError(_ f: Failure, forbidden: String) -> Error {
        switch f.status {
        case 402: return DailyScanError.planLimit
        case 403: return DailyScanError.forbidden(forbidden)
        case 409: return DailyScanError.scansOff
        case 503: return DailyScanError.unavailable
        default: return f.plain
        }
    }

    // MARK: - Cleanup plans (docs/wire.md §3.5)

    func cleanupPlans(nodeID: UUID) async throws -> [CleanupPlan] {
        struct List: Decodable { let plans: [CleanupPlan]? }
        let list: List = try await call("GET", "/v1/nodes/\(nodeID.uuidString)/cleanup-plans", failure: Self.cleanupError)
        return list.plans ?? []
    }

    func cleanupDraft(nodeID: UUID, jobID: UUID?, itemIDs: [String]?, review: Bool) async throws -> CleanupPlan {
        try await call("POST", "/v1/nodes/\(nodeID.uuidString)/cleanup-plans/draft",
                       body: CleanupDraftBody(jobID: jobID, itemIDs: itemIDs, review: review ? true : nil),
                       failure: Self.cleanupError)
    }

    /// Stores a pending plan. It approves nothing.
    func requestCleanupPlan(nodeID: UUID, jobID: UUID, itemIDs: [String], digest: String) async throws -> CleanupPlanReply {
        try await call("POST", "/v1/nodes/\(nodeID.uuidString)/cleanup-plans",
                       body: CleanupDraftBody(jobID: jobID, itemIDs: itemIDs, digest: digest, client: "mac"),
                       failure: Self.cleanupError)
    }

    func dismissCleanupPlan(id: UUID) async throws -> CleanupPlan {
        try await call("POST", "/v1/cleanup-plans/\(id.uuidString)/dismiss", failure: Self.cleanupError)
    }

    // MARK: - Cleanup orders (docs/wire.md §3.6). The app reads them; the web signs.

    func cleanupOrder(id: UUID) async throws -> CleanupOrder {
        try await call("GET", "/v1/cleanup-orders/\(id.uuidString)", failure: Self.cleanupError)
    }

    func cleanupPolicy(nodeID: UUID) async throws -> CleanupPolicy {
        try await call("GET", "/v1/nodes/\(nodeID.uuidString)/cleanup-policy", failure: Self.cleanupError)
    }

    /// The body of the draft and the request routes. Nil keys are left out.
    private struct CleanupDraftBody: Encodable {
        var jobID: UUID?
        var itemIDs: [String]?
        var review: Bool?
        var digest: String?
        var client: String?

        enum CodingKeys: String, CodingKey {
            case review, digest, client
            case jobID = "job_id"
            case itemIDs = "item_ids"
        }
    }

    private static func cleanupError(_ f: Failure) -> Error {
        switch (f.status, f.code) {
        case (402, _): return CleanupPlanError.planLimit
        case (403, _): return CleanupPlanError.forbidden("Your role does not allow this.")
        case (409, "no_scan"): return CleanupPlanError.noScan
        case (409, "digest_mismatch"): return CleanupPlanError.changed
        case (409, "too_many_plans"): return CleanupPlanError.tooMany
        case (409, "conflict"): return CleanupPlanError.notPending
        case (400, "no_items"): return CleanupPlanError.noItems
        case (503, _): return CleanupPlanError.unavailable
        default: return CleanupPlanError.server(f.sentence)
        }
    }

    // MARK: - Alerts (docs/wire.md, `AlertPage`)

    /// The open alerts of the org, for the reachability and the cards of Cloud hosts.
    func openAlerts() async throws -> [CloudAlert] {
        struct List: Decodable { let alerts: [CloudAlert]? }
        let list: List = try await call("GET", "/v1/alerts")
        return list.alerts ?? []
    }

    /// The alerts page of one host: all states, newest 1000.
    func hostAlerts(nodeID: UUID, from: Date, to: Date) async throws -> CloudAlertPage {
        let query = Self.rangeItems(from: from, to: to) + [
            URLQueryItem(name: "state", value: "all"),
            URLQueryItem(name: "host", value: nodeID.uuidString.lowercased()),
            URLQueryItem(name: "limit", value: "1000"),
        ]
        return try await call("GET", "/v1/alerts", query: query, failure: Self.alertError)
    }

    func alertDetail(id: UUID) async throws -> CloudAlertDetail {
        try await call("GET", "/v1/alerts/\(id.uuidString)", failure: Self.alertError)
    }

    @discardableResult
    func markAlert(id: UUID, _ mark: CloudAlertMark) async throws -> CloudAlert {
        let path = "/v1/alerts/\(id.uuidString)"
        switch mark {
        case .ack:
            return try await call("POST", path + "/ack", failure: Self.alertError)
        case .snooze(let until):
            return try await call("POST", path + "/snooze", query: Self.untilItems(until), failure: Self.alertError)
        case .unsnooze:
            return try await call("DELETE", path + "/snooze", failure: Self.alertError)
        }
    }

    func markAlerts(ids: [UUID], _ mark: CloudAlertMark) async throws -> [CloudAlertBulkResult] {
        struct Body: Encodable { let action: String; let ids: [UUID]; let until: Date? }
        struct Reply: Decodable { let results: [CloudAlertBulkResult]? }
        var until: Date?
        if case .snooze(let u) = mark { until = u }
        let reply: Reply = try await call("POST", "/v1/alerts/bulk", body: Body(action: mark.bulkAction, ids: ids, until: until),
                                          failure: Self.alertError)
        return reply.results ?? []
    }

    /// CPU and memory come from the history, disk from the mounts. Other kinds have no series.
    func alertSeries(_ alert: CloudAlert, from: Date, to: Date) async throws -> [MetricPoint] {
        switch alert.group {
        case .cpu, .mem:
            let metric = alert.group == .cpu ? "cpu" : "mem"
            let h = try await history(nodeID: alert.nodeId, metrics: [metric], from: from, to: to)
            return (h.series[metric] ?? []).map { MetricPoint(t: $0.ts, v: $0.value) }
        case .disk:
            var worst: [Date: Double] = [:]
            for m in try await diskHistory(nodeID: alert.nodeId, from: from, to: to).mounts {
                for p in m.points where p.total > 0 {
                    worst[p.ts] = max(worst[p.ts] ?? 0, Double(p.used) / Double(p.total))
                }
            }
            return worst.keys.sorted().map { MetricPoint(t: $0, v: worst[$0] ?? 0) }
        case .health, .long, .agent, .nodata:
            return []
        }
    }

    private static func alertError(_ f: Failure) -> Error {
        switch f.status {
        case 403: return CloudAlertError.forbidden
        case 404: return CloudAlertError.gone
        case 503: return CloudAlertError.unavailable
        default: return CloudAlertError.server(f.sentence)
        }
    }

    // MARK: - AI sessions

    /// Asks the sampler of the node for the detail of one session. The server gives a job (202).
    func requestAgentDetail(nodeID: UUID, pid: Int32, start: Date) async throws -> AgentDetailJob {
        let query = [
            URLQueryItem(name: "pid", value: String(pid)),
            URLQueryItem(name: "start_ts", value: SampleCodec.formatRFC3339UTC(start)),
        ]
        return try await call("POST", "/v1/nodes/\(nodeID.uuidString)/agents/detail", query: query, failure: Self.agentError)
    }

    func agentDetailJob(id: UUID) async throws -> AgentDetailJob {
        try await call("GET", "/v1/agents/details/\(id.uuidString)", failure: Self.agentError)
    }

    /// A 403 gives `AgentClientError.notAllowed` with the text of the server.
    private static func agentError(_ f: Failure) -> Error {
        switch (f.status, f.code) {
        case (403, _): return AgentClientError.notAllowed(f.message ?? "Your role does not allow this.")
        case (409, "sampler_too_old"): return AgentClientError.samplerTooOld
        default: return f.raw
        }
    }

    // MARK: - Transport helpers

    /// An error reply: the status is 400 or higher.
    private struct Failure {
        let status: Int
        let body: Data

        var code: String? { RemoteClient.errorCode(body) }
        var message: String? { RemoteClient.errorMessage(body) }
        var text: String { String(decoding: body, as: UTF8.self) }
        /// The message of the server as a sentence, or the status.
        var sentence: String { message.map(RemoteClient.sentence) ?? "HTTP \(status)" }
        /// The error with the full body.
        var raw: RemoteError { .http(status, text) }
        /// The error with only the message of the server, when it has one.
        var plain: RemoteError { .http(status, message ?? text) }
    }

    /// Sends a request and decodes the reply. `failure` gives the error to throw for an error reply.
    private func call<T: Decodable>(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil,
        failure: (Failure) -> Error = { $0.raw }
    ) async throws -> T {
        try decode(try await call(method, path, query: query, body: body, failure: failure))
    }

    @discardableResult
    private func call(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil,
        failure: (Failure) -> Error = { $0.raw }
    ) async throws -> Data {
        var req: URLRequest
        if query.isEmpty {
            req = URLRequest(url: config.endpoint.appendingPathComponent(path))
        } else {
            // `path` can hold percent codes, which `appendingPathComponent` encodes again.
            var c = URLComponents()
            c.queryItems = query
            req = URLRequest(url: URL(string: config.endpoint.absoluteString + path + "?" + (c.percentEncodedQuery ?? ""))!)
        }
        req.httpMethod = method
        req.addValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.addValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try encoder.encode(body)
        }
        let data: Data, resp: URLResponse
        do {
            (data, resp) = try await urlSession.data(for: req)
        } catch {
            throw RemoteError.transport(error)
        }
        guard let http = resp as? HTTPURLResponse else {
            throw RemoteError.transport(URLError(.badServerResponse))
        }
        if http.statusCode >= 400 { throw failure(Failure(status: http.statusCode, body: data)) }
        return data
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try SampleCodec.decoder().decode(T.self, from: data) }
        catch { throw RemoteError.decode(String(describing: error)) }
    }

    private static func untilItems(_ until: Date?) -> [URLQueryItem] {
        until.map { [URLQueryItem(name: "until", value: SampleCodec.formatRFC3339UTC($0))] } ?? []
    }

    private struct ErrorEnvelope: Decodable {
        struct Err: Decodable { let code: String?; let message: String? }
        let error: Err
    }

    /// The message of a wire.md error envelope.
    nonisolated static func errorMessage(_ data: Data) -> String? {
        (try? JSONDecoder().decode(ErrorEnvelope.self, from: data))?.error.message
    }

    nonisolated static func errorCode(_ data: Data) -> String? {
        (try? JSONDecoder().decode(ErrorEnvelope.self, from: data))?.error.code
    }

    /// "disk scans are off" → "Disk scans are off."
    nonisolated private static func sentence(_ s: String) -> String {
        guard let first = s.first else { return s }
        let t = first.uppercased() + s.dropFirst()
        return t.hasSuffix(".") ? t : t + "."
    }

    // MARK: - WebSocket

    /// Opens a WS connection and invokes `onMessage` for each received
    /// text frame. `lease` selects lease mode (`?lease=1`, docs/wire.md §4).
    /// `onConnect` runs once for each connection, at the first
    /// frame or at the first pong, so callers can refetch state that they
    /// missed. `onDisconnect` runs each time a connection attempt
    /// ends. The loop runs until `cancel()` of the returned stream.
    func openStream(lease: Bool = false,
                    onConnect: (@Sendable () -> Void)? = nil,
                    onDisconnect: (@Sendable () -> Void)? = nil,
                    onMessage: @escaping @Sendable (String) -> Void) -> RemoteStream {
        let stream = RemoteStream()
        stream.start(Task.detached { [weak self] in
            guard let self else { return }
            var errors = StreamErrorLog()
            while !Task.isCancelled {
                do {
                    try await self.streamOnce(stream: stream, lease: lease, onConnect: onConnect, onMessage: onMessage)
                } catch {
                    if !Task.isCancelled, errors.shouldLog(error, now: Date()) {
                        await Logger.shared.warn("stream: connection failed: \(StreamErrorLog.text(error))", category: "cloud")
                    }
                }
                onDisconnect?()
                let jitter = UInt64.random(in: 500...1500) * 1_000_000
                try? await Task.sleep(nanoseconds: jitter)
            }
        })
        return stream
    }

    private func streamOnce(stream: RemoteStream, lease: Bool,
                            onConnect: (@Sendable () -> Void)?,
                            onMessage: @escaping @Sendable (String) -> Void) async throws {
        var components = URLComponents(url: config.endpoint.appendingPathComponent("/v1/stream"), resolvingAgainstBaseURL: false)!
        if components.scheme == "https" {
            components.scheme = "wss"
        } else if components.scheme == "http" {
            components.scheme = "ws"
        }
        if lease { components.queryItems = [URLQueryItem(name: "lease", value: "1")] }
        var req = URLRequest(url: components.url!)
        req.addValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        // URLSession offers permessage-deflate, then fails with "Protocol error" on the
        // frame after a deflated frame. No offer gives plain frames.
        req.setValue("", forHTTPHeaderField: "Sec-WebSocket-Extensions")
        let task = urlSession.webSocketTask(with: req)
        task.resume()
        stream.attach(task)
        defer {
            stream.detach(task)
            task.cancel(with: .normalClosure, reason: nil)
        }

        // A server with no data to replay sends no first frame, so a ping
        // also tells that the connection is up.
        let connect = OnceGate(onConnect)
        task.sendPing { error in
            if error == nil { connect.fire() }
        }
        while !Task.isCancelled {
            let message = try await task.receive()
            connect.fire()
            switch message {
            case .string(let s):
                onMessage(s)
            case .data(let d):
                if let s = String(data: d, encoding: .utf8) { onMessage(s) }
            @unknown default:
                break
            }
        }
    }
}

/// A stream that `RemoteClient.openStream` opened. It sends frames on the
/// open connection and stops the reconnect loop.
final class RemoteStream: @unchecked Sendable {
    private let lock = NSLock()
    private var loop: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?

    fileprivate func start(_ loop: Task<Void, Never>) {
        lock.withLock { self.loop = loop }
    }

    fileprivate func attach(_ task: URLSessionWebSocketTask) {
        lock.withLock { socket = task }
    }

    fileprivate func detach(_ task: URLSessionWebSocketTask) {
        lock.withLock { if socket === task { socket = nil } }
    }

    /// Sends one `view` frame. Without a connection it drops the frame:
    /// the caller sends the view again when the stream connects.
    func send(_ view: LiveView) async {
        guard let task = lock.withLock({ socket }),
              let data = try? JSONEncoder().encode(view) else { return }
        do {
            try await task.send(.string(String(decoding: data, as: UTF8.self)))
        } catch {
            await Logger.shared.debug("stream: view send failed: \(error)", category: "cloud")
        }
    }

    func cancel() {
        let (loop, socket) = lock.withLock { (self.loop, self.socket) }
        loop?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
    }
}

/// Keeps the retry loop of the stream from a flood of log lines. It logs a
/// new kind of error at once, and the same kind again after `repeatEvery`.
struct StreamErrorLog: Sendable {
    static let repeatEvery: TimeInterval = 600

    private var lastKey: String?
    private var lastAt: Date?

    mutating func shouldLog(_ error: Error, now: Date) -> Bool {
        let key = Self.key(error)
        if key == lastKey, let lastAt, now.timeIntervalSince(lastAt) < Self.repeatEvery { return false }
        lastKey = key
        lastAt = now
        return true
    }

    static func text(_ error: Error) -> String {
        "\(key(error)): \(error.localizedDescription)"
    }

    /// The domain and code only: the user info changes at each try.
    private static func key(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }
}

/// Runs a closure at most one time, from any thread.
private final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?

    init(_ action: (@Sendable () -> Void)?) { self.action = action }

    func fire() {
        lock.lock()
        let run = action
        action = nil
        lock.unlock()
        run?()
    }
}

// MARK: - Wire DTOs

struct RemoteAlert: Decodable, Sendable {
    let id: UUID
    let nodeId: UUID
    let metric: String
    let tint: String
    let ackedBy: UUID?
    let snoozedUntil: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case nodeId = "node_id"
        case metric, tint
        case ackedBy = "acked_by"
        case snoozedUntil = "snoozed_until"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        nodeId = try c.decode(UUID.self, forKey: .nodeId)
        metric = try c.decode(String.self, forKey: .metric)
        tint = try c.decode(String.self, forKey: .tint)
        ackedBy = try c.decodeIfPresent(UUID.self, forKey: .ackedBy)
        // The server sends fractional seconds, which `.iso8601` rejects.
        snoozedUntil = try c.decodeIfPresent(String.self, forKey: .snoozedUntil).flatMap(SampleCodec.parseRFC3339UTC)
    }

    /// True while an ack or a snooze silences the alert.
    func isSilenced(at now: Date = Date()) -> Bool {
        ackedBy != nil || (snoozedUntil.map { $0 > now } ?? false)
    }
}

struct RemoteNode: Codable, Sendable, Identifiable {
    var id: UUID
    var displayName: String
    var kind: String
    var sshUser: String?
    var sshHost: String?
    var tags: [String]
    var enabled: Bool
    var iconOnWarn: Bool
    var iconOnCritical: Bool
    var notifyOnWarn: Bool
    var notifyOnCritical: Bool
    var snoozedUntil: Date?
    var favorite: Bool
    /// Nil when the server is older than disk scans.
    var allowDiskScan: Bool?
    /// Only `setAllowCleanup` sends it. A request without it keeps the value of the server.
    var allowCleanup: Bool?
    /// True keeps the process folders on the host. Nil when the server is
    /// older than the switch; an update with nil keeps the stored value.
    var hideProcFolders: Bool?
    /// Nil when the server is older than long-running process alerts.
    var customLongProc: LongProcRule?
    var ignoredProcs: [String]?
    /// The rules of the host (docs/wire.md). Nil when the server is older.
    var thresholdOverrides: ThresholdOverrides?
    var alertOverrides: RemoteAlertOverrides?
    var mutedSignals: MutedSignals?
    var rulesOrigin: RemoteRulesOrigin?
    /// The orders that the sampler accepts ("control", "disk_scan",
    /// "cleanup"). Nil when unknown. A request never sends it.
    var samplerAllows: [String]?
    /// The machine id that the sampler sent. A request never sends it.
    var machineId: String?

    enum CodingKeys: String, CodingKey {
        case id, displayName, kind, sshUser, sshHost, tags, enabled
        case iconOnWarn, iconOnCritical, notifyOnWarn, notifyOnCritical
        case snoozedUntil, favorite, allowDiskScan, allowCleanup, hideProcFolders
        case customLongProc, ignoredProcs
        case thresholdOverrides, alertOverrides, mutedSignals, rulesOrigin
        case samplerAllows, machineId
    }

    /// An unset `thresholdOverrides` goes out as `null`: the server keeps
    /// the stored value when the key is missing, and clears it on `null`.
    /// The other rule keys are sent only when set.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(sshUser, forKey: .sshUser)
        try c.encodeIfPresent(sshHost, forKey: .sshHost)
        try c.encode(tags, forKey: .tags)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(iconOnWarn, forKey: .iconOnWarn)
        try c.encode(iconOnCritical, forKey: .iconOnCritical)
        try c.encode(notifyOnWarn, forKey: .notifyOnWarn)
        try c.encode(notifyOnCritical, forKey: .notifyOnCritical)
        try c.encodeIfPresent(snoozedUntil, forKey: .snoozedUntil)
        try c.encode(favorite, forKey: .favorite)
        try c.encodeIfPresent(allowDiskScan, forKey: .allowDiskScan)
        try c.encodeIfPresent(allowCleanup, forKey: .allowCleanup)
        try c.encodeIfPresent(hideProcFolders, forKey: .hideProcFolders)
        try c.encodeIfPresent(customLongProc, forKey: .customLongProc)
        try c.encodeIfPresent(ignoredProcs, forKey: .ignoredProcs)
        if let thresholdOverrides {
            try c.encode(thresholdOverrides, forKey: .thresholdOverrides)
        } else {
            try c.encodeNil(forKey: .thresholdOverrides)
        }
        try c.encodeIfPresent(alertOverrides, forKey: .alertOverrides)
        try c.encodeIfPresent(mutedSignals, forKey: .mutedSignals)
        try c.encodeIfPresent(rulesOrigin, forKey: .rulesOrigin)
    }
}

extension RemoteNode {
    /// A bad or fractional `snoozedUntil` never fails the decode of a whole
    /// node. The server writes fractional seconds, which `.iso8601` rejects.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        kind = try c.decode(String.self, forKey: .kind)
        sshUser = try c.decodeIfPresent(String.self, forKey: .sshUser)
        sshHost = try c.decodeIfPresent(String.self, forKey: .sshHost)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        enabled = try c.decode(Bool.self, forKey: .enabled)
        iconOnWarn = try c.decode(Bool.self, forKey: .iconOnWarn)
        iconOnCritical = try c.decode(Bool.self, forKey: .iconOnCritical)
        notifyOnWarn = try c.decode(Bool.self, forKey: .notifyOnWarn)
        notifyOnCritical = try c.decode(Bool.self, forKey: .notifyOnCritical)
        snoozedUntil = (try? c.decodeIfPresent(Date.self, forKey: .snoozedUntil))
            ?? (try? c.decodeIfPresent(String.self, forKey: .snoozedUntil)).flatMap { $0 }
            .flatMap { SampleCodec.parseRFC3339UTC($0) ?? ISO8601DateFormatter().date(from: $0) }
        favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        allowDiskScan = try c.decodeIfPresent(Bool.self, forKey: .allowDiskScan)
        allowCleanup = try c.decodeIfPresent(Bool.self, forKey: .allowCleanup)
        hideProcFolders = try c.decodeIfPresent(Bool.self, forKey: .hideProcFolders)
        customLongProc = try c.decodeIfPresent(LongProcRule.self, forKey: .customLongProc)
        ignoredProcs = try c.decodeIfPresent([String].self, forKey: .ignoredProcs)
        thresholdOverrides = try c.decodeIfPresent(ThresholdOverrides.self, forKey: .thresholdOverrides)
        alertOverrides = try c.decodeIfPresent(RemoteAlertOverrides.self, forKey: .alertOverrides)
        mutedSignals = try c.decodeIfPresent(MutedSignals.self, forKey: .mutedSignals)
        rulesOrigin = try c.decodeIfPresent(RemoteRulesOrigin.self, forKey: .rulesOrigin)
        samplerAllows = try? c.decodeIfPresent([String].self, forKey: .samplerAllows)
        machineId = try? c.decodeIfPresent(String.self, forKey: .machineId)
    }
}

extension Node {
    /// Copies what the cloud holds for a Cloud host onto the local node.
    /// Favorite and the SSH fields stay on this Mac.
    mutating func takeCloud(_ r: RemoteNode) {
        cloudFields = r.cloudFields
        snoozedUntil = r.snoozedUntil
    }
}

extension RemoteClient: DailyScanAPI {}

extension RemoteClient: DiskScanDiffAPI {}

extension RemoteClient: CleanupPlanAPI {}

extension RemoteClient: Enroller {
    func enroll(nodeID: UUID, displayName: String, machineID: String?) async throws -> Enrollment {
        struct Body: Encodable {
            let displayName: String
            let nodeId: UUID
            let machineId: String?

            enum CodingKeys: String, CodingKey {
                case displayName = "display_name"
                case nodeId = "node_id"
                case machineId = "machine_id"
            }
        }
        return try await call("POST", "/v1/sampler/enroll",
                              body: Body(displayName: displayName, nodeId: nodeID, machineId: machineID))
    }
}
