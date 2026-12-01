import Foundation

// The rows of the Agents tab. Pure values: no SwiftUI.

enum AgentGrouping: String, CaseIterable, Identifiable, Sendable {
    case driver, session

    var id: String { rawValue }
    var displayName: String { self == .driver ? "By driver" : "By session" }
}

enum AgentRowKind: Sendable, Equatable {
    case driver, session, process, idle
}

/// The id stays the same from one sample to the next, so the open state and the selection stay.
struct AgentRowID: Hashable, Sendable {
    let raw: String

    static let idle = AgentRowID(raw: "idle")

    static func driver(kind: String, pid: Int32?) -> AgentRowID {
        AgentRowID(raw: "d:\(kind):\(pid ?? 0)")
    }

    static func session(_ key: AgentKey) -> AgentRowID {
        AgentRowID(raw: "s:\(key.pid):\(Int(key.start.timeIntervalSince1970))")
    }

    static func process(pid: Int32, start: Date?) -> AgentRowID {
        AgentRowID(raw: "p:\(pid):\(start.map { Int($0.timeIntervalSince1970) } ?? 0)")
    }
}

struct AgentNode: Identifiable, Sendable, Equatable {
    let id: AgentRowID
    let kind: AgentRowKind
    let title: String
    let subtitle: String
    let pid: Int32?
    let started: Date?
    let ownCPU: Double
    let ownRSS: Int64
    var children: [AgentNode] = []
    /// Sums of the node and all nodes under it. A session counts its own
    /// processes (from the item) and its sub-agents, not the visible rows.
    let cpu: Double
    let rss: Int64
    let procs: Int
    let sessions: Int
    var item: AgentItem?
    var idleItem: AgentIdleItem?
    var proc: ProcSample?
    var driver: AgentDriver?
    var over: AgentOver?
    var isSubAgent = false

    /// The process row under the node with the most own CPU.
    var heaviest: AgentNode? {
        var best: AgentNode?
        func walk(_ n: AgentNode) {
            if n.kind == .process, n.ownCPU > (best?.ownCPU ?? -1) { best = n }
            n.children.forEach(walk)
        }
        children.forEach(walk)
        return best
    }

    /// Rows under the node. A session counts at least its processes.
    var descendantCount: Int {
        func count(_ n: AgentNode) -> Int { n.children.reduce(0) { $0 + 1 + count($1) } }
        let visible = count(self)
        return kind == .session ? max(visible, procs - 1) : visible
    }

    fileprivate func matches(_ q: String) -> Bool {
        var parts: [String?] = [title, pid.map(String.init), item?.kind, idleItem?.kind, idleItem?.driver, proc?.name, proc?.cmd]
        if let item {
            parts += [item.agentName, item.cwd, item.repo, item.session?.id]
            parts += (item.drivers ?? []).flatMap { [AgentNames.driver($0.kind), $0.label] }
        }
        if let idleItem { parts += [AgentNames.agent(idleItem.kind), idleItem.driver.map(AgentNames.driver)] }
        if let driver { parts += [AgentNames.driver(driver.kind), driver.label] }
        return parts.contains { $0?.lowercased().contains(q) ?? false }
    }
}

struct AgentVisibleRow: Identifiable, Sendable {
    let node: AgentNode
    let depth: Int
    let isOpen: Bool

    var id: AgentRowID { node.id }
}

struct AgentSummary: Sendable, Equatable {
    let cpu: Double
    let rss: Int64
    let procs: Int
    let sessions: Int
    let active: Int
    let overCount: Int
    /// CPU of the other processes, in the unit of `cpu` (100 is one core).
    let otherCPU: Double
}

struct AgentTree: Sendable, Equatable {
    private(set) var roots: [AgentNode]
    let summary: AgentSummary
    private let index: [AgentRowID: AgentNode]
    private let parents: [AgentRowID: AgentRowID]
    fileprivate let source: Source

    fileprivate struct Source: Sendable {
        let list: AgentList
        let procs: [ProcSample]
        let grouping: AgentGrouping
        let offenders: [AgentKey: AgentOver]
        let hostCPUPct: Double?
        let cores: Int?
        let details: [AgentKey: AgentDetail]
    }

    /// `hostCPUPct` is the CPU of the host, from 0 to 100.
    init(
        list: AgentList, procs: [ProcSample], grouping: AgentGrouping,
        offenders: [AgentKey: AgentOver] = [:], hostCPUPct: Double? = nil, cores: Int? = nil,
        details: [AgentKey: AgentDetail] = [:]
    ) {
        self.init(source: Source(
            list: list, procs: procs, grouping: grouping, offenders: offenders,
            hostCPUPct: hostCPUPct, cores: cores, details: details
        ))
    }

    private init(source: Source) {
        let roots = Builder(source).roots()
        self.init(roots: roots, source: source, summary: Self.summary(of: roots, source: source))
    }

