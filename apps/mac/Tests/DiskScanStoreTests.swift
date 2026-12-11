import XCTest
@testable import Towertail

@MainActor
final class DiskScanStoreTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("towertail-scan-\(UUID().uuidString).sqlite")
    }

    private func result(_ bytes: Int64) -> DiskScanResult {
        DiskScanResult(
            root: "/Users/dev", os: "darwin", hostname: "mac", startedTs: "2026-10-15T09:12:00Z",
            durationMs: 41_000, scannedBytes: bytes,
            tree: DiskNode(n: "/Users/dev", b: bytes, c: [DiskNode(n: "code", b: bytes, cat: .code, id: "x")])
        )
    }

    func testKeepsLastThreePerNodeAndScope() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DiskScanStore(url: url)
        let node = UUID()
        let other = UUID()
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        for i in 0..<5 {
            store.save(nodeID: node, scope: "~", result: result(Int64(i + 1)), finishedAt: t0.addingTimeInterval(Double(i)))
        }
        store.save(nodeID: node, scope: "/", result: result(99), finishedAt: t0)
        store.save(nodeID: other, scope: "~", result: result(7), finishedAt: t0)

        let home = store.records(nodeID: node, scope: "~")
        XCTAssertEqual(home.map(\.result.scannedBytes), [5, 4, 3])
        XCTAssertEqual(home.first?.durationMs, 41_000)
        XCTAssertEqual(store.latest(nodeID: node, scope: "/")?.result.scannedBytes, 99)
        XCTAssertEqual(store.records(nodeID: node).count, 4)
        XCTAssertEqual(store.latest(nodeID: other)?.result, result(7))

        // A new store on the same file sees the same rows.
        let again = DiskScanStore(url: url)
        XCTAssertEqual(again.records(nodeID: node, scope: "~").count, 3)

        store.removeAll(nodeID: node)
        XCTAssertTrue(store.records(nodeID: node).isEmpty)
        XCTAssertEqual(store.records(nodeID: other).count, 1)
    }

    func testKeepsOnePerDay() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DiskScanStore(url: url)
        let node = UUID()
        let cal = Calendar.current
        let noon = cal.date(bySettingHour: 12, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_790_000_000))!
        // Two saves on each of 10 days, at 10:00 and 14:00 local time.
        var times: [Date] = []
        for day in 0..<10 {
            let d = cal.date(byAdding: .day, value: day - 9, to: noon)!
            times += [d.addingTimeInterval(-2 * 3600), d.addingTimeInterval(2 * 3600)]
        }
        for (i, t) in times.enumerated() {
            store.save(nodeID: node, scope: "~", result: result(Int64(i)), finishedAt: t)
        }
        // The 3 newest (19, 18, 17) and the newest of each of the last 8 days.
        let want: [Int64] = [19, 18, 17, 15, 13, 11, 9, 7, 5]
        XCTAssertEqual(store.records(nodeID: node, scope: "~").map(\.result.scannedBytes), want)
    }

    func testStoresFixtureResult() throws {
        let r = try ScanFixtures.result("linux")
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DiskScanStore(url: url)
        let node = UUID()
        let rev = store.revision
        store.save(nodeID: node, scope: "/", result: r)
        XCTAssertGreaterThan(store.revision, rev)
        XCTAssertEqual(store.latest(nodeID: node)?.result, r)
    }

    func testReplaceLatestKeepsTimeAndHistory() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DiskScanStore(url: url)
        let node = UUID()
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        store.save(nodeID: node, scope: "~", result: result(1), finishedAt: t0)
        store.save(nodeID: node, scope: "~", result: result(2), finishedAt: t0.addingTimeInterval(60))
        store.save(nodeID: node, scope: "/", result: result(3), finishedAt: t0.addingTimeInterval(120))

        store.replaceLatest(nodeID: node, scope: "~", result: result(9))
        let rows = store.records(nodeID: node, scope: "~")
        XCTAssertEqual(rows.map(\.result.scannedBytes), [9, 1])
        XCTAssertEqual(rows.first?.finishedAt, t0.addingTimeInterval(60))
        XCTAssertEqual(store.latest(nodeID: node, scope: "/")?.result.scannedBytes, 3)
    }

    func testPicksPerNodeAndScope() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = DiskScanStore(url: url)
        let node = UUID()
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        store.savePick(CleanupPick(kind: .mine, key: "/a", addedAt: t0), nodeID: node, scope: "~")
        store.savePick(CleanupPick(kind: .hidden, key: "npm|~/.npm", addedAt: t0.addingTimeInterval(1)), nodeID: node, scope: "~")
        store.savePick(CleanupPick(kind: .mine, key: "/a", on: false, addedAt: t0.addingTimeInterval(9)), nodeID: node, scope: "~")
        store.savePick(CleanupPick(kind: .mine, key: "/b", addedAt: t0), nodeID: node, scope: "/")

        XCTAssertEqual(store.picks(nodeID: node, scope: "~"), [
            CleanupPick(kind: .mine, key: "/a", on: false, addedAt: t0),
            CleanupPick(kind: .hidden, key: "npm|~/.npm", addedAt: t0.addingTimeInterval(1)),
        ])
        store.removePick(.mine, key: "/a", nodeID: node, scope: "~")
        XCTAssertEqual(store.picks(nodeID: node, scope: "~").map(\.key), ["npm|~/.npm"])
        store.removeAll(nodeID: node)
        XCTAssertTrue(store.picks(nodeID: node, scope: "/").isEmpty)
    }
}
