import XCTest
@testable import Towertail

@MainActor
final class LocalBackendTests: XCTestCase {
    private var dir: URL!
    private var settingsURL: URL { dir.appendingPathComponent("settings.json") }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-backend-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeBackend() -> LocalBackend {
        LocalBackend(settingsURL: settingsURL, historyURL: dir.appendingPathComponent("history.sqlite"))
    }

    func testNodeCRUDRoundTrips() async throws {
        let b = makeBackend()
        let initial = b.nodes.nodes.count
        let n = Node(displayName: "unit-test", kind: .ssh, sshUser: "u", sshHost: "h")

        try await b.addNode(n)
        XCTAssertEqual(b.nodes.nodes.count, initial + 1)

        var updated = n
        updated.displayName = "unit-test-renamed"
        try await b.updateNode(updated)
        XCTAssertEqual(b.nodes.node(withId: n.id)?.displayName, "unit-test-renamed")

        try await b.setNodeFavorite(id: n.id, favorite: true)
        XCTAssertEqual(b.nodes.node(withId: n.id)?.favorite, true)

        try await b.setNodeSnooze(id: n.id, until: Date().addingTimeInterval(60))
        XCTAssertNotNil(b.nodes.node(withId: n.id)?.snoozedUntil)

        try await b.removeNode(id: n.id)
        XCTAssertNil(b.nodes.node(withId: n.id))
    }

    func testRemoveNodeDeletesItsRows() async throws {
        let b = makeBackend()
        let gone = Node(displayName: "gone", kind: .ssh, sshUser: "u", sshHost: "a")
        let kept = Node(displayName: "kept", kind: .ssh, sshUser: "u", sshHost: "b")
        try await b.addNodes([gone, kept])
        for n in [gone, kept] {
            b.history.append(nodeID: n.id, point: HistoryPoint(t: Date(), cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil))
            b.history.appendProcs(nodeID: n.id, t: Date(), root: false, items: [])
            b.diskScans.save(nodeID: n.id, scope: "/", result: try ScanFixtures.result("linux"))
        }

        try await b.removeNode(id: gone.id)
        XCTAssertTrue(b.history.loadRecent(nodeID: gone.id).isEmpty)
        XCTAssertTrue(b.history.loadRecentProcs(nodeID: gone.id).isEmpty)
        XCTAssertTrue(b.diskScans.records(nodeID: gone.id).isEmpty)
        XCTAssertEqual(b.history.loadRecent(nodeID: kept.id).count, 1)
        XCTAssertEqual(b.history.loadRecentProcs(nodeID: kept.id).count, 1)
        XCTAssertEqual(b.diskScans.records(nodeID: kept.id).count, 1)
    }

    func testBulkAddNodes() async throws {
        let b = makeBackend()
        let initial = b.nodes.nodes.count
        try await b.addNodes((0..<5).map { Node(displayName: "bulk-\($0)", kind: .ssh, sshUser: "u", sshHost: "h\($0)") })
        XCTAssertEqual(b.nodes.nodes.count, initial + 5)
    }

    func testUpdateServerSettingsPersists() async throws {
        let b = makeBackend()
        b.serverSettings.notifyDebounceSeconds += 7
        try await b.updateServerSettings(b.serverSettings)
        XCTAssertEqual(ServerSettings(url: settingsURL).notifyDebounceSeconds, b.serverSettings.notifyDebounceSeconds)
    }
}
