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

    /// One of the two scans.
    struct End: Sendable, Equatable {
        var finishedAt: Date
        /// The used bytes of the file system. Nil when the scan has no file system data.
        var used: Int64?
    }

    var from: End
    var to: End
    /// The path separator of the host.
    var separator: String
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
        var out = DiskScanDelta(from: End(finishedAt: from.finishedAt, used: a.fs?.used),
                                to: End(finishedAt: to.finishedAt, used: b.fs?.used),
                                separator: b.separator, change: b.tree.b - a.tree.b, rows: [])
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

extension DiskScanDelta {
    /// The diff of the server. Its flat entries become the tree of rows.
    /// A folder at `depth` can have children that the diff left out.
    init(diff d: DiskScanDiff, depth: Int) {
        let sep = d.root.contains("\\") ? "\\" : "/"
        var i = d.entries.startIndex
        func level(_ at: Int) -> [DiskDeltaRow] {
            var out: [DiskDeltaRow] = []
            while i < d.entries.endIndex, d.entries[i].depth == at {
                let e = d.entries[i]
                i += 1
                var row = DiskDeltaRow(path: e.path, name: e.name, fromBytes: e.fromBytes, toBytes: e.toBytes,
                                       change: e.change, status: DiskDeltaRow.Status(rawValue: e.status) ?? .grew,
                                       isFile: e.file ?? false, estimate: e.estimate ?? false, children: [],
                                       more: e.depth >= depth && e.file != true)
                if i < d.entries.endIndex, d.entries[i].depth > at { row.children = level(d.entries[i].depth) }
                out.append(row)
            }
            return out
        }
        var rows: [DiskDeltaRow] = []
        while i < d.entries.endIndex { rows += level(d.entries[i].depth) }
        self.init(
            from: End(finishedAt: d.from.finishedTs ?? .distantPast, used: d.fs?.fromUsed),
            to: End(finishedAt: d.to.finishedTs ?? .distantPast, used: d.fs?.toUsed),
            separator: sep, change: d.change, rows: rows, usedChange: d.fs?.change,
            unscanned: d.unscanned.map { DiskDeltaGap(from: $0.from, to: $0.to, change: $0.change) },
            truncated: d.truncated
        )
    }
}

/// `GET /v1/nodes/{id}/disk-scans/diff` (docs/wire.md §3.1).
struct DiskScanDiff: Decodable, Sendable, Equatable {
    struct FS: Decodable, Sendable, Equatable {
        var mount: String
        var fromUsed: Int64
        var toUsed: Int64
        var change: Int64

        enum CodingKeys: String, CodingKey {
            case mount, change
            case fromUsed = "from_used"
            case toUsed = "to_used"
        }
    }

    struct Pair: Decodable, Sendable, Equatable {
        var from: Int64
        var to: Int64
        var change: Int64
    }

    struct Entry: Decodable, Sendable, Equatable {
        var path: String
        var name: String
        var depth: Int
        var fromBytes: Int64?
        var toBytes: Int64?
        var change: Int64
        var status: String
        var file: Bool?
        var estimate: Bool?

        enum CodingKeys: String, CodingKey {
            case path, name, depth, change, status, file, estimate
            case fromBytes = "from_bytes"
            case toBytes = "to_bytes"
        }
    }

    var from: DiskScanJob
    var to: DiskScanJob
    var root: String
    var path: String
    var change: Int64
    var fs: FS?
    var unscanned: Pair?
    var entries: [Entry]
    var truncated: Bool

    enum CodingKeys: String, CodingKey {
        case from, to, root, path, change, fs, unscanned, entries, truncated
    }

    init(from: DiskScanJob, to: DiskScanJob, root: String, path: String? = nil, change: Int64, fs: FS? = nil,
         unscanned: Pair? = nil, entries: [Entry], truncated: Bool = false) {
        self.from = from
        self.to = to
        self.root = root
        self.path = path ?? root
        self.change = change
        self.fs = fs
        self.unscanned = unscanned
        self.entries = entries
        self.truncated = truncated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        from = try c.decode(DiskScanJob.self, forKey: .from)
        to = try c.decode(DiskScanJob.self, forKey: .to)
        root = try c.decodeIfPresent(String.self, forKey: .root) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? root
        change = try c.decodeIfPresent(Int64.self, forKey: .change) ?? 0
        fs = try c.decodeIfPresent(FS.self, forKey: .fs)
        unscanned = try c.decodeIfPresent(Pair.self, forKey: .unscanned)
        entries = try c.decodeIfPresent([Entry].self, forKey: .entries) ?? []
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }
}

enum DiskScanDiffError: LocalizedError, Equatable {
    case noBase, rootMismatch, pathNotInScan
    case server(String)

    var errorDescription: String? {
        switch self {
        case .noBase: return "The server has no older scan of this folder to compare with."
        case .rootMismatch: return "The two scans have other roots or systems. Compare two scans of the same folder."
        case .pathNotInScan: return "Neither scan holds this folder."
        case .server(let msg): return msg
        }
    }
}

/// The scan routes that "What changed" needs. `RemoteClient` is the real one.
@MainActor
protocol DiskScanDiffAPI: AnyObject {
    /// Newest first.
    func diskScans(nodeId: UUID) async throws -> [DiskScanJob]
    func diskScanDiff(nodeId: UUID, from: String, to: String?, path: String?, depth: Int) async throws -> DiskScanDiff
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
    /// The server diff stopped at this folder. A diff of its path gives the children.
    var more = false

    var id: String { path }

    /// Joins a chain of single children with the same change and status
    /// into one row, as the sampler joins single-child folders.
    func collapsed(separator: String) -> DiskDeltaRow {
        var r = self
        while r.children.count == 1, let k = r.children.first,
              k.change == r.change, k.status == r.status, k.estimate == r.estimate {
            r = DiskDeltaRow(path: k.path, name: r.name + separator + k.name, fromBytes: k.fromBytes,
                             toBytes: k.toBytes, change: k.change, status: k.status, isFile: k.isFile,
                             estimate: k.estimate, children: k.children, more: k.more)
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
