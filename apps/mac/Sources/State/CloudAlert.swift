import Foundation

/// One alert of the cloud (`wire.Alert`). The open list leaves the page
/// fields (start, end, peak, severity, state, node_name) empty. An alert
/// that an event opened has no value until the next list load.
struct CloudAlert: Decodable, Sendable, Identifiable, Equatable {
    struct Proc: Decodable, Sendable, Equatable {
        var key: String?
        var pid: Int32?
        var name: String
        var cmd: String?
    }

    struct Agent: Decodable, Sendable, Equatable {
        var kind: String?
        var title: String?
        var limit: String?
    }

    let id: UUID
    let nodeId: UUID
    var kind: String
    var metric: String
    var tint: String
    var ts: Date?
    var value: Double?
    var ackedBy: UUID?
    var ackedAt: Date?
    var snoozedUntil: Date?
    var proc: Proc?
    var agent: Agent?
    var start: Date?
    var end: Date?
    var peak: Double?
    var severity: String?
    /// The state at the time of the request.
    var serverState: String?
    var nodeName: String?
    /// The NFS source of an `nfs/<source>` alert.
    var source: String?

    enum CodingKeys: String, CodingKey {
        case id, kind, metric, tint, ts, value, proc, agent, start, end, peak, severity, source
        case serverState = "state"
        case nodeId = "node_id"
        case ackedBy = "acked_by"
        case ackedAt = "acked_at"
        case snoozedUntil = "snoozed_until"
        case nodeName = "node_name"
    }

    init(id: UUID, nodeId: UUID, kind: String, metric: String, tint: String, ts: Date? = nil, value: Double? = nil,
         ackedBy: UUID? = nil, ackedAt: Date? = nil, snoozedUntil: Date? = nil, proc: Proc? = nil, agent: Agent? = nil,
         start: Date? = nil, end: Date? = nil, peak: Double? = nil, severity: String? = nil, serverState: String? = nil,
         source: String? = nil) {
        self.id = id
        self.nodeId = nodeId
        self.kind = kind
        self.metric = metric
        self.tint = tint
        self.ts = ts
        self.value = value
        self.ackedBy = ackedBy
        self.ackedAt = ackedAt
        self.snoozedUntil = snoozedUntil
        self.proc = proc
        self.agent = agent
        self.start = start
        self.end = end
        self.peak = peak
        self.severity = severity
        self.serverState = serverState
        self.source = source
    }

    /// The state of the server: resolved, then acked, then snoozed.
    func state(at now: Date) -> CloudAlertState {
        if end != nil || serverState == CloudAlertState.resolved.rawValue { return .resolved }
        if ackedBy != nil { return .acked }
        if let snoozedUntil, snoozedUntil > now { return .snoozed }
        return .open
    }

    /// The worst tint of the alert.
    var worst: ThresholdTint {
        (severity ?? tint) == "critical" ? .critical : .warn
    }

    var startDate: Date? { start ?? ts }

    /// An NFS alert of one source.
    var isNFS: Bool { metric.hasPrefix("nfs/") }

    /// The NFS source: the `source` field, else the part of the metric after `nfs/`.
    var nfsSource: String? {
        guard isNFS else { return nil }
        return source ?? String(metric.dropFirst("nfs/".count))
    }

    var group: CloudAlertKind {
        switch kind {
        case "long_process": return .long
        case "agent_session": return .agent
        case "reachability_changed": return .nodata
        default: break
        }
        if metric == "reachability" { return .nodata }
        if kind == "threshold_crossed" {
            switch metric.split(separator: "/").first.map(String.init) {
            case "cpu": return .cpu
            case "mem": return .mem
            case "disk": return .disk
            default: break
            }
        }
        return .health
    }

    /// What the alert is about, as the web says it: "Disk / at 94%".
    func title(now: Date) -> String {
        switch group {
        case .long: return "Long-running \(proc?.name ?? "process")"
        case .nodata:
            let since = startDate.map { now.timeIntervalSince($0) } ?? 0
            return end == nil ? "No data for \(ShortDuration.long(since))" : "No data"
        case .health:
            if let src = nfsSource { return "NFS server drops connections (\(src))" }
            if metric == "kernel_panics" { return "Kernel panics\(peakText.map { " at \($0)" } ?? "")" }
            return "\(healthName)\(peakText.map { " at \($0)" } ?? "")"
        case .agent: return "\(agent?.title ?? agent?.kind ?? "AI session") over limit"
        case .cpu, .mem, .disk:
            var name = group.displayName
            if group == .disk, let mount = metric.split(separator: "/", maxSplits: 1).dropFirst().first {
                name += " \(mount)"
            }
            return "\(name)\(peakText.map { " at \($0)" } ?? "")"
        }
    }

