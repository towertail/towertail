import XCTest
@testable import Towertail

@available(macOS 14.0, *)
@MainActor
final class LongProcIgnoreTests: XCTestCase {
    private let token = "cloud-user-token"
    private let hostA = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private var server: LocalTestServer!
    private var dir: URL!
    private var settings: ServerSettings!
    private var nodes: NodeStore!
    private var rules: CloudRules!
    private var plain: Node!

    override func setUp() async throws {
        try await super.setUp()
        server = try LocalTestServer(token: token)
        try server.start()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-ignore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        settings = ServerSettings(url: dir.appendingPathComponent("settings.json"))
        let linked = Node(id: hostA, displayName: "web", kind: .ssh, sshUser: "u", sshHost: "h", cloud: CloudLink(enrolledAt: Date()))
        plain = Node(displayName: "db", kind: .ssh, sshUser: "u", sshHost: "d")
        nodes = NodeStore(nodes: [linked, plain], url: dir.appendingPathComponent("nodes.json"))
        let client = RemoteClient(config: .init(endpoint: server.baseURL, token: token))
        rules = CloudRules(client: client, device: "test-mac", cache: nil, gap: 0.05)
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "rules-view", withExtension: "json"))
        let view = try Data(contentsOf: url)
        server.on("GET", "/v1/rules") { _ in .json(200, view) }
        server.on("PUT", "/v1/nodes/\(hostA.uuidString)/rules") { _ in .json(200, Data("{}".utf8)) }
        server.on("PUT", "/v1/settings") { _ in .json(200, Data("{}".utf8)) }
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: dir)
        try await super.tearDown()
    }

    private func action(cloud: Bool = true) -> LongProcIgnore {
        LongProcIgnore(settings: settings, nodes: nodes, servers: ServerStore(), backend: nil, cloud: cloud ? rules : nil)
    }

    private func body(_ method: String, _ path: String) throws -> [String: Any] {
        let req = try XCTUnwrap(server.captured.last { $0.method == method && $0.path == path })
        return try XCTUnwrap(JSONSerialization.jsonObject(with: req.body) as? [String: Any])
    }

    func testHostScopeOnCloudHostWritesCloudHostRules() async throws {
        try await action().ignore("node", on: .host(hostA))
        let json = try body("PUT", "/v1/nodes/\(hostA.uuidString)/rules")
        XCTAssertEqual(json["ignoredProcs"] as? [String], ["pg_dump", "node"])
        XCTAssertNotNil(json["thresholds"], "the other host rules stay")
        XCTAssertEqual(json["muted"] as? [String], ["long"])
        XCTAssertEqual(nodes.node(withId: hostA)?.ignoredProcs, [], "the local list does not change")
    }

    func testAllHostsFromCloudHostWritesOrgSettings() async throws {
        let before = settings.longProc.ignore
        try await action().ignore("node", on: .allHosts, from: hostA)
        let json = try body("PUT", "/v1/settings")
        let longProc = try XCTUnwrap(json["longProc"] as? [String: Any])
        XCTAssertEqual(longProc["ignore"] as? [String], ["backup", "node"])
        XCTAssertEqual(longProc["cpuPct"] as? Double, 50, "the other fields of the org rule stay")
        XCTAssertEqual((json["rulesOrigin"] as? [String: Any])?["client"] as? String, "mac")
        XCTAssertEqual(settings.longProc.ignore, before, "the local settings do not change")
    }

    func testSSHOnlyHostKeepsLocalLists() async throws {
        try await action().ignore("node", on: .host(plain.id))
        try await action().ignore("rsync", on: .allHosts, from: plain.id)
        XCTAssertEqual(nodes.node(withId: plain.id)?.ignoredProcs, ["node"])
        XCTAssertTrue(settings.longProc.ignoreSet().contains("rsync"))
        XCTAssertTrue(server.captured.isEmpty, "an SSH-only host sends nothing to the cloud")
    }

    func testCloudHostWithoutSignInFails() async {
        do {
            try await action(cloud: false).ignore("node", on: .host(hostA))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CloudHostError, .signedOut)
        }
        XCTAssertEqual(nodes.node(withId: hostA)?.ignoredProcs, [])
    }
}
