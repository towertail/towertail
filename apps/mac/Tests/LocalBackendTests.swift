import XCTest
@testable import Towertail

@MainActor
final class LocalBackendTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-backend-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testRemoveNodeDeletesItsRows() throws {
        let b = LocalBackend(settingsURL: dir.appendingPathComponent("settings.json"),
                             historyURL: dir.appendingPathComponent("history.sqlite"))
        let gone = Node(displayName: "gone", kind: .ssh, sshUser: "u", sshHost: "a")
        let kept = Node(displayName: "kept", kind: .ssh, sshUser: "u", sshHost: "b")
        b.nodes.addMany([gone, kept])
        for n in [gone, kept] {
            b.history.append(nodeID: n.id, point: HistoryPoint(t: Date(), cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil))
            b.history.appendProcs(nodeID: n.id, t: Date(), root: false, items: [])
            b.diskScans.save(nodeID: n.id, scope: "/", result: try ScanFixtures.result("linux"))
        }

        b.removeNode(id: gone.id)
        XCTAssertNil(b.nodes.node(withId: gone.id))
        XCTAssertTrue(b.history.loadRecent(nodeID: gone.id).isEmpty)
        XCTAssertTrue(b.history.loadRecentProcs(nodeID: gone.id).isEmpty)
        XCTAssertTrue(b.diskScans.records(nodeID: gone.id).isEmpty)
        XCTAssertEqual(b.history.loadRecent(nodeID: kept.id).count, 1)
        XCTAssertEqual(b.history.loadRecentProcs(nodeID: kept.id).count, 1)
        XCTAssertEqual(b.diskScans.records(nodeID: kept.id).count, 1)
    }
}
