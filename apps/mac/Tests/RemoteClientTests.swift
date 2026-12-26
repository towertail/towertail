import XCTest
@testable import Towertail

/// `RemoteClient` against LocalTestServer: real HTTP and WebSocket.
@available(macOS 14.0, *)
@MainActor
final class RemoteClientTests: XCTestCase {
    var server: LocalTestServer!
    let token = "test-token-abc123"

    private var client: RemoteClient { RemoteClient(config: .init(endpoint: server.baseURL, token: token)) }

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

    func testListNodesReturnsSeededFleet() async throws {
        let body = try JSONEncoder().encode([sshNode(name: "node-a").toRemote()])
        server.on("GET", "/v1/nodes") { _ in .json(200, body) }
        let nodes = try await client.listNodes()
        XCTAssertEqual(nodes.map(\.displayName), ["node-a"])
        XCTAssertEqual(nodes.first?.sshUser, "u")
    }

    func testSendsBearerToken() async throws {
        server.on("GET", "/v1/nodes") { _ in .json(200, Data("[]".utf8)) }
        _ = try await client.listNodes()
        let cap = try lastRequest()
        XCTAssertEqual(cap.headers["authorization"], "Bearer \(token)")
    }

    func testDeleteNodeByPath() async throws {
        let id = UUID()
        // Prefix match: registering "/v1/nodes/" lets the server accept
        // "/v1/nodes/<uuid>".
        server.on("DELETE", "/v1/nodes/") { req in
            XCTAssertTrue(req.path.hasSuffix(id.uuidString))
            return .empty(204)
        }
        try await client.deleteNode(id: id)
    }

