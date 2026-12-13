import XCTest
@testable import Towertail

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

/// The detail job and the tree stop over a real HTTP server.
@available(macOS 14.0, *)
@MainActor
final class CloudAgentRoutesTests: XCTestCase {
    private var server: LocalTestServer!
    private let token = "test-token"
    private let node = UUID()
    private let job = UUID()
    private let start = SampleCodec.parseRFC3339UTC("2026-12-01T14:40:08.000Z")!
    private var key: AgentKey { AgentKey(pid: 62092, start: start) }

    override func setUp() async throws {
        try await super.setUp()
        server = try LocalTestServer(token: token)
        try server.start()
    }

    override func tearDown() async throws {
        server.stop()
        server = nil
        try await super.tearDown()
    }

    private var client: RemoteClient { RemoteClient(config: .init(endpoint: server.baseURL, token: token)) }

    private func jobBody(_ state: String, detail: Bool = false, error: String? = nil) throws -> Data {
        let d = detail ? ",\"detail\":" + String(decoding: try AgentFixtures.fixture("agents-detail"), as: UTF8.self) : ""
        let e = error.map { ",\"error\":\"\($0)\"" } ?? ""
        return Data("""
        {"id":"\(job)","node_id":"\(node)","pid":62092,"start_ts":"2026-12-01T14:40:08.000Z","state":"\(state)",\
        "created_at":"2026-12-01T14:46:00Z"\(e)\(d)}
        """.utf8)
    }

    private func items(_ path: String) -> [URLQueryItem] {
        URLComponents(string: "http://x" + path)?.queryItems ?? []
    }

    func testRequestAgentDetailPosts() async throws {
        let body = try jobBody("queued")
        server.on("POST", "/v1/nodes/\(node.uuidString)/agents/detail") { _ in .json(202, body) }
        let j = try await client.requestAgentDetail(nodeID: node, pid: 62092, start: start)
        XCTAssertEqual(j.id, job)
        XCTAssertEqual(j.state, "queued")
        let req = try XCTUnwrap(server.captured.last)
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(items(req.path).first { $0.name == "pid" }?.value, "62092")
        XCTAssertEqual(items(req.path).first { $0.name == "start_ts" }?.value, "2026-12-01T14:40:08.000Z")
    }

    func testAgentDetailJobRoute() async throws {
        let body = try jobBody("done", detail: true)
        server.on("GET", "/v1/agents/details/\(job.uuidString)") { _ in .json(200, body) }
        let j = try await client.agentDetailJob(id: job)
        XCTAssertEqual(j.state, "done")
        XCTAssertEqual(j.detail?.pid, 62092)
        XCTAssertEqual(j.nodeID, node)
    }

    func testKillProcessTreeQuery() async throws {
        server.on("POST", "/v1/nodes/\(node.uuidString)/kill-process") { _ in .empty(202) }
        try await client.killProcess(nodeID: node, pid: 62092, start: start, tree: true, graceS: 5)
        let q = items(try XCTUnwrap(server.captured.last).path)
        XCTAssertEqual(q.first { $0.name == "tree" }?.value, "1")
        XCTAssertEqual(q.first { $0.name == "grace_s" }?.value, "5")
        XCTAssertEqual(q.first { $0.name == "start_ts" }?.value, "2026-12-01T14:40:08.000Z")
    }

