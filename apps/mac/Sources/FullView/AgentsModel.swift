import Foundation

/// State of the Agents tab: grouping, filter, open rows and the selected row.
/// One model for each window, so the open state stays when the user changes tabs.
@Observable
@MainActor
final class AgentsModel {
    var grouping: AgentGrouping = .driver
    var filter = ""
    private(set) var expanded: Set<AgentRowID> = []
    private(set) var selected: AgentRowID?
    /// Short text for the toast. It clears after 2 s.
    private(set) var notice: String?
    /// The host client. Nil when the app cannot read the detail or stop on this host.
    private(set) var client: (any AgentHostClient)?
    /// The detail of the followed session. Its rows replace the process rows of the session.
    private(set) var details: [AgentKey: AgentDetail] = [:]
    private(set) var detailErrors: [AgentKey: String] = [:]
    /// The row with the open stop confirm.
    var confirmStop: AgentRowID?
    private(set) var stopping = false
    private(set) var stopResult: AgentStopReport?

    @ObservationIgnored private var knownDrivers: Set<AgentRowID> = []
    @ObservationIgnored private var seeded = false
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var hostID: UUID?
    @ObservationIgnored private var loadedAt: [AgentKey: Date] = [:]
    /// A session to select when its row exists, for example from a notification.
    private(set) var pendingFocus: AgentKey?

    /// Seconds between two reads of the detail of the followed session.
    static let detailRefresh: TimeInterval = 15

    /// The tree of the sample nearest to `at`, or of the newest sample. The filter is not applied.
    /// Past samples have no detail: it is the state of now.
    func tree(vm: ServerViewModel, at: Date?) -> AgentTree {
        let snap = at.flatMap { vm.agents.nearest(to: $0) } ?? vm.agents.latest
        let procs = (at.flatMap { vm.procs.nearest(to: $0) } ?? vm.procs.latest)?.items ?? []
        let list = snap?.list ?? AgentList(
            total: 0, active: 0, cpuPct: 0, rss: 0, procs: 0, idle: AgentIdle(count: 0, cpuPct: 0, rss: 0), items: []
        )
        let host = (at.flatMap { vm.cpu.nearest(to: $0) } ?? vm.cpu.latest).map { $0.v * 100 }
        return AgentTree(
            list: list, procs: procs, grouping: grouping,
            offenders: Self.offenders(in: list, local: at == nil ? vm.agentOffenders : []),
            hostCPUPct: host, cores: vm.cpuCores, details: at == nil ? details : [:]
        )
    }

    /// The tree with the filter applied. The keys and the rows use it.
    func shown(_ tree: AgentTree) -> AgentTree { tree.filtered(filter) }

    var filterActive: Bool { !filter.trimmingCharacters(in: .whitespaces).isEmpty }

    func rows(in shown: AgentTree) -> [AgentVisibleRow] {
        shown.visibleRows(expanded: expanded, filterActive: filterActive)
    }

    /// Over-limit rows by session key: the lease rows of a cloud host, and the offenders of this Mac.
    /// A critical limit wins over a warn limit.
    static func offenders(in list: AgentList, local: [AgentOffender] = []) -> [AgentKey: AgentOver] {
        var out: [AgentKey: AgentOver] = [:]
        for o in list.over ?? [] where o.pid > 0 {
            let item = list.items.first { $0.pid == o.pid && (o.startTS == nil || $0.startTS == o.startTS) }
            if let item { out[item.key] = o }
        }
        for o in local {
            guard let key = o.key, let over = o.asOver else { continue }
            if let old = out[key], old.level == "critical" || !o.critical { continue }
            out[key] = over
        }
        return out
    }

    /// Opens each new driver row once, and selects the first over-limit session on the first call.
    func sync(with tree: AgentTree) {
        let fresh = tree.defaultExpanded().subtracting(knownDrivers)
        knownDrivers.formUnion(fresh)
        expanded.formUnion(fresh)
        guard !tree.roots.isEmpty else { return }
        if let key = pendingFocus, tree.node(.session(key)) != nil {
            pendingFocus = nil
            seeded = true
            select(session: key, in: tree)
        }
        guard !seeded else { return }
        seeded = true
        if selected == nil, let over = tree.firstOver { select(over.id, reveal: true, in: tree) }
    }

    // MARK: Open and select

    func toggle(_ id: AgentRowID) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    func expandAll(in tree: AgentTree) { expanded.formUnion(tree.expandableIDs()) }

    func collapseAll() { expanded = [] }

    /// `reveal` opens all ancestors (path links, "Heaviest" link).
    func select(_ id: AgentRowID?, reveal: Bool = false, in tree: AgentTree? = nil) {
        selected = id
        if confirmStop != id { confirmStop = nil }
        if stopResult?.id != id { stopResult = nil }
        guard reveal, let id, let tree else { return }
        for n in tree.path(to: id).dropLast() { expanded.insert(n.id) }
    }

    /// Selects the session as soon as its row exists. `focus` before `sync` keeps the first-over selection away.
    func focus(_ key: AgentKey) { pendingFocus = key }

    /// Selects a session, for example after a notification tap.
    func select(session key: AgentKey, in tree: AgentTree) {
        select(.session(key), reveal: true, in: tree)
    }

