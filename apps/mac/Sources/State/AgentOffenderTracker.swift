import Foundation

/// The four limits of `AISessionRule`.
enum AISessionLimitKind: String, CaseIterable, Sendable {
    case sessionCPU, sessionHostShare, sessionMemory, allAI

    /// The limit names of the server `AgentOver`.
    init?(wireLimit: String) {
        switch wireLimit {
        case "sessionCpu": self = .sessionCPU
        case "sessionHost": self = .sessionHostShare
        case "sessionMem": self = .sessionMemory
        case "totalCpu": self = .allAI
        default: return nil
        }
    }

    var wireLimit: String {
        switch self {
        case .sessionCPU: return "sessionCpu"
        case .sessionHostShare: return "sessionHost"
        case .sessionMemory: return "sessionMem"
        case .allAI: return "totalCpu"
        }
    }

    /// "Session CPU ≥ 50% of host for 2 min".
    func ruleText(_ rule: AISessionRule) -> String {
        let l = rule.limit(self)
        let pct = Int(l.pct.rounded())
        let time = SustainPicker.label(l.sustainSeconds)
        switch self {
        case .sessionCPU: return "Session CPU ≥ \(pct)% for \(time)"
        case .sessionHostShare: return "Session CPU ≥ \(pct)% of host for \(time)"
        case .sessionMemory: return "Session memory ≥ \(pct)% of host for \(time)"
        case .allAI: return "All AI sessions ≥ \(pct)% of host CPU for \(time)"
        }
    }
}

/// One AI session (or all sessions) over one limit for the sustain time.
struct AgentOffender: Sendable, Equatable, Identifiable {
    /// Nil for the "all AI" limit.
    let key: AgentKey?
    let limit: AISessionLimitKind
    let critical: Bool
    var since: Date
    /// In the unit of the limit: percent of one core, or percent of the host.
    let value: Double
    let title: String
    let agent: String
    let driver: String?
    /// Latest CPU (top convention) and memory of the session, or of all sessions.
    let cpuPct: Double
    let rss: Int64
    let top: AgentTop?
    /// The detail that was read when the alert opened.
    var trace: AgentDetail?

    var id: String { Self.id(key, limit) }

    static func id(_ key: AgentKey?, _ limit: AISessionLimitKind) -> String {
        guard let key else { return "all:\(limit.rawValue)" }
        return "\(key.pid):\(Int(key.start.timeIntervalSince1970)):\(limit.rawValue)"
    }

    /// The over-limit row of the Agents tab. The "all AI" limit has no session row.
    var asOver: AgentOver? {
        guard let key else { return nil }
        return AgentOver(pid: key.pid, startTS: key.start, limit: limit.wireLimit, level: critical ? "critical" : "warn", since: since)
    }

    var tint: ThresholdTint { critical ? .critical : .warn }

    /// The path from the driver to the heaviest process, with usage. Nil without a trace.
    var traceText: String? {
        guard let trace, let agent = trace.agent else { return nil }
        let list = AgentList(
            total: 1, active: 1, cpuPct: agent.cpuPct, rss: agent.rss, procs: agent.procs,
            idle: AgentIdle(count: 0, cpuPct: 0, rss: 0), items: [agent]
        )
        let tree = AgentTree(list: list, procs: [], grouping: .driver, details: [trace.key: trace])
        let session = AgentRowID.session(trace.key)
        return tree.traceText(to: tree.node(session)?.heaviest?.id ?? session)
    }

    /// The last two names on the path to the heaviest process, "swift-test › swiftpm-testing-helper".
    var heaviestPath: String? {
        guard let trace else { return top?.name }
        let rows = Dictionary(trace.tree.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        guard let hot = trace.tree.max(by: { $0.cpuPct < $1.cpuPct }) else { return top?.name }
        var names = [hot.name]
        var next = hot.ppid
        while let pid = next, pid != trace.pid, let row = rows[pid], names.count < 2 {
            names.insert(row.name, at: 0)
            next = row.ppid
        }
        return names.joined(separator: " › ")
    }

    /// CPU of the heaviest process, from the trace or the `top` of the item.
    var heaviestCPU: Double? {
        trace?.tree.map(\.cpuPct).max() ?? top?.cpuPct
    }
}

/// Follows the AI sessions of one local or SSH host with the window rules of
/// the long processes. Each (session, limit) pair has its own window.
struct AgentOffenderTracker: Sendable {
    private struct Key: Hashable, Sendable {
        let agent: AgentKey?
        let limit: AISessionLimitKind
    }

    private struct Entry: Sendable {
        var window: HighWindow
        var offender: AgentOffender
        /// False when the latest sample did not list the session.
        var present = true
    }

    private struct Subject {
        let key: AgentKey?
        let title: String
        let agent: String
        let driver: String?
        let cpuPct: Double
        let rss: Int64
        let top: AgentTop?
    }

    private var entries: [Key: Entry] = [:]

    mutating func reset() { entries.removeAll() }

