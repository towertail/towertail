import Foundation

/// The change between two stored scans of one root. It uses the rules of
/// the server diff (`server/internal/scan/diff.go`), but keeps the rows as
/// a tree.
struct DiskScanDelta: Sendable, Equatable {
    static let maxChildren = 50
    static let maxRows = 200
    /// Levels of rows. The server limits a request to 3 levels. The app
    /// uses all the levels that the sampler keeps.
    static let defaultDepth = 6

    var from: DiskScanRecord
    var to: DiskScanRecord
    /// The change of the root folder.
    var change: Int64
    var rows: [DiskDeltaRow]
    /// The change of the used space of the file system. Nil when a side has
    /// no file system data or the mounts differ.
    var usedChange: Int64?
    /// The space that no folder holds. Only when the root is the mount point.
    var unscanned: DiskDeltaGap?
    /// True when the caps removed rows.
    var truncated = false

    /// Nil when the roots or the OS differ.
    static func make(from: DiskScanRecord, to: DiskScanRecord, depth: Int = defaultDepth) -> DiskScanDelta? {
        let a = from.result, b = to.result
        let walk = DiskDeltaWalk(os: b.os)
        guard a.os == b.os, walk.key(a.tree.n) == walk.key(b.tree.n) else { return nil }
        var out = DiskScanDelta(from: from, to: to, change: b.tree.b - a.tree.b, rows: [])
        if let fa = a.fs, let fb = b.fs, walk.key(fa.mount) == walk.key(fb.mount) {
            out.usedChange = fb.used - fa.used
            if walk.key(fb.mount) == walk.key(b.tree.n) {
                let f = fa.used - a.scannedBytes, t = fb.used - b.scannedBytes
                out.unscanned = DiskDeltaGap(from: f, to: t, change: t - f)
            }
        }
        let start = DiskDeltaWalk.Pair(from: .init(node: a.tree), to: .init(node: b.tree))
        (out.rows, out.truncated) = walk.rows(start, dir: walk.dir(b.tree.n), depth: depth)
        return out
    }
}

/// One folder or file of a delta. A nil size means that the scan does not
/// hold the path.
struct DiskDeltaRow: Sendable, Equatable, Identifiable {
    enum Status: String, Sendable {
        case grew, shrank, new, gone
    }

    var path: String
    var name: String
    var fromBytes: Int64?
    var toBytes: Int64?
    var change: Int64
    var status: Status
    var isFile: Bool
    /// One scan could have left out the path because it was small.
    var estimate: Bool
    var children: [DiskDeltaRow]

    var id: String { path }

    /// Joins a chain of single children with the same change and status
    /// into one row, as the sampler joins single-child folders.
    func collapsed(separator: String) -> DiskDeltaRow {
        var r = self
        while r.children.count == 1, let k = r.children.first,
              k.change == r.change, k.status == r.status, k.estimate == r.estimate {
            r = DiskDeltaRow(path: k.path, name: r.name + separator + k.name, fromBytes: k.fromBytes,
                             toBytes: k.toBytes, change: k.change, status: k.status, isFile: k.isFile,
                             estimate: k.estimate, children: k.children)
        }
        r.children = r.children.map { $0.collapsed(separator: separator) }
        return r
    }
}

struct DiskDeltaGap: Sendable, Equatable {
    var from: Int64
    var to: Int64
    var change: Int64
}

/// Walks two trees of one root side by side.
private struct DiskDeltaWalk {
    let windows: Bool

    init(os: String) { windows = os == "windows" }

    var sep: String { windows ? "\\" : "/" }

    /// `p` with exactly one separator at the end.
    func dir(_ p: String) -> String {
        var s = Substring(p)
        while s.hasSuffix(sep) { s = s.dropLast() }
        return s + sep
    }

    /// The form of a path or name for a compare: Windows has no case.
    func fold(_ p: String) -> String { windows ? p.lowercased() : p }

    func key(_ p: String) -> String { fold(dir(p)) }

    /// One folder or file with joined names split into single segments.
    /// `rest` holds the segments of a joined name below this one.
    struct Seg {
        var node: DiskNode
        var rest: ArraySlice<String> = []

        var isFile: Bool { rest.isEmpty && node.isFile }

