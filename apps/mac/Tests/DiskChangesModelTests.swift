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
}
