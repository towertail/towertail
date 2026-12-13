import XCTest
@testable import Towertail

@MainActor
final class DiskChangesModelTests: XCTestCase {
    private var url: URL!
    private var store: DiskScanStore!
    private let node = Node.localMac()
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("tt-changes-\(UUID().uuidString).sqlite")
        store = DiskScanStore(url: url)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: url)
    }

    private func save(_ bytes: Int64, ago: TimeInterval, shrink: Int64 = 0) {
        let r = DiskScanDeltaTests.record(
            "/Users/dev", DiskNode(n: "code", b: bytes), DiskNode(n: "tmp", b: 1000 - shrink), os: "darwin"
        ).result
        store.save(nodeID: node.id, scope: "~", result: r, finishedAt: now.addingTimeInterval(-ago))
    }

    func testRangePicksBase() {
        let day: TimeInterval = 86_400
        // The store keeps one scan for each of the last 8 local days.
        save(1, ago: 7 * day + 3600)
        save(2, ago: 25 * 3600)
        save(3, ago: 2 * 3600)
        save(4, ago: 0)
        let m = DiskChangesModel(node: node, store: store, scope: "~", now: { self.now })
        XCTAssertEqual(m.range, .day)
        XCTAssertEqual(m.base(for: .lastScan)?.finishedAt, now.addingTimeInterval(-2 * 3600))
        XCTAssertEqual(m.base(for: .day)?.finishedAt, now.addingTimeInterval(-25 * 3600))
        XCTAssertEqual(m.base(for: .week)?.finishedAt, now.addingTimeInterval(-7 * day - 3600))
        XCTAssertEqual(m.delta?.rows.first?.change, 2)

        m.range = .week
        XCTAssertEqual(m.delta?.rows.first?.change, 3)

        store.removeAll(nodeID: node.id)
        save(2, ago: 25 * 3600)
        save(3, ago: 2 * 3600)
        save(4, ago: 0)
        m.reload()
        XCTAssertFalse(m.available(.week))
        XCTAssertTrue(m.available(.day))
        XCTAssertEqual(m.range, .day)
    }

    func testOpensOnLastScanWithNoDayBase() {
        save(1, ago: 3600)
        save(2, ago: 0)
        let m = DiskChangesModel(node: node, store: store, scope: "~", now: { self.now })
        XCTAssertEqual(m.range, .lastScan)
        XCTAssertFalse(m.available(.day))
        XCTAssertNotNil(m.delta)

        let one = DiskChangesModel(node: node, store: store, scope: "/", now: { self.now })
        XCTAssertNil(one.delta)
        XCTAssertFalse(one.available(.lastScan))
    }

    func testShrunkHiddenByDefault() {
        save(10, ago: 3600)
        save(30, ago: 0, shrink: 400)
        let m = DiskChangesModel(node: node, store: store, scope: "~", now: { self.now })
        XCTAssertFalse(m.showShrunk)
        XCTAssertEqual(m.delta?.rows.map(\.name), ["tmp", "code"])
        XCTAssertEqual(m.visibleRows.map(\.name), ["code"])
        m.showShrunk = true
        XCTAssertEqual(m.visibleRows.map(\.name), ["tmp", "code"])
        XCTAssertEqual(m.lines.map(\.id), ["/Users/dev/tmp", "/Users/dev/code"])
    }

    // MARK: Cloud

    private func job(_ id: String, ago: TimeInterval, root: String = "/", refreshOf: String? = nil,
                     state: DiskScanJob.State = .done) -> DiskScanJob {
        DiskScanJob(id: id, nodeId: node.id.uuidString, state: state, root: root, refreshOf: refreshOf,
                    finishedTs: now.addingTimeInterval(-ago))
    }

    /// A Cloud host: the model lists the jobs and asks the server for the diff. It saves nothing.
    func testCloudHostUsesDiffRoute() async throws {
        let linked = Node(displayName: "web-1", kind: .ssh, sshUser: "ops", sshHost: "web-1",
                          cloud: CloudLink(enrolledAt: Date()))
        let api = FakeDiskScanDiffAPI()
        api.jobs = [
            job("j4", ago: 0),
            job("r1", ago: 600, refreshOf: "/"),
            job("h1", ago: 900, root: ""),
            job("j3", ago: 2 * 3600),
            job("j2", ago: 25 * 3600),
            job("q", ago: 0, state: .running),
        ]
        api.diff = DiskScanDiff(
            from: job("j2", ago: 25 * 3600), to: job("j4", ago: 0), root: "/", change: 300,
            fs: .init(mount: "/", fromUsed: 5000, toUsed: 5600, change: 600),
            unscanned: .init(from: 3000, to: 3500, change: 500),
            entries: [
                .init(path: "/var", name: "var", depth: 1, fromBytes: 100, toBytes: 400, change: 300, status: "grew"),
                .init(path: "/var/log", name: "log", depth: 2, fromBytes: 50, toBytes: 350, change: 300, status: "grew"),
                .init(path: "/var/log/app.log", name: "app.log", depth: 3, fromBytes: nil, toBytes: 300, change: 300,
                      status: "new", file: true, estimate: true),
                .init(path: "/home", name: "home", depth: 1, fromBytes: 900, toBytes: 800, change: -100, status: "shrank"),
            ])
        let m = DiskChangesModel(node: linked, store: store, scope: "/", cloud: api, now: { self.now })
        XCTAssertTrue(m.loading)
        await m.refresh()

        XCTAssertEqual(m.jobs.map(\.id), ["j4", "j3", "j2"])
        XCTAssertEqual(m.scanCount, 3)
        XCTAssertEqual(m.newestAt, now)
        XCTAssertEqual(m.range, .day)
        XCTAssertFalse(m.available(.week))
        XCTAssertEqual(api.calls.last?.from, "24h")
        XCTAssertEqual(api.calls.last?.to, "j4")
        XCTAssertEqual(api.calls.last?.depth, 3)

        let d = try XCTUnwrap(m.delta)
        XCTAssertEqual(d.usedChange, 600)
        XCTAssertEqual(d.from.used, 5000)
        XCTAssertEqual(d.to.finishedAt, now)
        XCTAssertEqual(d.unscanned, DiskDeltaGap(from: 3000, to: 3500, change: 500))
        XCTAssertEqual(DiskScanDeltaTests.rows(d.rows), "/var:grew:300 /var/log:grew:300 /var/log/app.log:new:300+ /home:shrank:-100")
        // A chain of single children shows as one row.
        XCTAssertEqual(m.visibleRows.map(\.name), ["var/log"])
        XCTAssertNil(m.error)

        m.range = .lastScan
        try await waitFor { api.calls.last?.from == "previous" }
        XCTAssertTrue(store.records(nodeID: linked.id).isEmpty)
    }

    func testCloudDiffErrorsShow() async {
        let api = FakeDiskScanDiffAPI()
        api.jobs = [job("j2", ago: 0), job("j1", ago: 3600)]
        api.diffError = DiskScanDiffError.noBase
        let m = DiskChangesModel(node: node, store: store, scope: "/", cloud: api, now: { self.now })
        await m.refresh()
        XCTAssertNil(m.delta)
        XCTAssertEqual(m.error, DiskScanDiffError.noBase.errorDescription)

        api.diffError = DiskScanDiffError.rootMismatch
        await m.loadDiff()
        XCTAssertEqual(m.error, DiskScanDiffError.rootMismatch.errorDescription)

        // One scan: no call, no error.
        api.jobs = [job("j2", ago: 0)]
        api.diffError = nil
        let calls = api.calls.count
        await m.refresh()
        XCTAssertEqual(api.calls.count, calls)
        XCTAssertNil(m.delta)
        XCTAssertNil(m.error)
        XCTAssertEqual(m.scanCount, 1)
    }

    func testCloudDiffDecodesWireShape() throws {
        let json = """
        {"from":{"id":"a","node_id":"n","state":"done","root":"/","finished_ts":"2026-12-12T03:00:00Z"},
         "to":{"id":"b","node_id":"n","state":"done","root":"/","finished_ts":"2026-12-13T03:00:00Z"},
         "root":"/","path":"/","change":100,
         "fs":{"mount":"/","from_used":5000,"to_used":5600,"change":600},
         "unscanned":{"from":3000,"to":3500,"change":500},
         "entries":[{"path":"/home","name":"home","depth":1,"from_bytes":900,"to_bytes":600,"change":-300,"status":"shrank"},
                    {"path":"/var/cache","name":"cache","depth":2,"from_bytes":null,"to_bytes":150,"change":150,"status":"new","estimate":true}],
         "truncated":false}
        """
        let d = try JSONDecoder().decode(DiskScanDiff.self, from: Data(json.utf8))
        XCTAssertEqual(d.to.id, "b")
        XCTAssertEqual(d.fs?.toUsed, 5600)
        XCTAssertEqual(d.entries.last?.fromBytes, nil)
        XCTAssertEqual(d.entries.last?.estimate, true)
        let delta = DiskScanDelta(diff: d)
        XCTAssertEqual(DiskScanDeltaTests.rows(delta.rows), "/home:shrank:-300 /var/cache:new:150+")
    }
}

/// A scripted server for "What changed".
@MainActor
final class FakeDiskScanDiffAPI: DiskScanDiffAPI {
    var jobs: [DiskScanJob] = []
    var diff: DiskScanDiff?
    var diffError: Error?
    private(set) var calls: [(from: String, to: String?, depth: Int)] = []

    func diskScans(nodeId: UUID) async throws -> [DiskScanJob] { jobs }

    func diskScanDiff(nodeId: UUID, from: String, to: String?, depth: Int) async throws -> DiskScanDiff {
        calls.append((from, to, depth))
        if let diffError { throw diffError }
        guard let diff else { throw DiskScanDiffError.server("no diff") }
        return diff
    }
}