    // MARK: Keys

    func moveDown(_ rows: [AgentVisibleRow]) {
        guard !rows.isEmpty else { return }
        guard let i = rows.firstIndex(where: { $0.id == selected }) else { return select(rows[0].id) }
        select(rows[min(i + 1, rows.count - 1)].id)
    }

    func moveUp(_ rows: [AgentVisibleRow]) {
        guard !rows.isEmpty else { return }
        guard let i = rows.firstIndex(where: { $0.id == selected }) else { return select(rows[0].id) }
        select(rows[max(i - 1, 0)].id)
    }

    /// Right: opens a closed row, or goes to the first child.
    func openOrDescend(in tree: AgentTree) {
        guard let id = selected, let node = tree.node(id), let first = node.children.first else { return }
        if filterActive || expanded.contains(id) { select(first.id) } else { expanded.insert(id) }
    }

    /// Left: closes an open row, or goes to the parent.
    func closeOrAscend(in tree: AgentTree) {
        guard let id = selected else { return }
        if !filterActive, expanded.contains(id), tree.node(id)?.children.isEmpty == false {
            expanded.remove(id)
        } else if let parent = tree.parent(of: id) {
            select(parent)
        }
    }

    /// Return and Space.
    func toggleSelected(in tree: AgentTree) {
        guard !filterActive, let id = selected, tree.node(id)?.children.isEmpty == false else { return }
        toggle(id)
    }

    // MARK: Host client and detail

    /// Sets the client of a host. A new host drops the detail and the confirm.
    func attach(_ client: (any AgentHostClient)?, host: UUID) {
        hostID = host
        self.client = client
        details = [:]
        detailErrors = [:]
        loadedAt = [:]
        confirmStop = nil
        stopResult = nil
    }

    /// Makes the client the first time, and again after a host swap.
    func ensureClient(host: UUID, make: () -> (any AgentHostClient)?) {
        guard hostID != host else { return }
        attach(make(), host: host)
    }

    /// The session that owns the row: its detail feeds the process rows.
    func detailKey(of id: AgentRowID?, in tree: AgentTree) -> AgentKey? {
        guard let id, let s = tree.session(of: id) else { return nil }
        return s.item?.key ?? s.idleItem?.key
    }

    /// Reads the detail of the session, and again every 15 s until the task ends.
    /// The view runs it as a task for the selected session, so a new selection ends the old read.
    func follow(_ key: AgentKey) async {
        guard let client else { return }
        details = details.filter { $0.key == key }
        detailErrors = [:]
        while !Task.isCancelled {
            let wait = loadedAt[key].map { Self.detailRefresh - Date().timeIntervalSince($0) } ?? 0
            if wait > 0 {
                try? await Task.sleep(for: .seconds(wait))
                continue
            }
            do {
                let d = try await client.detail(of: key)
                guard !Task.isCancelled else { return }
                details[key] = d
                detailErrors[key] = nil
                loadedAt[key] = Date()
            } catch {
                guard !Task.isCancelled else { return }
                details[key] = nil
                detailErrors[key] = SamplerInvokeError.shortDescription(for: error)
                return
            }
        }
    }

    // MARK: Stop

    var canStop: Bool { client != nil }

    /// The process or session of the row. Nil for a row with no start time: the stop needs the start check.
    func stopTarget(_ id: AgentRowID, in tree: AgentTree) -> TreeStopTarget? {
        guard let n = tree.node(id), n.kind == .session || n.kind == .process,
              let pid = n.pid, let start = n.started else { return nil }
        return TreeStopTarget(pid: pid, start: start, name: n.title, count: 1 + n.descendantCount)
    }

    func stopPreview(_ target: TreeStopTarget) -> String { client?.stopPreview(target) ?? "" }

    /// Stops the row and all rows under it. A good stop selects the parent row.
    func stop(_ id: AgentRowID, in tree: AgentTree) async {
        guard let client, !stopping, let target = stopTarget(id, in: tree) else { return }
        stopping = true
        let outcome = await ProcessKiller.stopTree(target, client: client)
        stopping = false
        confirmStop = nil
        let report = AgentStopReport(id: id, name: target.name, outcome: outcome)
        if case .failure = outcome {
            stopResult = report
            return
        }
        if let key = detailKey(of: id, in: tree) { details[key] = nil }
        select(tree.parent(of: id))
        stopResult = report
        show(report.text)
    }

    // MARK: Copy

    func copyTrace(_ id: AgentRowID, in tree: AgentTree) {
        Pasteboard.copy(tree.traceText(to: id))
        show("Copied the trace")
    }

    func copySessionID(_ id: String) {
        Pasteboard.copy(id)
        show("Copied the session ID")
    }

    private func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
}

/// The result of a stop, for the panel and the toast.
struct AgentStopReport: Equatable {
    let id: AgentRowID
    let name: String
    let outcome: TreeStopOutcome

    var text: String {
        switch outcome {
        case .stopped(0): return "\(name) had already ended."
        case .stopped(let n): return "Stopped \(Self.processes(n))."
        case .sent(let n): return "Stop sent to \(Self.processes(n))."
        case .failure(let message): return message
        }
    }

    static func processes(_ n: Int) -> String { "\(n) \(n == 1 ? "process" : "processes")" }
}
