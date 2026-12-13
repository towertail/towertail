import Foundation
import Observation

/// The base scan of "What changed", relative to the newest scan.
enum DiskDeltaRange: String, CaseIterable, Identifiable, Sendable {
    case lastScan, day, week

    var id: String { rawValue }

    var label: String {
        switch self {
        case .lastScan: return "Since last scan"
        case .day: return "Since yesterday"
        case .week: return "Last 7 days"
        }
    }

    /// The least age of the base before the newest scan. Nil is the scan before it.
    var span: TimeInterval? {
        switch self {
        case .lastScan: return nil
        case .day: return 24 * 3600
        case .week: return 7 * 24 * 3600
        }
    }

    /// The `from` value of the server diff.
    var diffFrom: String {
        switch self {
        case .lastScan: return "previous"
        case .day: return "24h"
        case .week: return "7d"
        }
    }

    /// The help text when no base exists.
    var missingHelp: String {
        switch self {
        case .lastScan: return "Only one scan yet."
        case .day: return "No scan from 24 h ago yet."
        case .week: return "No scan from 7 days ago yet."
        }
    }
}

/// One line of the "What changed" list.
enum DiskDeltaLine: Identifiable, Equatable {
    case row(DiskDeltaRow, depth: Int)
    /// The space that no folder holds.
    case gap(DiskDeltaGap)

    var id: String {
        switch self {
        case .row(let r, _): return r.id
        case .gap: return "gap"
        }
    }
}

/// State of the "What changed" sub-tab of DISK for one node: the two
/// scans of the scope and the delta between them. The app compares the
/// scans of its store. For a host whose server keeps the scans (`cloud`),
/// the server compares them.
@Observable
@MainActor
final class DiskChangesModel {
    /// The server diff has at most 3 levels.
    static let cloudDepth = 3

    let node: Node
    private(set) var scope: String
    var showShrunk = false
    /// Paths of the open rows.
    var expanded: Set<String> = []
    private(set) var delta: DiskScanDelta?
    /// The stored scans of the scope, newest first.
    private(set) var records: [DiskScanRecord] = []
    /// `cloud`: the done full scans of the scope on the server, newest first.
    private(set) var jobs: [DiskScanJob] = []
    /// `cloud`: the text of a failed call. The card shows it.
    private(set) var error: String?
    /// `cloud`: true until the first list of jobs comes.
    private(set) var loading: Bool
    /// `cloud`: the children of a folder where the diff stopped, by the path of the folder.
    private(set) var loaded: [String: [DiskDeltaRow]] = [:]

    /// The job ids of the shown server diff.
    private struct Pair: Equatable {
        let from: String
        let to: String
    }

    private var storedRange: DiskDeltaRange = .lastScan
    @ObservationIgnored private let store: DiskScanStore
    @ObservationIgnored private let cloud: (any DiskScanDiffAPI)?
    @ObservationIgnored private let jobFeed: DiskScanJobFeed?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var fetch: Task<Void, Never>?
    @ObservationIgnored private var pair: Pair?
    @ObservationIgnored private var opening: Set<String> = []

    init(node: Node, store: DiskScanStore, scope: String, cloud: (any DiskScanDiffAPI)? = nil,
         jobs: DiskScanJobFeed? = nil, now: @escaping () -> Date = Date.init) {
        self.node = node
        self.store = store
        self.scope = scope
        self.cloud = cloud
        self.jobFeed = jobs
        self.now = now
        loading = cloud != nil
        guard cloud == nil else { return }
        records = store.records(nodeID: node.id, scope: scope)
        storedRange = defaultRange
        reload()
    }

    var inCloud: Bool { cloud != nil }

    /// The number of kept scans of the scope.
    var scanCount: Int { inCloud ? jobs.count : records.count }

    /// The finish time of the newest scan of the scope.
    var newestAt: Date? { inCloud ? jobs.first?.finishedTs : records.first?.finishedAt }

    var range: DiskDeltaRange {
        get { storedRange }
        set {
            guard newValue != storedRange else { return }
            storedRange = newValue
            reload()
        }
    }

    /// Changes on each save of the store, so that a view can reload.
    var revision: Int { store.revision }

    func available(_ r: DiskDeltaRange) -> Bool {
        inCloud ? baseJob(for: r) != nil : base(for: r) != nil
    }