    /// Feeds one sample. A session that is not in the list goes low. `cores`
    /// and `memTotal` size the host limits: without them these limits stay low.
    mutating func observe(
        _ list: AgentList, at t: Date, cores: Int?, memTotal: Int64?, rule: AISessionRule
    ) -> [AgentOffender] {
        guard rule.enabled else {
            entries.removeAll()
            return []
        }
        if let latest = entries.values.map(\.window.lastAt).max(), t < latest { entries.removeAll() }

        var subjects = list.items.map { i in
            Subject(
                key: i.key, title: i.displayTitle, agent: i.agentName, driver: i.primaryDriver?.kind,
                cpuPct: i.cpuPct, rss: i.rss, top: i.top
            )
        }
        subjects += (list.idle.items ?? []).map { i in
            Subject(
                key: i.key, title: AgentSeries.title(of: i), agent: AgentNames.agent(i.kind), driver: i.driver,
                cpuPct: i.cpuPct, rss: i.rss, top: nil
            )
        }
        var seen = Set<Key>()
        for s in subjects {
            for kind in [AISessionLimitKind.sessionCPU, .sessionHostShare, .sessionMemory] {
                feed(kind, s, at: t, cores: cores, memTotal: memTotal, rule: rule, seen: &seen)
            }
        }
        let all = Subject(key: nil, title: "All AI sessions", agent: "", driver: nil, cpuPct: list.cpuPct, rss: list.rss, top: nil)
        feed(.allAI, all, at: t, cores: cores, memTotal: memTotal, rule: rule, seen: &seen)

        for key in entries.keys where !seen.contains(key) {
            guard var e = entries[key] else { continue }
            e.present = false
            e.window.record(high: false, at: t, sustain: Double(rule.limit(key.limit).sustainSeconds))
            entries[key] = e
        }
        entries = entries.filter { $0.value.window.hasHigh }
        return flagged()
    }

    func flagged() -> [AgentOffender] {
        entries.values.compactMap { e -> AgentOffender? in
            guard e.window.flagged, e.present, let since = e.window.highSince else { return nil }
            var o = e.offender
            o.since = since
            return o
        }
        .sorted {
            if $0.critical != $1.critical { return $0.critical }
            return $0.value != $1.value ? $0.value > $1.value : $0.id < $1.id
        }
    }

    private mutating func feed(
        _ kind: AISessionLimitKind, _ s: Subject, at t: Date, cores: Int?, memTotal: Int64?,
        rule: AISessionRule, seen: inout Set<Key>
    ) {
        let limit = rule.limit(kind)
        guard limit.enabled else { return }
        let value: Double?
        switch kind {
        case .sessionCPU: value = s.cpuPct
        case .sessionHostShare, .allAI: value = cores.flatMap { $0 > 0 ? s.cpuPct / Double($0) : nil }
        case .sessionMemory: value = memTotal.flatMap { $0 > 0 ? Double(s.rss) / Double($0) * 100 : nil }
        }
        let key = Key(agent: s.key, limit: kind)
        let high = value.map { $0 >= limit.pct } ?? false
        seen.insert(key)
        if entries[key] == nil, !high { return }
        var e = entries[key] ?? Entry(window: HighWindow(lastAt: t), offender: Self.offender(kind, s, limit, value ?? 0, t))
        e.offender = Self.offender(kind, s, limit, value ?? 0, t)
        e.present = true
        e.window.record(high: high, at: t, sustain: Double(limit.sustainSeconds))
        entries[key] = e
    }

    private static func offender(
        _ kind: AISessionLimitKind, _ s: Subject, _ limit: AISessionLimit, _ value: Double, _ since: Date
    ) -> AgentOffender {
        AgentOffender(
            key: s.key, limit: kind, critical: limit.critical, since: since, value: value, title: s.title,
            agent: s.agent, driver: s.driver, cpuPct: s.cpuPct, rss: s.rss, top: s.top
        )
    }
}

/// Reads the detail of each new offender one time, for the trace of its alert.
@MainActor
final class AgentTraceRecorder {
    private struct Request: Hashable {
        let host: UUID
        let offender: String
    }

    private let clientFor: @MainActor (UUID) -> (any AgentHostClient)?
    private var requested: Set<Request> = []

    init(clientFor: @escaping @MainActor (UUID) -> (any AgentHostClient)?) {
        self.clientFor = clientFor
    }

    /// Starts a read for each offender that has no trace yet. A closed alert can read again.
    func sync(host: UUID, vm: ServerViewModel) {
        let ids = Set(vm.agentOffenders.map(\.id))
        requested = requested.filter { $0.host != host || ids.contains($0.offender) }
        for o in vm.agentOffenders where o.trace == nil && !requested.contains(Request(host: host, offender: o.id)) {
            Task { await capture(host: host, offender: o, into: vm) }
        }
    }

    /// The trace stays if the session ends later: a failed read changes nothing.
    func capture(host: UUID, offender: AgentOffender, into vm: ServerViewModel) async {
        guard offender.trace == nil, let key = offender.key,
              requested.insert(Request(host: host, offender: offender.id)).inserted,
              let client = clientFor(host) else { return }
        do {
            vm.setTrace(try await client.detail(of: key), for: offender.id)
        } catch {
            Logger.shared.warn(
                "agents: trace failed: \(SamplerInvokeError.shortDescription(for: error))",
                category: "agents", hostID: host, host: vm.hostname
            )
        }
    }
}