    private init(roots: [AgentNode], source: Source, summary: AgentSummary) {
        self.roots = roots
        self.source = source
        self.summary = summary
        var index: [AgentRowID: AgentNode] = [:]
        var parents: [AgentRowID: AgentRowID] = [:]
        func link(_ n: AgentNode, parent: AgentRowID?) {
            index[n.id] = index[n.id] ?? n
            if let parent, parents[n.id] == nil { parents[n.id] = parent }
            n.children.forEach { link($0, parent: n.id) }
        }
        roots.forEach { link($0, parent: nil) }
        self.index = index
        self.parents = parents
    }

    static func == (a: AgentTree, b: AgentTree) -> Bool {
        a.roots == b.roots && a.summary == b.summary
    }

    // MARK: Queries

    func node(_ id: AgentRowID) -> AgentNode? { index[id] }

    func parent(of id: AgentRowID) -> AgentRowID? { parents[id] }

    /// The nodes from the root to the node.
    func path(to id: AgentRowID) -> [AgentNode] {
        var out: [AgentNode] = []
        var cur: AgentRowID? = id
        while let c = cur, let n = index[c], out.count < 64 {
            out.insert(n, at: 0)
            cur = parents[c]
        }
        return out
    }

    /// The session row itself, or the session row that holds the node.
    func session(of id: AgentRowID) -> AgentNode? {
        path(to: id).last { $0.kind == .session }
    }

    /// The first session row over the limit, in row order.
    var firstOver: AgentNode? {
        func find(_ n: AgentNode) -> AgentNode? {
            if n.over != nil { return n }
            for c in n.children { if let f = find(c) { return f } }
            return nil
        }
        for r in roots { if let f = find(r) { return f } }
        return nil
    }

    /// All driver rows open.
    func defaultExpanded() -> Set<AgentRowID> {
        Set(roots.filter { $0.kind == .driver }.map(\.id))
    }

    /// The rows that "Expand all" opens. The idle row stays closed.
    func expandableIDs() -> Set<AgentRowID> {
        Set(index.values.filter { !$0.children.isEmpty && $0.kind != .idle }.map(\.id))
    }

    func visibleRows(expanded: Set<AgentRowID>, filterActive: Bool) -> [AgentVisibleRow] {
        var out: [AgentVisibleRow] = []
        func walk(_ n: AgentNode, _ depth: Int) {
            let open = !n.children.isEmpty && (filterActive || expanded.contains(n.id))
            out.append(AgentVisibleRow(node: n, depth: depth, isOpen: open))
            if open { n.children.forEach { walk($0, depth + 1) } }
        }
        roots.forEach { walk($0, 0) }
        return out
    }

    // MARK: Changes

    /// Puts the rows of `detail.tree` under the session row, also an idle one.
    func replacing(processesOf key: AgentKey, with detail: AgentDetail) -> AgentTree {
        var details = source.details
        details[key] = detail
        return AgentTree(source: Source(
            list: source.list, procs: source.procs, grouping: source.grouping, offenders: source.offenders,
            hostCPUPct: source.hostCPUPct, cores: source.cores, details: details
        ))
    }

    /// Keeps the nodes that match and their ancestors. Sums stay as they are.
    func filtered(_ text: String) -> AgentTree {
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return self }
        func prune(_ n: AgentNode) -> AgentNode? {
            let kids = n.children.compactMap(prune)
            guard n.matches(q) || !kids.isEmpty else { return nil }
            var copy = n
            copy.children = kids
            return copy
        }
        return AgentTree(roots: roots.compactMap(prune), source: source, summary: summary)
    }

    // MARK: Text

    /// The path with usage, for "Copy trace".
    func traceText(to id: AgentRowID) -> String {
        path(to: id).map { n -> String in
            switch n.kind {
            case .driver:
                let label = n.driver?.label.isEmpty == false ? n.driver!.label : ""
                return label.isEmpty ? n.title : "\(n.title) (\(label))"
            case .session:
                let kind = n.item?.kind ?? n.idleItem?.kind ?? ""
                return "\(AgentNames.agent(kind)) \(n.pid ?? 0) \"\(n.title)\" \(AgentText.cpu(n.cpu))"
            case .process:
                return "\(n.title) \(n.pid ?? 0) \(AgentText.cpu(n.ownCPU))"
            case .idle:
                return n.title
            }
        }
        .joined(separator: " > ")
    }

    // MARK: Summary

    private static func summary(of roots: [AgentNode], source: Source) -> AgentSummary {
        let list = source.list
        var over = 0
        func walk(_ n: AgentNode) {
            if n.over != nil { over += 1 }
            n.children.forEach(walk)
        }
        roots.forEach(walk)
        var other = 0.0
        if let pct = source.hostCPUPct, let cores = source.cores {
            other = max(0, pct * Double(cores) - list.cpuPct)
        }
        return AgentSummary(
            cpu: list.cpuPct, rss: list.rss, procs: list.procs, sessions: list.total,
            active: list.active, overCount: over, otherCPU: other
        )
    }
}