    /// The server rule of `from` on the job list: `previous` is the job
    /// before the newest one, a span is the newest job at or before the
    /// newest finish minus the span.
    func baseJob(for r: DiskDeltaRange) -> DiskScanJob? {
        guard let to = jobs.first?.finishedTs else { return nil }
        let older = jobs.dropFirst()
        guard let span = r.span else { return older.first }
        let limit = to.addingTimeInterval(-span)
        return older.first { ($0.finishedTs ?? .distantFuture) <= limit }
    }

    /// lastScan: the second newest scan. day and week: the newest scan
    /// that finished at or before the newest scan minus the span.
    func base(for r: DiskDeltaRange) -> DiskScanRecord? {
        guard let to = records.first else { return nil }
        let older = records.dropFirst()
        guard let span = r.span else { return older.first }
        let limit = to.finishedAt.addingTimeInterval(-span)
        return older.first { $0.finishedAt <= limit }
    }

    func setScope(_ s: String) {
        guard s != scope else { return }
        scope = s
        if inCloud {
            jobs = []
            delta = nil
            error = nil
            loading = true
            fetch?.cancel()
            fetch = Task { [weak self] in await self?.refresh() }
            return
        }
        records = store.records(nodeID: node.id, scope: scope)
        storedRange = defaultRange
        reload()
    }

    func reload() {
        if inCloud {
            fetch?.cancel()
            fetch = Task { [weak self] in await self?.loadDiff() }
            return
        }
        records = store.records(nodeID: node.id, scope: scope)
        if !available(storedRange) { storedRange = defaultRange }
        set(records.first.flatMap { to in
            base(for: storedRange).flatMap { DiskScanDelta.make(from: $0, to: to) }
        })
    }

    /// Opens or closes a row. In `cloud`, a folder where the diff stopped gets its children from the server.
    func toggle(_ id: String) {
        if expanded.contains(id) {
            expanded.remove(id)
            return
        }
        expanded.insert(id)
        guard inCloud, loaded[id] == nil, let r = Self.find(id, in: visibleRows), r.more else { return }
        Task { await loadChildren(of: r) }
    }

    private static func find(_ id: String, in rows: [DiskDeltaRow]) -> DiskDeltaRow? {
        for r in rows {
            if r.id == id { return r }
            if let k = find(id, in: r.children) { return k }
        }
        return nil
    }

    /// "Since yesterday" when a base exists, else "Since last scan".
    private var defaultRange: DiskDeltaRange { available(.day) ? .day : .lastScan }

    private var separator: String { delta?.separator ?? "/" }

    // MARK: Cloud

