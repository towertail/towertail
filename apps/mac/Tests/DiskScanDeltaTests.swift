import XCTest
@testable import Towertail

/// The same cases as server/internal/scan/diff_test.go.
final class DiskScanDeltaTests: XCTestCase {
    private final class Anchor {}

    static func dir(_ n: String, _ b: Int64, _ kids: DiskNode...) -> DiskNode { DiskNode(n: n, b: b, c: kids) }
    static func file(_ n: String, _ b: Int64) -> DiskNode { DiskNode(n: n, b: b, f: true) }
    static func small(_ b: Int64) -> DiskNode { DiskNode(n: "other", b: b, o: true) }

    static func record(_ root: String, _ kids: DiskNode..., os: String = "linux",
                       at: Date = Date(timeIntervalSince1970: 1_790_000_000)) -> DiskScanRecord {
        let b = kids.reduce(0) { $0 + $1.b }
        let r = DiskScanResult(root: root, os: os, hostname: "h", home: "/home/dev", startedTs: "",
                               scannedBytes: b, tree: DiskNode(n: root, b: b, c: kids))
        return DiskScanRecord(nodeID: UUID(), scope: root, finishedAt: at, durationMs: 0, result: r)
    }

    /// Each row as path:status:change in tree order, with + for an estimate.
    static func rows(_ rs: [DiskDeltaRow]) -> String {
        flat(rs).map { r, _ in "\(r.path):\(r.status.rawValue):\(r.change)\(r.estimate ? "+" : "")" }
            .joined(separator: " ")
    }

    static func flat(_ rs: [DiskDeltaRow], depth: Int = 1) -> [(DiskDeltaRow, Int)] {
        rs.flatMap { [($0, depth)] + flat($0.children, depth: depth + 1) }
    }

    private typealias T = DiskScanDeltaTests

    func testFixtureMatchesServer() throws {
        func load(_ name: String) throws -> DiskScanRecord {
            let url = try XCTUnwrap(Bundle(for: Anchor.self).url(forResource: name, withExtension: "json"))
            let r = try JSONDecoder().decode(DiskScanResult.self, from: Data(contentsOf: url))
            return DiskScanRecord(nodeID: UUID(), scope: "/", finishedAt: Date(), durationMs: r.durationMs, result: r)
        }
        let d = try XCTUnwrap(DiskScanDelta.make(from: load("disk-diff-from"), to: load("disk-diff-to"), depth: 3))

        struct Want: Decodable {
            struct FS: Decodable { var change: Int64 }
            struct Pair: Decodable { var from, to, change: Int64 }
            struct Entry: Decodable {
                var path, name, status: String
                var depth: Int
                var from_bytes, to_bytes: Int64?
                var change: Int64
                var file, estimate: Bool?
            }
            var change: Int64
            var fs: FS?
            var unscanned: Pair?
            var entries: [Entry]
            var truncated: Bool
        }
        let wantURL = ScanFixtures.repoRoot.appendingPathComponent("server/internal/scan/testdata/diff/want.json")
        let want = try JSONDecoder().decode(Want.self, from: Data(contentsOf: wantURL))

        XCTAssertEqual(d.change, want.change)
        XCTAssertEqual(d.usedChange, want.fs?.change)
        XCTAssertEqual(d.unscanned, want.unscanned.map { DiskDeltaGap(from: $0.from, to: $0.to, change: $0.change) })
        XCTAssertEqual(d.truncated, want.truncated)
        let got = T.flat(d.rows)
        XCTAssertEqual(got.count, want.entries.count)
        for ((r, depth), w) in zip(got, want.entries) {
            XCTAssertEqual(r.path, w.path)
            XCTAssertEqual(r.name, w.name, w.path)
            XCTAssertEqual(depth, w.depth, w.path)
            XCTAssertEqual(r.fromBytes, w.from_bytes, w.path)
            XCTAssertEqual(r.toBytes, w.to_bytes, w.path)
            XCTAssertEqual(r.change, w.change, w.path)
            XCTAssertEqual(r.status.rawValue, w.status, w.path)
            XCTAssertEqual(r.isFile, w.file ?? false, w.path)
            XCTAssertEqual(r.estimate, w.estimate ?? false, w.path)
        }
    }