    func testSamplerTooOld409() async throws {
        server.on("POST", "/v1/nodes/\(node.uuidString)/agents/detail") { _ in
            .json(409, Data(#"{"error":{"code":"sampler_too_old","message":"Update the sampler to use this."}}"#.utf8))
        }
        do {
            _ = try await client.requestAgentDetail(nodeID: node, pid: 1, start: start)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AgentClientError, .samplerTooOld)
        }
    }

    func testOtherConflictStaysHTTPError() async throws {
        server.on("POST", "/v1/nodes/\(node.uuidString)/kill-process") { _ in
            .json(409, Data(#"{"error":{"code":"conflict","message":"busy"}}"#.utf8))
        }
        do {
            try await client.killProcess(nodeID: node, pid: 1, start: start, tree: true, graceS: 5)
            XCTFail("expected an error")
        } catch RemoteClient.RemoteError.http(let code, _) {
            XCTAssertEqual(code, 409)
        }
    }

    func testForbiddenGivesServerText() async throws {
        server.on("POST", "/v1/nodes/\(node.uuidString)/kill-process") { _ in
            .json(403, Data(#"{"error":{"code":"forbidden","message":"admin role required"}}"#.utf8))
        }
        do {
            try await client.killProcess(nodeID: node, pid: 1, start: start, tree: true, graceS: 5)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AgentClientError, .notAllowed("admin role required"))
        }
    }

    // MARK: Cache polling

    /// Moves the clock each time the poll sleeps.
    private func drive(_ clock: ManualClock, until done: @MainActor () -> Bool) async throws {
        while !done() {
            if clock.sleeperCount > 0 { clock.advance(.seconds(1)) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testAgentDetailPollsUntilDone() async throws {
        let queued = try jobBody("queued"), done = try jobBody("done", detail: true)
        let polls = Counter()
        server.on("POST", "/v1/nodes/\(node.uuidString)/agents/detail") { _ in .json(202, queued) }
        server.on("GET", "/v1/agents/details/\(job.uuidString)") { _ in
            polls.next() < 3 ? .json(200, queued) : .json(200, done)
        }
        let clock = ManualClock()
        let cache = CloudHistoryCache(client: client, clock: clock)
        var result: AgentDetail?
        let task = Task { result = try await cache.agentDetail(node, key: key) }
        try await drive(clock) { result != nil }
        try await task.value
        XCTAssertEqual(result?.pid, 62092)
        XCTAssertEqual(server.captured.filter { $0.method == "GET" }.count, 3)
    }

    func testAgentDetailFailedJob() async throws {
        let failed = try jobBody("failed", error: "process gone")
        server.on("POST", "/v1/nodes/\(node.uuidString)/agents/detail") { _ in .json(202, failed) }
        let cache = CloudHistoryCache(client: client, clock: ManualClock())
        do {
            _ = try await cache.agentDetail(node, key: key)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AgentClientError, .failed("process gone"))
        }
    }

    func testAgentDetailGivesUpAfter50Polls() async throws {
        let queued = try jobBody("queued")
        server.on("POST", "/v1/nodes/\(node.uuidString)/agents/detail") { _ in .json(202, queued) }
        server.on("GET", "/v1/agents/details/\(job.uuidString)") { _ in .json(200, queued) }
        let clock = ManualClock()
        let cache = CloudHistoryCache(client: client, clock: clock)
        var failure: Error?
        let task = Task {
            do { _ = try await cache.agentDetail(node, key: key) } catch { failure = error }
        }
        try await drive(clock) { failure != nil }
        await task.value
        XCTAssertEqual(failure as? AgentClientError, .unavailable)
        XCTAssertEqual(server.captured.filter { $0.method == "GET" }.count, 50)
    }
}

@MainActor
final class CloudAgentClientTests: XCTestCase {
    private let host = FakeCloudLoader.node
    private let key = AgentKey(pid: 62092, start: SampleCodec.parseRFC3339UTC("2026-12-01T14:40:08.000Z")!)
    private var target: TreeStopTarget { TreeStopTarget(pid: key.pid, start: key.start, name: "claude", count: 4) }

    func testStopGivesSent() async {
        let loader = FakeCloudLoader()
        let outcome = await CloudAgentClient(host: host, loader: loader).stop(target)
        XCTAssertEqual(outcome, .sent(4))
        XCTAssertEqual(loader.stopRequests, [target])
    }

    func testStopForbiddenMessage() async {
        let loader = FakeCloudLoader()
        loader.stopError = AgentClientError.notAllowed("admin role required")
        let outcome = await CloudAgentClient(host: host, loader: loader).stop(target)
        XCTAssertEqual(outcome, .failure("admin role required"))
    }

    func testStopOldSamplerText() async {
        let loader = FakeCloudLoader()
        loader.stopError = AgentClientError.samplerTooOld
        let outcome = await CloudAgentClient(host: host, loader: loader).stop(target)
        XCTAssertEqual(outcome, .failure("Update the sampler to use this."))
    }

    func testDetailPassesThrough() async throws {
        let loader = FakeCloudLoader()
        loader.agentDetailResult = .success(try AgentFixtures.detail())
        let d = try await CloudAgentClient(host: host, loader: loader).detail(of: key)
        XCTAssertEqual(d.pid, 62092)
        XCTAssertEqual(loader.detailRequests, [key])
    }

    func testDetailErrorTextOfOldSampler() async {
        let loader = FakeCloudLoader()
        loader.agentDetailResult = .failure(AgentClientError.samplerTooOld)
        do {
            _ = try await CloudAgentClient(host: host, loader: loader).detail(of: key)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Update the sampler to use this.")
        }
    }

    func testStopPreviewText() {
        let c = CloudAgentClient(host: host, loader: FakeCloudLoader())
        XCTAssertEqual(c.stopPreview(TreeStopTarget(pid: 62337, start: key.start, name: "x", count: 2)),
                       "Cloud asks the sampler to stop pid 62337 and its children.")
    }

    func testFactoryGivesCloudClientForCloudNode() {
        let node = Node(displayName: "c", kind: .cloud)
        XCTAssertTrue(makeAgentHostClient(for: node, cloud: FakeCloudLoader()) is CloudAgentClient)
        XCTAssertNil(makeAgentHostClient(for: node, cloud: nil))
    }

    func testFactoryGivesCloudClientForLinkedSSHHost() {
        let node = Node(displayName: "web", kind: .ssh, sshUser: "u", sshHost: "h", cloud: CloudLink(enrolledAt: Date()))
        XCTAssertTrue(makeAgentHostClient(for: node, cloud: FakeCloudLoader()) is CloudAgentClient)
        XCTAssertNil(makeAgentHostClient(for: node, cloud: nil), "a linked host never falls back to SSH")
        let plain = Node(displayName: "db", kind: .ssh, sshUser: "u", sshHost: "d")
        XCTAssertTrue(makeAgentHostClient(for: plain, cloud: FakeCloudLoader()) is SamplerAgentClient)
    }
}