        /// True when the sampler could have left out children.
        var cut: Bool {
            guard rest.isEmpty, !node.isFile else { return false }
            return node.children.isEmpty || node.children.contains(where: \.isOther)
        }

        func kids(sep: String) -> [(name: String, seg: Seg)] {
            if let first = rest.first {
                return [(first, Seg(node: node, rest: rest.dropFirst()))]
            }
            return node.children.filter { !$0.isOther }.map { k in
                let parts = k.n.components(separatedBy: sep)
                return (parts[0], Seg(node: k, rest: parts.dropFirst()))
            }
        }
    }

    /// One path on both sides. A nil side does not hold the path. Then its
    /// cut flag tells whether that tree could have cut the path.
    struct Pair {
        var from: Seg?
        var to: Seg?
        var fromCut = false
        var toCut = false

        var fromBytes: Int64 { from?.node.b ?? 0 }
        var toBytes: Int64 { to?.node.b ?? 0 }
    }

    /// The pairs of the children, in the order of the first name. A child
    /// that one side does not hold gets the cut flag of its parent there.
    func children(of p: Pair) -> [(name: String, pair: Pair)] {
        var order: [String] = []
        var out: [String: (name: String, pair: Pair)] = [:]
        func put(_ name: String, _ change: (inout Pair) -> Void) {
            let k = fold(name)
            if out[k] == nil { order.append(k) }
            var e = out[k] ?? (name, Pair())
            e.name = name
            change(&e.pair)
            out[k] = e
        }
        for k in p.from?.kids(sep: sep) ?? [] { put(k.name) { $0.from = k.seg } }
        for k in p.to?.kids(sep: sep) ?? [] { put(k.name) { $0.to = k.seg } }
        return order.map { k in
            var e = out[k]!
            e.pair.fromCut = e.pair.from == nil && (p.from.map(\.cut) ?? p.fromCut)
            e.pair.toCut = e.pair.to == nil && (p.to.map(\.cut) ?? p.toCut)
            return e
        }
    }

    private final class Box {
        let row: DiskDeltaRow?
        let pair: Pair
        let dir: String
        let level: Int
        var kids: [Box] = []

        init(row: DiskDeltaRow?, pair: Pair, dir: String, level: Int) {
            self.row = row
            self.pair = pair
            self.dir = dir
            self.level = level
        }

        var tree: [DiskDeltaRow] {
            kids.map { k in
                var r = k.row!
                r.children = k.tree
                return r
            }
        }
    }

    /// Fills the levels in order, so that a large folder cannot use all
    /// the rows of the levels below it.
    func rows(_ start: Pair, dir: String, depth: Int) -> ([DiskDeltaRow], Bool) {
        let root = Box(row: nil, pair: start, dir: dir, level: 0)
        var queue = [root]
        var left = DiskScanDelta.maxRows, truncated = false
        while !queue.isEmpty {
            let q = queue.removeFirst()
            let level = q.level + 1
            var boxes: [Box] = []
            for (name, c) in children(of: q.pair) {
                let change = c.toBytes - c.fromBytes
                guard change != 0 else { continue }
                var r = DiskDeltaRow(path: q.dir + name, name: name, change: change, status: .grew,
                                     isFile: false, estimate: false, children: [])
                if c.from == nil {
                    (r.status, r.estimate) = (.new, c.fromCut)
                } else if c.to == nil {
                    (r.status, r.estimate) = (.gone, c.toCut)
                } else if change < 0 {
                    r.status = .shrank
                }
                if let f = c.from { (r.fromBytes, r.isFile) = (f.node.b, f.isFile) }
                if let t = c.to { (r.toBytes, r.isFile) = (t.node.b, t.isFile) }
                boxes.append(Box(row: r, pair: c, dir: r.path + sep, level: level))
            }
            boxes.sort { a, b in
                let ma = a.row!.change.magnitude, mb = b.row!.change.magnitude
                if ma != mb { return ma > mb }
                return a.row!.name.utf8.lexicographicallyPrecedes(b.row!.name.utf8)
            }
            let take = min(boxes.count, DiskScanDelta.maxChildren, left)
            if take < boxes.count { truncated = true }
            left -= take
            q.kids = Array(boxes.prefix(take))
            if level < depth {
                queue += q.kids.filter { !$0.row!.isFile }
            }
        }
        return (root.tree, truncated)
    }
}