    func testGrowShrinkNewAndGone() throws {
        let from = T.record("/", T.dir("var", 100, T.file("old.log", 60), T.dir("keep", 40)), T.dir("srv", 500), T.dir("opt", 50))
        let to = T.record("/", T.dir("var", 140, T.dir("keep", 40), T.dir("new", 100)), T.dir("srv", 100), T.dir("opt", 50))
        let d = try XCTUnwrap(DiskScanDelta.make(from: from, to: to, depth: 2))
        XCTAssertEqual(T.rows(d.rows), "/srv:shrank:-400 /var:grew:40 /var/new:new:100 /var/old.log:gone:-60")
        XCTAssertEqual(d.change, -360)
        let gone = d.rows[1].children[1]
        XCTAssertTrue(gone.isFile)
        XCTAssertNil(gone.toBytes)
    }

    func testEstimateCut() throws {
        let from = T.record("/", T.dir("var", 100, T.dir("lib", 70), T.small(30)), T.dir("opt", 10))
        let to = T.record("/", T.dir("var", 300, T.dir("lib", 70), T.dir("cache", 200, T.dir("x", 200)), T.small(30)),
                          T.dir("opt", 90, T.dir("bin", 80), T.small(10)))
        let d = try XCTUnwrap(DiskScanDelta.make(from: from, to: to, depth: 3))
        XCTAssertEqual(T.rows(d.rows), "/var:grew:200 /var/cache:new:200+ /var/cache/x:new:200+ /opt:grew:80 /opt/bin:new:80+")
    }

    func testJoinedNames() throws {
        let from = T.record("/", T.dir("a/b", 100, T.dir("c", 100)))
        let to = T.record("/", T.dir("a", 150, T.dir("b", 150, T.dir("c", 120), T.dir("d", 30))))
        let d = try XCTUnwrap(DiskScanDelta.make(from: from, to: to, depth: 3))
        XCTAssertEqual(T.rows(d.rows), "/a:grew:50 /a/b:grew:50 /a/b/d:new:30 /a/b/c:grew:20")

        let joined = d.rows[0].collapsed(separator: "/")
        XCTAssertEqual(joined.name, "a/b")
        XCTAssertEqual(joined.path, "/a/b")
        XCTAssertEqual(joined.children.map(\.name), ["d", "c"])
    }

    func testRootMismatchGivesNil() {
        XCTAssertNil(DiskScanDelta.make(from: T.record("/"), to: T.record("/Users/a")))
        XCTAssertNil(DiskScanDelta.make(from: T.record("/"), to: T.record("/", os: "darwin")))
        let a = T.record(#"C:\"#, T.dir("Users", 10), os: "windows")
        let b = T.record(#"c:\"#, T.dir("users", 30), os: "windows")
        let d = DiskScanDelta.make(from: a, to: b)
        XCTAssertEqual(d?.change, 20)
        XCTAssertEqual(d.map { T.rows($0.rows) }, #"c:\users:grew:20"#)
    }

    func testCaps() throws {
        var a: [DiskNode] = [], b: [DiskNode] = []
        for i in 0..<300 {
            let name = String(format: "d%03d", i)
            a.append(T.dir(name, 10, T.dir("k0", 2), T.dir("k1", 2), T.dir("k2", 2), T.dir("k3", 2), T.dir("k4", 2)))
            let kb = Int64(4 + i)
            b.append(T.dir(name, Int64(20 + 5 * i), T.dir("k0", kb), T.dir("k1", kb), T.dir("k2", kb), T.dir("k3", kb), T.dir("k4", kb)))
        }
        func rec(_ kids: [DiskNode]) -> DiskScanRecord {
            var r = T.record("/")
            r.result.tree.c = kids
            return r
        }
        var d = try XCTUnwrap(DiskScanDelta.make(from: rec(a), to: rec(b), depth: 1))
        XCTAssertEqual(d.rows.count, 50)
        XCTAssertTrue(d.truncated)
        XCTAssertEqual(d.rows.first?.name, "d299")

        d = try XCTUnwrap(DiskScanDelta.make(from: rec([T.dir("x", 10, a)]), to: rec([T.dir("x", 20, b)]), depth: 3))
        let levels = Dictionary(grouping: T.flat(d.rows), by: \.1).mapValues(\.count)
        XCTAssertEqual(T.flat(d.rows).count, 200)
        XCTAssertEqual(levels, [1: 1, 2: 50, 3: 149])
    }
}

private extension DiskScanDeltaTests {
    static func dir(_ n: String, _ b: Int64, _ kids: [DiskNode]) -> DiskNode { DiskNode(n: n, b: b, c: kids) }
}