// MARK: - Builder

private struct Builder {
    let source: AgentTree.Source
    let items: [AgentItem]
    let byPid: [Int32: AgentItem]
    let rowsByAgent: [Int32: [ProcSample]]
    var subs: [Int32: [AgentItem]] = [:]
    var subKeys: Set<AgentKey> = []
    let agentPids: Set<Int32>

    init(_ s: AgentTree.Source) {
        source = s
        items = s.list.items
        byPid = Dictionary(items.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        agentPids = Set(items.map(\.pid)).union((s.list.idle.items ?? []).map(\.pid))
        rowsByAgent = Dictionary(grouping: s.procs.filter { $0.agentPid != nil }, by: { $0.agentPid! })
        for i in items {
            guard let p = parentItem(of: i), isSub(i) else { continue }
            subs[p.pid, default: []].append(i)
            subKeys.insert(i.key)
        }
    }

    private func parentItem(of i: AgentItem) -> AgentItem? {
        guard let p = i.parentPid, p != 0, p != i.pid else { return nil }
        return byPid[p]
    }

    /// A loop of parents makes top rows.
    private func isSub(_ i: AgentItem) -> Bool {
        var cur = parentItem(of: i)
        var steps = 0
        while let c = cur, steps <= items.count {
            if c.key == i.key { return false }
            cur = parentItem(of: c)
            steps += 1
        }
        return parentItem(of: i) != nil
    }

    func roots() -> [AgentNode] {
        let sessions = items.filter { !subKeys.contains($0.key) }.map { session($0) }
        var out: [AgentNode]
        switch source.grouping {
        case .session:
            out = sessions.sorted(by: Self.byCPU)
        case .driver:
            var groups: [AgentRowID: [AgentNode]] = [:]
            var order: [AgentRowID] = []
            for s in sessions {
                let d = s.item?.primaryDriver
                let id = AgentRowID.driver(kind: d?.kind ?? "none", pid: d?.pid)
                if groups[id] == nil { order.append(id) }
                groups[id, default: []].append(s)
            }
            out = order.map { driverNode(id: $0, sessions: groups[$0]!) }.sorted(by: Self.byCPU)
        }
        let idle = source.list.idle
        if idle.count > 0 || !(idle.items ?? []).isEmpty {
            out.append(idleNode(idle))
        }
        return out
    }

    private static func byCPU(_ a: AgentNode, _ b: AgentNode) -> Bool {
        if a.cpu != b.cpu { return a.cpu > b.cpu }
        if a.title != b.title { return a.title < b.title }
        return a.id.raw < b.id.raw
    }

    // MARK: Sessions

    private func session(_ i: AgentItem) -> AgentNode {
        let subNodes = (subs[i.pid] ?? []).map { session($0) }
        let rows = source.details[i.key]?.tree ?? rowsByAgent[i.pid] ?? []
        let kids = (subNodes + procNodes(rows, root: i.pid)).sorted(by: Self.byCPU)
        let driver = i.primaryDriver
        var parts: [String] = []
        if subKeys.contains(i.key) { parts.append("sub-agent") }
        parts.append(i.agentName)
        if source.grouping == .session, let d = driver { parts.append(d.displayName) }
        if i.session?.status == "idle" { parts.append("idle") }
        return AgentNode(
            id: .session(i.key), kind: .session, title: i.displayTitle, subtitle: parts.joined(separator: " · "),
            pid: i.pid, started: i.startTS, ownCPU: i.cpuPct, ownRSS: i.rss, children: kids,
            cpu: i.cpuPct + subNodes.reduce(0) { $0 + $1.cpu },
            rss: i.rss + subNodes.reduce(0) { $0 + $1.rss },
            procs: i.procs + subNodes.reduce(0) { $0 + $1.procs },
            sessions: 1 + subNodes.reduce(0) { $0 + $1.sessions },
            item: i, driver: driver, over: source.offenders[i.key], isSubAgent: subKeys.contains(i.key)
        )
    }

    private func idleSession(_ i: AgentIdleItem) -> AgentNode {
        let title = i.session?.title.flatMap { $0.isEmpty ? nil : $0 } ?? "\(i.kind) \(i.pid)"
        let isSub = (i.parentPid ?? 0) != 0 && agentPids.contains(i.parentPid!)
        let subtitle = [isSub ? "sub-agent" : "", AgentNames.agent(i.kind), i.driver.map(AgentNames.driver) ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let rows = source.details[i.key]?.tree ?? []
        return AgentNode(
            id: .session(i.key), kind: .session, title: title, subtitle: subtitle, pid: i.pid, started: i.startTS,
            ownCPU: i.cpuPct, ownRSS: i.rss, children: procNodes(rows, root: i.pid).sorted(by: Self.byCPU),
            cpu: i.cpuPct, rss: i.rss, procs: 1, sessions: 1,
            idleItem: i, isSubAgent: isSub
        )
    }

    private func idleNode(_ idle: AgentIdle) -> AgentNode {
        let n = idle.count
        return AgentNode(
            id: .idle, kind: .idle, title: "\(n) idle \(n == 1 ? "session" : "sessions")",
            subtitle: "\(AgentText.cpu(idle.cpuPct)) CPU in all", pid: nil, started: nil,
            ownCPU: idle.cpuPct, ownRSS: idle.rss,
            children: (idle.items ?? []).map { idleSession($0) }.sorted(by: Self.byCPU),
            cpu: idle.cpuPct, rss: idle.rss, procs: n, sessions: n
        )
    }

    private func driverNode(id: AgentRowID, sessions: [AgentNode]) -> AgentNode {
        let d = sessions.first?.driver
        let count = sessions.reduce(0) { $0 + $1.sessions }
        let where_ = d?.shortLabel ?? "no driver"
        return AgentNode(
            id: id, kind: .driver, title: d.map { AgentNames.driver($0.kind) } ?? "Detached",
            subtitle: "\(where_) · \(count) \(count == 1 ? "session" : "sessions")",
            pid: d?.pid, started: d?.startTS, ownCPU: 0, ownRSS: 0,
            children: sessions.sorted(by: Self.byCPU),
            cpu: sessions.reduce(0) { $0 + $1.cpu }, rss: sessions.reduce(0) { $0 + $1.rss },
            procs: sessions.reduce(0) { $0 + $1.procs }, sessions: count,
            driver: d
        )
    }

    // MARK: Processes

    /// The process rows of one agent. The agent process is the session row, so it has no node.
    /// A row under another agent is not owned.
    private func procNodes(_ rows: [ProcSample], root: Int32) -> [AgentNode] {
        let rowByPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func owned(_ r: ProcSample) -> Bool {
            var cur: ProcSample? = r
            for _ in 0..<64 {
                guard let c = cur else { return true }
                if c.pid == root { return true }
                if agentPids.contains(c.pid) { return false }
                cur = c.ppid.flatMap { rowByPid[$0] }
            }
            return true
        }
        let mine = rows.filter { $0.pid != root && owned($0) }
        let ids = Set(mine.map(\.pid))
        var kidsOf: [Int32: [ProcSample]] = [:]
        var tops: [ProcSample] = []
        for r in mine {
            if let p = r.ppid, p != root, p != r.pid, ids.contains(p) {
                kidsOf[p, default: []].append(r)
            } else {
                tops.append(r)
            }
        }
        var seen = Set<Int32>()
        func node(_ r: ProcSample) -> AgentNode {
            seen.insert(r.pid)
            let kids = (kidsOf[r.pid] ?? []).filter { !seen.contains($0.pid) }.map(node).sorted(by: Self.byCPU)
            return AgentNode(
                id: .process(pid: r.pid, start: r.startTS), kind: .process, title: r.name, subtitle: "pid \(r.pid)",
                pid: r.pid, started: r.startTS, ownCPU: r.cpuPct, ownRSS: r.rss, children: kids,
                cpu: r.cpuPct + kids.reduce(0) { $0 + $1.cpu }, rss: r.rss + kids.reduce(0) { $0 + $1.rss },
                procs: 1 + kids.reduce(0) { $0 + $1.procs }, sessions: 0,
                proc: r
            )
        }
        var out = tops.map(node)
        // Rows in a parent loop have no top row. They go under the agent.
        out += mine.filter { !seen.contains($0.pid) }.map(node)
        return out
    }
}

extension AgentDriver {
    /// One short line: the label, else the first useful field, else the pid.
    var shortLabel: String {
        if !label.isEmpty { return label }
        let c = ctx ?? [:]
        for k in ["workspace", "tab", "job", "repo", "session", "from"] {
            if let v = c[k], !v.isEmpty { return v }
        }
        return pid.map { "pid \($0)" } ?? ""
    }
}

// MARK: - Text

/// Short texts of the Agents tab.
enum AgentText {
    /// "482%", "36.2%". 100% is one core.
    static func cpu(_ v: Double) -> String {
        v >= 100 ? String(format: "%.0f%%", v) : String(format: "%.1f%%", v)
    }

    static func memory(_ bytes: Int64) -> String { ByteFormat.size(bytes) }

    static func age(since t: Date?, now: Date) -> String {
        t.map { ShortDuration.long(now.timeIntervalSince($0)) } ?? ""
    }
}
