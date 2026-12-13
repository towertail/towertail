import XCTest
@testable import Towertail

@available(macOS 14.0, *)
@MainActor
final class CloudHostsTests: XCTestCase {
    private let token = "cloud-user-token"
    private var server: LocalTestServer!
    private var dir: URL!
    private var nodes: NodeStore!
    private var host: Node!
    private var hosts: CloudHosts!

    override func setUp() async throws {
        try await super.setUp()
        server = try LocalTestServer(token: token)
        try server.start()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-hosts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        host = Node(displayName: "web", kind: .ssh, sshUser: "u", sshHost: "h", cloud: CloudLink(enrolledAt: Date()))
        nodes = NodeStore(nodes: [host], url: dir.appendingPathComponent("nodes.json"))
        hosts = CloudHosts(api: RemoteClient(config: .init(endpoint: server.baseURL, token: token)), nodes: nodes)
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: dir)
        try await super.tearDown()
    }

    /// The node as the server sends it, with fractional seconds in the times.
    private func nodeJSON(_ extra: String = "") -> Data {
        Data("""
        {"id":"\(host.id.uuidString)","displayName":"web","kind":"ssh","tags":[],"enabled":true,
         "iconOnWarn":true,"iconOnCritical":true,"notifyOnWarn":true,"notifyOnCritical":true,
         "favorite":false,"allowDiskScan":false,"allowCleanup":false,"hideProcFolders":false,
         "mutedSignals":[],"createdAt":"2026-12-01T10:00:00.123456Z"\(extra)}
        """.utf8)
    }

    func testSnoozeCallsTheCloudRouteAndTakesTheCloudState() async throws {
        let snoozed = nodeJSON(#","snoozedUntil":"2030-01-01T10:00:00.5Z""#)
        server.on("POST", "/v1/nodes/\(host.id.uuidString)/snooze") { _ in .json(200, snoozed) }
        try await hosts.snooze(host.id, until: Date().addingTimeInterval(3600))
        let req = try XCTUnwrap(server.captured.first)
        XCTAssertEqual(req.method, "POST")
        XCTAssertTrue(req.path.hasPrefix("/v1/nodes/\(host.id.uuidString)/snooze?until="), req.path)
        let until = try XCTUnwrap(nodes.node(withId: host.id)?.snoozedUntil)
        XCTAssertEqual(until.timeIntervalSince1970, 1_893_492_000.5, accuracy: 0.01, "the node shows the time of the cloud")
    }

    func testClearSnoozeSendsDelete() async throws {
        var n = host!
        n.snoozedUntil = Date().addingTimeInterval(600)
        nodes.update(n)
        let cleared = nodeJSON()
        server.on("DELETE", "/v1/nodes/\(host.id.uuidString)/snooze") { _ in .json(200, cleared) }
        try await hosts.snooze(host.id, until: nil)
        XCTAssertEqual(server.captured.map(\.method), ["DELETE"])
        XCTAssertNil(nodes.node(withId: host.id)?.snoozedUntil)
    }

    func testSnoozeErrorKeepsTheLocalNode() async {
        server.on("POST", "/v1/nodes/\(host.id.uuidString)/snooze") { _ in .json(403, Data("{}".utf8)) }
        do {
            try await hosts.snooze(host.id, until: Date().addingTimeInterval(3600))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Your role cannot snooze this host.")
        }
        XCTAssertNil(nodes.node(withId: host.id)?.snoozedUntil)
    }
}
