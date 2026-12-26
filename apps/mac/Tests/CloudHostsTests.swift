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
        hosts = CloudHosts(client: RemoteClient(config: .init(endpoint: server.baseURL, token: token)), nodes: nodes)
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

    // MARK: Fields (PUT /v1/nodes/:id)

    private func serveNode() {
        let stored = Data(#"""
        {"id":"\#(host.id.uuidString)","displayName":"web","kind":"ssh","tags":[],"enabled":true,
         "iconOnWarn":true,"iconOnCritical":true,"notifyOnWarn":true,"notifyOnCritical":true,
         "favorite":false,"allowDiskScan":true,"allowCleanup":false,"hideProcFolders":true,
         "ignoredProcs":["pg_dump"],"thresholdOverrides":{"cpu":{"warn":0.5,"critical":0.7}},"mutedSignals":["disk"],
         "customLongProc":{"enabled":true,"cpuPct":40,"sustainSeconds":600,"notify":"all","ignore":[]},
         "rulesOrigin":{"client":"web","at":"2026-12-01T10:00:00.5Z"},"createdAt":"2026-12-01T10:00:00.123456Z"}
        """#.utf8)
        server.on("GET", "/v1/nodes/\(host.id.uuidString)") { _ in .json(200, stored) }
        server.on("PUT", "/v1/nodes/\(host.id.uuidString)") { req in .json(200, req.body) }
    }

    private func puts() -> [[String: Any]] {
        server.captured.filter { $0.method == "PUT" }.compactMap {
            try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any]
        }
    }

    func testEachFieldChangeSendsOnePutWithTheFullNode() async throws {
        serveNode()
        var fields = host.cloudFields
        fields.displayName = "web-1"
        try await hosts.save(fields, for: host.id)
        fields.tags = ["prod"]
        try await hosts.save(fields, for: host.id)
        fields.enabled = false
        try await hosts.save(fields, for: host.id)
        fields.notifyOnWarn = false
        fields.iconOnWarn = false
        try await hosts.save(fields, for: host.id)

        let bodies = puts()
        XCTAssertEqual(bodies.count, 4, "one PUT for each change")
        XCTAssertEqual(server.captured.filter { $0.method == "GET" }.count, 4, "each PUT reads the node first")
        for body in bodies {
            XCTAssertEqual(body["hideProcFolders"] as? Bool, true)
            XCTAssertEqual(body["allowDiskScan"] as? Bool, true)
            XCTAssertEqual(body["ignoredProcs"] as? [String], ["pg_dump"])
            XCTAssertEqual(body["mutedSignals"] as? [String], ["disk"])
            XCTAssertNotNil(body["thresholdOverrides"] as? [String: Any])
            XCTAssertNotNil(body["customLongProc"] as? [String: Any])
            XCTAssertNil(body["rulesOrigin"], "a field change is no rules change")
        }
        let last = try XCTUnwrap(bodies.last)
        XCTAssertEqual(last["displayName"] as? String, "web-1")
        XCTAssertEqual(last["tags"] as? [String], ["prod"])
        XCTAssertEqual(last["enabled"] as? Bool, false)
        XCTAssertEqual(last["notifyOnWarn"] as? Bool, false)
        XCTAssertEqual(last["iconOnWarn"] as? Bool, false)
        XCTAssertEqual(last["notifyOnCritical"] as? Bool, true)

        let local = try XCTUnwrap(nodes.node(withId: host.id))
        XCTAssertEqual(local.cloudFields, fields, "the local node takes the reply of the cloud")
        XCTAssertNotNil(local.cloud, "the Cloud link stays")
        XCTAssertEqual(local.sshHost, "h")
    }

    func testFavoriteStaysLocal() async throws {
        serveNode()
        var n = host!
        n.favorite = true
        nodes.update(n)
        var fields = n.cloudFields
        fields.displayName = "web-1"
        try await hosts.save(fields, for: host.id)
        XCTAssertEqual(puts().first?["favorite"] as? Bool, false, "the PUT keeps the value of the cloud")
        XCTAssertEqual(nodes.node(withId: host.id)?.favorite, true)
    }

    func testNonAdminSaveKeepsTheLocalNode() async throws {
        serveNode()
        server.on("PUT", "/v1/nodes/\(host.id.uuidString)") { _ in .json(403, Data("{}".utf8)) }
        var fields = host.cloudFields
        fields.displayName = "web-1"
        do {
            try await hosts.save(fields, for: host.id)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Only an org admin can change this.")
        }
        XCTAssertEqual(nodes.node(withId: host.id)?.displayName, "web")
    }

    func testFieldsAreReadOnlyForNonAdmin() throws {
        func me(_ role: String) throws -> CloudMe {
            try JSONDecoder().decode(CloudMe.self, from: Data(
                #"{"user":{"email":"a@b.c"},"org":{"name":"A","plan":"team"},"role":"\#(role)"}"#.utf8))
        }
        XCTAssertNil(ServerDetailView.cloudLock(isCloud: false, signedIn: false, me: nil), "an SSH-only host is never locked")
        XCTAssertNil(ServerDetailView.cloudLock(isCloud: true, signedIn: true, me: try me("admin")))
        XCTAssertNil(ServerDetailView.cloudLock(isCloud: true, signedIn: true, me: try me("owner")))
        XCTAssertEqual(ServerDetailView.cloudLock(isCloud: true, signedIn: true, me: try me("member")),
                       "The cloud holds these settings. Only an org admin can change them.")
        XCTAssertEqual(ServerDetailView.cloudLock(isCloud: true, signedIn: true, me: try me("viewer")),
                       "The cloud holds these settings. Only an org admin can change them.")
        XCTAssertEqual(ServerDetailView.cloudLock(isCloud: true, signedIn: false, me: nil),
                       "Sign in to Cloud to change these settings.")
    }

    // MARK: Snooze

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