    func test4xxSurfacesHTTPError() async throws {
        server.on("GET", "/v1/nodes") { _ in
            .json(500, Data("{\"error\":{\"code\":\"boom\",\"message\":\"kaput\"}}".utf8))
        }
        do {
            _ = try await client.listNodes()
            XCTFail("expected HTTP error")
        } catch let RemoteClient.RemoteError.http(code, body) {
            XCTAssertEqual(code, 500)
            XCTAssertTrue(body.contains("kaput"))
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testWrongTokenIsRejected() async throws {
        server.on("GET", "/v1/nodes") { _ in .json(200, Data("[]".utf8)) }
        let client = RemoteClient(config: .init(endpoint: server.baseURL, token: "wrong"))
        do {
            _ = try await client.listNodes()
            XCTFail("expected 401")
        } catch let RemoteClient.RemoteError.http(code, _) {
            XCTAssertEqual(code, 401)
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testStreamOffersNoCompression() async throws {
        let client = self.client
        let stream = client.openStream { _ in }
        defer { stream.cancel() }
        try await waitFor(timeout: 5) { self.server.hasWebSocketClient }
        let ext = server.lastWebSocketHeaders["sec-websocket-extensions"] ?? ""
        XCTAssertFalse(ext.contains("permessage-deflate"), ext)
    }

    // MARK: - History

    private func historyBody(_ node: UUID, series: String) -> Data {
        Data("""
        {"node_id":"\(node)","series":{\(series)},"from":"2026-04-20T11:00:00Z","to":"2026-04-20T12:00:00Z","resolution":"raw"}
        """.utf8)
    }

    private func query(_ req: LocalTestServer.CapturedRequest) -> [URLQueryItem] {
        URLComponents(string: "http://x" + req.path)?.queryItems ?? []
    }

    func testBackfillCardsFillsSeries() async throws {
        let id = UUID()
        let store = ServerStore()
        let vm = ServerViewModel(id: id, hostname: "h", dnsName: "x", osArch: "linux/arm64")
        store.register(vm)
        let body = Data("""
        {"from":"2026-04-20T11:30:00Z","to":"2026-04-20T12:00:00Z","resolution":"raw","nodes":[\
        {"node_id":"\(id)","series":{"cpu":[{"ts":"2026-04-20T11:59:50Z","value":40},{"ts":"2026-04-20T12:00:00Z","value":60}]}}]}
        """.utf8)
        server.on("GET", "/v1/history") { _ in .json(200, body) }
        await RemoteHistoryLoader(cache: CloudHistoryCache(client: client), store: store).backfillCards([id])
        XCTAssertEqual(vm.cpu.snapshot().map(\.v), [0.4, 0.6])
        let items = query(try XCTUnwrap(server.captured.last))
        XCTAssertEqual(items.first { $0.name == "nodes" }?.value, id.uuidString)
        XCTAssertEqual(items.first { $0.name == "metrics" }?.value, "cpu,mem,net_rx,net_tx")
    }

    private let hour: ClosedRange<Date> = Date(timeIntervalSince1970: 1_800_000_000 - 3600)...Date(timeIntervalSince1970: 1_800_000_000)

    func testWindowAndDisksUseTheirRoutes() async throws {
        let id = UUID()
        server.on("GET", "/v1/nodes/\(id)/disks") { _ in
            .json(200, Data(#"{"mounts":[{"mount":"/","fs":"ext4","points":[{"ts":"2026-04-20T12:00:00Z","used":50,"total":100,"inodes_used":9,"inodes_total":10}]}]}"#.utf8))
        }
        let io = historyBody(id, series: #""disk_read":[{"ts":"2026-04-20T12:00:00Z","value":1048576}],"disk_write":[{"ts":"2026-04-20T12:00:00Z","value":0}]"#)
        server.on("GET", "/v1/nodes/\(id)/history") { _ in .json(200, io) }
        let loader = RemoteHistoryLoader(cache: CloudHistoryCache(client: client), store: ServerStore())
        let disks = try await loader.disks(host: id, window: hour)
        let r = try await loader.window(host: id, metrics: ["disk_read", "disk_write"], window: hour, step: .seconds(10))
        XCTAssertEqual(disks.mounts.first?.points.first?.inodesUsed, 9)
        XCTAssertEqual(r.series["disk_read"]?.first?.value, 1_048_576)
        let hist = try XCTUnwrap(server.captured.first { $0.path.hasPrefix("/v1/nodes/\(id)/history") })
        let items = query(hist)
        XCTAssertEqual(items.first { $0.name == "metrics" }?.value, "disk_read,disk_write")
        XCTAssertEqual(items.first { $0.name == "step" }?.value, "10s")
        XCTAssertTrue(server.captured.contains { $0.path.hasPrefix("/v1/nodes/\(id)/disks") })
    }

    func testWindowErrorThrows() async throws {
        let id = UUID()
        server.on("GET", "/v1/nodes/\(id)/history") { _ in
            .json(400, Data(#"{"error":{"code":"bad_request","message":"metric has no rollup for this range"}}"#.utf8))
        }
        do {
            _ = try await client.history(nodeID: id, metrics: ["cpu"], from: hour.lowerBound, to: hour.upperBound)
            XCTFail("expected an error")
        } catch let RemoteClient.RemoteError.http(code, body) {
            XCTAssertEqual(code, 400)
            XCTAssertEqual(RemoteClient.errorMessage(Data(body.utf8)), "metric has no rollup for this range")
            XCTAssertEqual(CloudHistoryError.message(RemoteClient.RemoteError.http(code, body)), "metric has no rollup for this range")
        }
    }

    func testHistoryDecodesFractionalSeconds() async throws {
        let id = UUID()
        let body = historyBody(id, series: #""cpu":[{"ts":"2026-04-20T12:00:00.123Z","value":5}]"#)
        server.on("GET", "/v1/nodes/\(id)/history") { _ in .json(200, body) }
        let r = try await client.history(nodeID: id, metrics: ["cpu"], from: Date(timeIntervalSince1970: 0), to: Date())
        let t = try XCTUnwrap(r.series["cpu"]?.first?.ts)
        XCTAssertEqual(t.timeIntervalSince1970.truncatingRemainder(dividingBy: 1), 0.123, accuracy: 0.001)
    }

    func testProcessesAtSendsTsByLimit() async throws {
        let id = UUID()
        server.on("GET", "/v1/nodes/\(id)/processes/at") { _ in
            .json(200, Data("""
            {"node_id":"\(id)","ts":"2026-04-20T12:00:00Z","tier":"raw","bucket_s":0,"by":"mem","total":2,\
            "processes":[{"key":"0a.Z28","pid":7,"name":"go","cmd":"go test","cpu_pct":12.5,"rss":2048}]}
            """.utf8))
        }
        let ts = Date(timeIntervalSince1970: 1_776_686_400)
        let snap = try await client.processesAt(nodeID: id, ts: ts, by: .rss, limit: 20)
        XCTAssertEqual(snap.processes.first?.pid, 7)
        XCTAssertGreaterThan(snap.bytes, 0)
        let items = query(try XCTUnwrap(server.captured.last))
        XCTAssertEqual(items.first { $0.name == "ts" }?.value, "2026-04-20T12:00:00Z")
        XCTAssertEqual(items.first { $0.name == "by" }?.value, "mem")
        XCTAssertEqual(items.first { $0.name == "limit" }?.value, "20")
    }

    func testOffendersSendsSeries60() async throws {
        let id = UUID()
        server.on("GET", "/v1/nodes/\(id)/processes") { _ in
            .json(200, Data("""
            {"node_id":"\(id)","from":"2026-04-20T11:00:00Z","to":"2026-04-20T12:00:00Z",\
            "series_from":"2026-04-20T11:00:00Z","series_step_s":60,\
            "processes":[{"key":"0a.Z28","name":"go","cmd":"go test","cpu_pct_avg":12.5,"cpu_pct_max":90,"rss_max":2048,\
            "series":{"cpu":[1,2],"rss":[3,4]}}]}
            """.utf8))
        }
        let r = try await client.offenders(
            nodeID: id, from: Date(timeIntervalSince1970: 0), to: Date(), by: .cpu, limit: 10, series: 60
        )
        XCTAssertEqual(r.processes.first?.rssMax, 2048)
        XCTAssertEqual(r.seriesStepS, 60)
        let items = query(try XCTUnwrap(server.captured.last))
        XCTAssertEqual(items.first { $0.name == "series" }?.value, "60")
        XCTAssertEqual(items.first { $0.name == "limit" }?.value, "10")
        XCTAssertEqual(items.first { $0.name == "by" }?.value, "cpu")
    }

    func testProcessKeyIsPercentEncoded() async throws {
        let id = UUID()
        server.on("GET", "/v1/nodes/\(id)/processes/") { _ in
            .json(200, Data("""
            {"node_id":"\(id)","key":"k","name":"go","cmd":"","from":"2026-04-20T11:00:00Z","to":"2026-04-20T12:00:00Z",\
            "resolution":"10s","points":[]}
            """.utf8))
        }
        _ = try await client.process(nodeID: id, key: "0a1b.a/b c", from: Date(timeIntervalSince1970: 0), to: Date(), step: .seconds(10))
        let path = try XCTUnwrap(server.captured.last).path
        XCTAssertTrue(path.hasPrefix("/v1/nodes/\(id)/processes/0a1b.a%2Fb%20c?"), path)
        XCTAssertEqual(query(try XCTUnwrap(server.captured.last)).first { $0.name == "step" }?.value, "10s")
    }

    // MARK: - Helpers

    private func lastRequest() throws -> LocalTestServer.CapturedRequest {
        guard let last = server.captured.last else {
            throw XCTSkip("no request captured")
        }
        return last
    }

    private func sshNode(name: String = "db") -> Node {
        Node(displayName: name, kind: .ssh, sshUser: "u", sshHost: "h")
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Rule overrides on the wire

    func testNodeRulesRoundTrip() throws {
        var node = sshNode()
        node.thresholdOverrides = ThresholdOverrides(mem: ThresholdPair(warn: 0.6, critical: 0.7))
        node.mutedSignals = MutedSignals([.cpu], long: true)
        node.customLongProc = LongProcRule(enabled: true, cpuPct: 90, sustainSeconds: 600, notify: .off, ignore: [])
        node.ignoredProcs = ["postgres"]
        let back = try JSONDecoder().decode(RemoteNode.self, from: JSONEncoder().encode(node.toRemote()))
        XCTAssertEqual(back.thresholdOverrides?.mem, ThresholdPair(warn: 0.6, critical: 0.7))
        XCTAssertEqual(back.mutedSignals, MutedSignals([.cpu], long: true))
        XCTAssertEqual(back.customLongProc, node.customLongProc)
        XCTAssertEqual(back.ignoredProcs, ["postgres"])
    }

    func testNilOverridesAreSentAsNull() throws {
        let sent = try json(JSONEncoder().encode(sshNode().toRemote()))
        XCTAssertTrue(sent["thresholdOverrides"] is NSNull, "null clears the override on the server")
        XCTAssertNil(sent["hideProcFolders"], "a missing key keeps the stored value")
    }

    func testSetHideProcFoldersReadsTheNodeThenPuts() async throws {
        var node = sshNode(name: "cloud-host")
        node.ignoredProcs = ["postgres"]
        let payload = try JSONEncoder().encode(node.toRemote())
        server.on("GET", "/v1/nodes/") { _ in .json(200, payload) }
        server.on("PUT", "/v1/nodes/") { req in .json(200, req.body) }
        try await client.setHideProcFolders(nodeID: node.id, hide: true)
        let put = try XCTUnwrap(server.captured.last { $0.method == "PUT" })
        XCTAssertTrue(put.path.hasSuffix(node.id.uuidString))
        let sent = try json(put.body)
        XCTAssertEqual(sent["hideProcFolders"] as? Bool, true)
        XCTAssertEqual(sent["displayName"] as? String, "cloud-host")
        XCTAssertEqual(sent["ignoredProcs"] as? [String], ["postgres"])
    }

    func testAckAlertCallsAPI() async throws {
        let id = UUID(), node = UUID()
        server.on("POST", "/v1/alerts/") { _ in
            .json(200, Data(#"{"id":"\#(id)","node_id":"\#(node)","kind":"threshold_crossed","metric":"cpu","tint":"warn","ts":"2026-11-25T10:00:00.123456Z","value":0.9,"acked_by":"\#(UUID())"}"#.utf8))
        }
        let alert = try await client.ackAlert(id: id)
        let req = try XCTUnwrap(server.captured.last)
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.path, "/v1/alerts/\(id.uuidString)/ack")
        XCTAssertEqual(alert.id, id)
        XCTAssertTrue(alert.isSilenced())
    }

    func testSnoozeAlertSendsUntil() async throws {
        let id = UUID(), node = UUID()
        let until = Date(timeIntervalSince1970: 1_800_000_000)
        server.on("POST", "/v1/alerts/") { _ in
            .json(200, Data(#"{"id":"\#(id)","node_id":"\#(node)","kind":"threshold_crossed","metric":"cpu","tint":"warn","ts":"2026-11-25T10:00:00Z","value":0.9,"snoozed_until":"2027-01-15T08:00:00.5Z"}"#.utf8))
        }
        let alert = try await client.snoozeAlert(id: id, until: until)
        let req = try XCTUnwrap(server.captured.last)
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.path, "/v1/alerts/\(id.uuidString)/snooze?until=2027-01-15T08:00:00Z")
        XCTAssertNotNil(alert.snoozedUntil)
        XCTAssertNil(alert.ackedBy)
    }
}
