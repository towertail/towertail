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

    @ObservationIgnored private var knownDrivers: Set<AgentRowID> = []
    @ObservationIgnored private var seeded = false
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    /// The tree of the sample nearest to `at`, or of the newest sample. The filter is not applied.
    func tree(vm: ServerViewModel, at: Date?) -> AgentTree {
        let snap = at.flatMap { vm.agents.nearest(to: $0) } ?? vm.agents.latest
        let procs = (at.flatMap { vm.procs.nearest(to: $0) } ?? vm.procs.latest)?.items ?? []
        let list = snap?.list ?? AgentList(
            total: 0, active: 0, cpuPct: 0, rss: 0, procs: 0, idle: AgentIdle(count: 0, cpuPct: 0, rss: 0), items: []
        )
        let host = (at.flatMap { vm.cpu.nearest(to: $0) } ?? vm.cpu.latest).map { $0.v * 100 }
        return AgentTree(
            list: list, procs: procs, grouping: grouping, offenders: Self.offenders(in: list),
            hostCPUPct: host, cores: vm.cpuCores
        )
    }

    /// The tree with the filter applied. The keys and the rows use it.
    func shown(_ tree: AgentTree) -> AgentTree { tree.filtered(filter) }

    var filterActive: Bool { !filter.trimmingCharacters(in: .whitespaces).isEmpty }

    func rows(in shown: AgentTree) -> [AgentVisibleRow] {
        shown.visibleRows(expanded: expanded, filterActive: filterActive)
    }

    /// Over-limit rows of a lease frame, by session key.
    static func offenders(in list: AgentList) -> [AgentKey: AgentOver] {
        var out: [AgentKey: AgentOver] = [:]
        for o in list.over ?? [] where o.pid > 0 {
            let item = list.items.first { $0.pid == o.pid && (o.startTS == nil || $0.startTS == o.startTS) }
            if let item { out[item.key] = o }
        }
        return out
    }

    /// Opens each new driver row once, and selects the first over-limit session on the first call.
    func sync(with tree: AgentTree) {
        let fresh = tree.defaultExpanded().subtracting(knownDrivers)
        knownDrivers.formUnion(fresh)
        expanded.formUnion(fresh)
        guard !seeded, !tree.roots.isEmpty else { return }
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
        guard reveal, let id, let tree else { return }
        for n in tree.path(to: id).dropLast() { expanded.insert(n.id) }
    }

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
