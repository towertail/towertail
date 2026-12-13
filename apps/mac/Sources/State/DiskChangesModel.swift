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

    private var storedRange: DiskDeltaRange = .lastScan
    @ObservationIgnored private let store: DiskScanStore
    @ObservationIgnored private let cloud: (any DiskScanDiffAPI)?
    @ObservationIgnored private let jobFeed: DiskScanJobFeed?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var fetch: Task<Void, Never>?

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

    func toggle(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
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
            let d = try await cloud.diskScanDiff(nodeId: node.id, from: range.diffFrom, to: to.id, depth: Self.cloudDepth)
            guard scope == self.scope, range == storedRange, !Task.isCancelled else { return }
            error = nil
            set(DiskScanDelta(diff: d))
        } catch {
            guard scope == self.scope, range == storedRange, !Task.isCancelled else { return }
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            set(nil)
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
        let pair = { (d: DiskScanDelta?) in d.map { [$0.from.finishedAt, $0.to.finishedAt] } ?? [] }
        let old = pair(delta)
        delta = d
        if old != pair(delta) {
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
        return keep(delta?.rows ?? []).map { $0.collapsed(separator: separator) }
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

    var grewCount: Int { delta?.rows.filter { $0.change > 0 }.count ?? 0 }
    var shrankCount: Int { delta?.rows.filter { $0.change < 0 }.count ?? 0 }

    /// "today 21:00", "yesterday 21:00" or "Dec 4 21:00".
    func when(_ d: Date) -> String { UsageText.when(d, now: now()) }
}
