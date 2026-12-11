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
/// stored scans of the scope and the delta between them.
@Observable
@MainActor
final class DiskChangesModel {
    let node: Node
    private(set) var scope: String
    var showShrunk = false
    /// Paths of the open rows.
    var expanded: Set<String> = []
    private(set) var delta: DiskScanDelta?
    /// The stored scans of the scope, newest first.
    private(set) var records: [DiskScanRecord] = []

    private var storedRange: DiskDeltaRange = .lastScan
    @ObservationIgnored private let store: DiskScanStore
    @ObservationIgnored private let now: () -> Date

    init(node: Node, store: DiskScanStore, scope: String, now: @escaping () -> Date = Date.init) {
        self.node = node
        self.store = store
        self.scope = scope
        self.now = now
        records = store.records(nodeID: node.id, scope: scope)
        storedRange = defaultRange
        reload()
    }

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

    func available(_ r: DiskDeltaRange) -> Bool { base(for: r) != nil }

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
        records = store.records(nodeID: node.id, scope: scope)
        storedRange = defaultRange
        reload()
    }

    func reload() {
        records = store.records(nodeID: node.id, scope: scope)
        if !available(storedRange) { storedRange = defaultRange }
        let pair = { (d: DiskScanDelta?) in d.map { [$0.from.finishedAt, $0.to.finishedAt] } ?? [] }
        let old = pair(delta)
        delta = records.first.flatMap { to in
            base(for: storedRange).flatMap { DiskScanDelta.make(from: $0, to: to) }
        }
        // A new pair of scans opens the first folder, as the design does.
        if old != pair(delta) {
            expanded = Set(visibleRows.first { !$0.children.isEmpty }.map { [$0.id] } ?? [])
        }
    }

    func toggle(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }

    /// "Since yesterday" when a base exists, else "Since last scan".
    private var defaultRange: DiskDeltaRange { available(.day) ? .day : .lastScan }

    private var separator: String { delta?.to.result.separator ?? "/" }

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