    /// `cloud`: reads the jobs of the scope, then the diff of the range.
    func refresh() async {
        guard let cloud else { return }
        let scope = self.scope
        do {
            let all = try await cloud.diskScans(nodeId: node.id)
            guard scope == self.scope, !Task.isCancelled else { return }
            let first = jobs.isEmpty
            jobs = all.filter { $0.state == .done && $0.refreshOf == nil && $0.scope == scope }
            if first || !available(storedRange) { storedRange = defaultRange }
            error = nil
        } catch {
            guard scope == self.scope, !Task.isCancelled else { return }
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        loading = false
        await loadDiff()
    }

    /// `cloud`: asks the server for the diff of the newest scan and the base of the range.
    func loadDiff() async {
        guard let cloud else { return }
        guard let to = jobs.first, available(storedRange) else {
            set(nil)
            return
        }
        let scope = self.scope, range = storedRange
        do {
            let d = try await cloud.diskScanDiff(nodeId: node.id, from: range.diffFrom, to: to.id, path: nil, depth: Self.cloudDepth)
            guard scope == self.scope, range == storedRange, !Task.isCancelled else { return }
            error = nil
            pair = Pair(from: d.from.id, to: d.to.id)
            set(DiskScanDelta(diff: d, depth: Self.cloudDepth))
        } catch {
            guard scope == self.scope, range == storedRange, !Task.isCancelled else { return }
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            set(nil)
        }
    }

    /// `cloud`: asks the server for the levels below a folder where the diff stopped.
    /// A failed call closes the folder again, so that a click tries again.
    func loadChildren(of r: DiskDeltaRow) async {
        guard let cloud, let pair, !opening.contains(r.id) else { return }
        opening.insert(r.id)
        defer { opening.remove(r.id) }
        do {
            let d = try await cloud.diskScanDiff(nodeId: node.id, from: pair.from, to: pair.to, path: r.path, depth: Self.cloudDepth)
            guard pair == self.pair else { return }
            let kids = DiskScanDelta(diff: d, depth: Self.cloudDepth).rows
            loaded[r.id] = kids
            // A single child with the same change joins the row. The joined row stays open.
            var open = r
            open.children = kids
            open.more = false
            expanded.insert(open.collapsed(separator: separator).id)
        } catch {
            guard pair == self.pair else { return }
            expanded.remove(r.id)
        }
    }

    /// `cloud`: loads the scans, then loads them again when a full scan of the node is done.
    func watch() async {
        guard inCloud else { return }
        let updates = jobFeed?.subscribe(nodeId: node.id)
        await refresh()
        guard let updates else { return }
        for await j in updates where j.state == .done && j.refreshOf == nil {
            await refresh()
        }
    }

    /// A new pair of scans opens the first folder, as the design does.
    private func set(_ d: DiskScanDelta?) {
        let ends = { (d: DiskScanDelta?) in d.map { [$0.from.finishedAt, $0.to.finishedAt] } ?? [] }
        let old = ends(delta)
        delta = d
        if old != ends(delta) {
            loaded = [:]
            expanded = Set(visibleRows.first { !$0.children.isEmpty }.map { [$0.id] } ?? [])
        }
    }

    /// The rows without the shrunk ones (unless `showShrunk`), with chains
    /// of single children joined.
    var visibleRows: [DiskDeltaRow] {
        func keep(_ rows: [DiskDeltaRow]) -> [DiskDeltaRow] {
            rows.compactMap { r in
                guard showShrunk || r.change >= 0 else { return nil }
                var r = r
                r.children = keep(r.children)
                return r
            }
        }
        return keep(allRows).map { $0.collapsed(separator: separator) }
    }

    /// The rows of the delta with the children that `loadChildren` got.
    private var allRows: [DiskDeltaRow] {
        func graft(_ rows: [DiskDeltaRow]) -> [DiskDeltaRow] {
            rows.map { r in
                var r = r
                if let k = loaded[r.path] {
                    r.children = k
                    r.more = false
                }
                r.children = graft(r.children)
                return r
            }
        }
        return graft(delta?.rows ?? [])
    }

    var visibleGap: DiskDeltaGap? {
        guard let g = delta?.unscanned, g.change != 0, showShrunk || g.change > 0 else { return nil }
        return g
    }

    /// The open lines in order. The gap line sits with the top rows by size of change.
    var lines: [DiskDeltaLine] {
        var out: [DiskDeltaLine] = []
        func add(_ r: DiskDeltaRow, _ depth: Int) {
            out.append(.row(r, depth: depth))
            if expanded.contains(r.id) { r.children.forEach { add($0, depth + 1) } }
        }
        var gap = visibleGap
        for r in visibleRows {
            if let g = gap, g.change.magnitude > r.change.magnitude {
                out.append(.gap(g))
                gap = nil
            }
            add(r, 0)
        }
        if let g = gap { out.append(.gap(g)) }
        return out
    }

    /// The largest change of the top lines. The bars use it as full width.
    var barScale: Int64 {
        let top = visibleRows.map(\.change.magnitude) + [visibleGap?.change.magnitude ?? 0]
        return Int64(top.max() ?? 0)
    }

    /// The counts use all rows that the list can show: each loaded level,
    /// the shrunk rows too, and a joined chain as one row.
    var grewCount: Int { count { $0 > 0 } }
    var shrankCount: Int { count { $0 < 0 } }

    private func count(_ test: (Int64) -> Bool) -> Int {
        func walk(_ rows: [DiskDeltaRow]) -> Int {
            rows.reduce(0) { $0 + (test($1.change) ? 1 : 0) + walk($1.children) }
        }
        return walk(allRows.map { $0.collapsed(separator: separator) })
    }

    /// "today 21:00", "yesterday 21:00" or "Dec 4 21:00".
    func when(_ d: Date) -> String { UsageText.when(d, now: now()) }
}