    /// The second line of a row.
    var detail: String {
        switch group {
        case .long: return proc?.cmd.flatMap { $0.isEmpty ? nil : $0 } ?? "Over the long-running rule"
        case .nodata: return "No samples from the host"
        case .health: return "Health check"
        case .agent: return "Limit \(agent?.limit ?? "session")"
        case .cpu, .mem, .disk: return worst == .critical ? "Over the critical limit" : "Over the warn limit"
        }
    }

    private var healthName: String {
        metric.hasPrefix("health/") ? String(metric.dropFirst("health/".count)) : metric
    }

    /// The value now in the unit of the kind. Nil when it is not known.
    var valueText: String? { value.flatMap(format) }

    /// The highest value. Nil when the list has no peak.
    var peakText: String? { (peak ?? value).flatMap(format) }

    private func format(_ v: Double) -> String? {
        switch group {
        case .cpu, .mem, .disk: return "\(Int((v * 100).rounded()))%"
        case .long: return String(format: "%.2f cores", v / 100)
        case .health: return String(format: "%g", (v * 10).rounded() / 10)
        case .agent: return "\(Int(v.rounded()))%"
        case .nodata: return nil
        }
    }
}

enum CloudAlertState: String, Sendable {
    case open, acked, snoozed, resolved
}

/// The kind of the filter menu of the web.
enum CloudAlertKind: String, Sendable {
    case cpu, mem, disk, health, long, agent, nodata

    var displayName: String {
        switch self {
        case .cpu: return "CPU"
        case .mem: return "Memory"
        case .disk: return "Disk"
        case .health: return "Health check"
        case .long: return "Long-running"
        case .agent: return "AI sessions"
        case .nodata: return "No data"
        }
    }
}

/// The state tabs of the alerts page (`AlertTab` of the web).
enum CloudAlertFilter: String, CaseIterable, Identifiable, Sendable {
    case open, action, resolved, all

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .open: return "Open"
        case .action: return "Needs action"
        case .resolved: return "Resolved"
        case .all: return "All"
        }
    }

    func matches(_ s: CloudAlertState) -> Bool {
        switch self {
        case .open: return s != .resolved
        case .action: return s == .open
        case .resolved: return s == .resolved
        case .all: return true
        }
    }
}

/// The count of each state tab (`AlertCounts` of the web).
struct CloudAlertCounts: Decodable, Sendable, Equatable {
    var open = 0
    var action = 0
    var resolved = 0
    var all = 0

    subscript(f: CloudAlertFilter) -> Int {
        switch f {
        case .open: return open
        case .action: return action
        case .resolved: return resolved
        case .all: return all
        }
    }
}

/// The body of `GET /v1/alerts` with a state.
struct CloudAlertPage: Decodable, Sendable {
    var alerts: [CloudAlert]
    var total: Int?
    var truncated: Bool?
    var clamped: Bool?
    var counts: CloudAlertCounts?
}

/// One entry of the timeline of an alert.
struct CloudAlertLine: Decodable, Sendable, Equatable {
    let ts: Date
    let kind: String
    var tint: String?
    var user: UUID?
    var until: Date?
    var text: String?
}

/// The body of `GET /v1/alerts/{id}`.
struct CloudAlertDetail: Decodable, Sendable, Equatable {
    struct Limits: Decodable, Sendable, Equatable {
        let warn: Double
        let critical: Double
    }

    let alert: CloudAlert
    var limits: Limits?
    var timeline: [CloudAlertLine]?
}

/// An ack or a snooze change. `until` nil ends the snooze.
enum CloudAlertMark: Equatable, Sendable {
    case ack
    case snooze(until: Date)
    case unsnooze

    /// The action name of `POST /v1/alerts/bulk`.
    var bulkAction: String {
        switch self {
        case .ack: return "ack"
        case .snooze: return "snooze"
        case .unsnooze: return "unsnooze"
        }
    }
}

/// The result of one id of a bulk request.
struct CloudAlertBulkResult: Decodable, Sendable {
    let id: UUID
    var alert: CloudAlert?
    var error: String?
}

enum CloudAlertError: LocalizedError, Equatable {
    case forbidden
    case unavailable
    case gone
    case server(String)

    var errorDescription: String? {
        switch self {
        case .forbidden: return "Your role does not allow this."
        case .unavailable: return "The cloud has no alert history now. Try again later."
        case .gone: return "The alert is closed or gone."
        case .server(let msg): return msg
        }
    }
}

/// The alert routes of the cloud. `RemoteClient` is the real one.
@MainActor
protocol CloudAlertAPI: AnyObject {
    /// The alerts of one host that were open in the range, with all states.
    func hostAlerts(nodeID: UUID, from: Date, to: Date) async throws -> CloudAlertPage
    func alertDetail(id: UUID) async throws -> CloudAlertDetail
    func markAlert(id: UUID, _ mark: CloudAlertMark) async throws -> CloudAlert
    func markAlerts(ids: [UUID], _ mark: CloudAlertMark) async throws -> [CloudAlertBulkResult]
    /// The values around an alert, for the sparkline. Empty when no route has them.
    func alertSeries(_ alert: CloudAlert, from: Date, to: Date) async throws -> [MetricPoint]
}

/// What the stream says about the alerts of a host.
enum CloudAlertSignal: Sendable {
    /// `alert_updated`: an ack or a snooze changed.
    case updated(RemoteAlert)
    /// `event`: an alert opened, changed or closed.
    case event(StreamEvent)
}

/// The alert frames of the stream, for each node.
@MainActor
final class CloudAlertFeed {
    private var subs: [UUID: (node: UUID, cont: AsyncStream<CloudAlertSignal>.Continuation)] = [:]

    func subscribe(nodeID: UUID) -> AsyncStream<CloudAlertSignal> {
        let key = UUID()
        let (stream, cont) = AsyncStream<CloudAlertSignal>.makeStream()
        subs[key] = (nodeID, cont)
        cont.onTermination = { [weak self] _ in
            Task { @MainActor in self?.subs[key] = nil }
        }
        return stream
    }

    func publish(_ signal: CloudAlertSignal, node: UUID) {
        for sub in subs.values where sub.node == node { sub.cont.yield(signal) }
    }
}

/// The open alerts of the org, for the cards of Cloud hosts.
struct CloudOpenAlerts {
    private(set) var byID: [UUID: CloudAlert] = [:]

    mutating func replace(_ list: [CloudAlert]) {
        byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
    }

    /// Opens, changes or closes the alert of an event. Returns the node of
    /// a change. A tint of ok closes the alert.
    mutating func apply(_ e: StreamEvent) -> UUID? {
        guard let tint = e.tint else { return nil }
        let id = e.alertId ?? byID.values.first { $0.nodeId == e.nodeId && $0.metric == (e.metric ?? "") }?.id
        if tint == "ok" {
            guard let id, byID.removeValue(forKey: id) != nil else { return nil }
            return e.nodeId
        }
        guard let id else { return nil }
        if var a = byID[id] {
            a.tint = tint
            if tint == "critical" { a.severity = tint }
            byID[id] = a
        } else {
            byID[id] = CloudAlert(id: id, nodeId: e.nodeId, kind: e.kind, metric: e.metric ?? "", tint: tint, ts: Date())
        }
        return e.nodeId
    }

    /// Takes the ack and the snooze of an `alert_updated` frame.
    mutating func apply(_ u: RemoteAlert) -> UUID? {
        guard var a = byID[u.id] else { return nil }
        a.ackedBy = u.ackedBy
        a.snoozedUntil = u.snoozedUntil
        byID[u.id] = a
        return a.nodeId
    }

    func alerts(for node: UUID) -> [CloudAlert] {
        byID.values.filter { $0.nodeId == node }
    }

    /// The first snooze end after `now`. The tint changes then.
    func nextExpiry(after now: Date) -> Date? {
        byID.values.compactMap { a in a.ackedBy == nil ? a.snoozedUntil.flatMap { $0 > now ? $0 : nil } : nil }.min()
    }
}
