import XCTest
@testable import Towertail

/// The Alerts tab model of a Cloud host against a local HTTP server.
@available(macOS 14.0, *)
@MainActor
final class CloudAlertsModelTests: XCTestCase {
    private let token = "cloud-user-token"
    private let node = UUID()
    private let now = Date()
    private var server: LocalTestServer!
    private var client: RemoteClient!

    override func setUp() async throws {
        try await super.setUp()
        server = try LocalTestServer(token: token)
        try server.start()
        client = RemoteClient(config: .init(endpoint: server.baseURL, token: token))
    }

    override func tearDown() async throws {
        server.stop()
        try await super.tearDown()
    }

    private func serve(_ alerts: [[String: Any]]) {
        let body = CloudAlertFixtures.page(alerts)
        server.on("GET", "/v1/alerts") { _ in .json(200, body) }
    }

    private func makeModel(feed: CloudAlertFeed? = nil) -> CloudAlertsModel {
        let t = now
        return CloudAlertsModel(nodeID: node, api: client, feed: feed, webURL: URL(string: "https://app.example.com"),
                                now: { t })
    }

    private func requests(_ method: String, _ prefix: String) -> [LocalTestServer.CapturedRequest] {
        server.captured.filter { $0.method == method && $0.path.hasPrefix(prefix) }
    }

    func testLoadAsksForAllStatesOfTheHostAndCounts() async throws {
        serve(CloudAlertFixtures.sample(node: node, now: now))
        let m = makeModel()
        await m.load()

        let req = try XCTUnwrap(requests("GET", "/v1/alerts").first)
        let q = try XCTUnwrap(URLComponents(string: req.path)?.queryItems)
        XCTAssertEqual(q.first { $0.name == "state" }?.value, "all")
        XCTAssertEqual(q.first { $0.name == "host" }?.value, node.uuidString.lowercased())
        XCTAssertNotNil(q.first { $0.name == "from" })
        XCTAssertNotNil(q.first { $0.name == "to" })

        XCTAssertEqual(m.counts, CloudAlertCounts(open: 5, action: 3, resolved: 1, all: 6))
        XCTAssertEqual(m.visible.count, 5)
        XCTAssertEqual(m.visible.first?.title(now: now), "Disk at 95%")
        XCTAssertEqual(m.visible.map { $0.state(at: now) }, [.open, .open, .open, .acked, .snoozed])
        m.filter = .action
        XCTAssertEqual(m.visible.count, 3)
        m.filter = .resolved
        XCTAssertEqual(m.visible.map { $0.state(at: now) }, [.resolved])
    }

    func testAckCallsTheAckRoute() async throws {
        let id = UUID()
        serve([CloudAlertFixtures.alert(id: id, node: node, metric: "cpu", tint: "critical", value: 0.97, start: now - 600)])
        var acked = CloudAlertFixtures.alert(id: id, node: node, metric: "cpu", tint: "critical", value: 0.97, start: now - 600,
                                             ackedAt: now)
        acked["start"] = nil
        let reply = CloudAlertFixtures.data(acked)
        server.on("POST", "/v1/alerts/\(id.uuidString)/ack") { _ in .json(200, reply) }
        let m = makeModel()
        await m.load()
        await m.ack([id])

        XCTAssertEqual(requests("POST", "/v1/alerts/\(id.uuidString)/ack").count, 1)
        XCTAssertEqual(m.alerts.first?.state(at: now), .acked)
        XCTAssertNotNil(m.alerts.first?.start, "the page fields stay")
        XCTAssertEqual(m.counts.action, 0)
        XCTAssertNil(m.error)
    }

    func testSnoozeSendsUntilAndEndSnoozeDeletes() async throws {
        let id = UUID()
        serve([CloudAlertFixtures.alert(id: id, node: node, metric: "mem", tint: "warn", value: 0.9, start: now - 600)])
        let snoozed = CloudAlertFixtures.data(CloudAlertFixtures.alert(
            id: id, node: node, metric: "mem", tint: "warn", value: 0.9, start: now - 600, snoozedUntil: now + 3_600))
        server.on("POST", "/v1/alerts/\(id.uuidString)/snooze") { _ in .json(200, snoozed) }
        let open = CloudAlertFixtures.data(CloudAlertFixtures.alert(
            id: id, node: node, metric: "mem", tint: "warn", value: 0.9, start: now - 600))
        server.on("DELETE", "/v1/alerts/\(id.uuidString)/snooze") { _ in .json(200, open) }
        let m = makeModel()
        await m.load()

        await m.snooze([id], for: 3_600)
        let req = try XCTUnwrap(requests("POST", "/v1/alerts/\(id.uuidString)/snooze").first)
        let until = try XCTUnwrap(URLComponents(string: req.path)?.queryItems?.first { $0.name == "until" }?.value)
        let at = try XCTUnwrap(SampleCodec.parseRFC3339UTC(until))
        XCTAssertEqual(at.timeIntervalSince(now), 3_600, accuracy: 1)
        XCTAssertEqual(m.alerts.first?.state(at: now), .snoozed)

        await m.endSnooze([id])
        XCTAssertEqual(requests("DELETE", "/v1/alerts/\(id.uuidString)/snooze").count, 1)
        XCTAssertEqual(m.alerts.first?.state(at: now), .open)
    }

    func testManyIdsUseTheBulkRoute() async throws {
        let ids = [UUID(), UUID()]
        serve(ids.map { CloudAlertFixtures.alert(id: $0, node: node, metric: "cpu", tint: "warn", value: 0.9, start: now - 60) })
        let results = ids.map { id -> [String: Any] in
            ["id": id.uuidString.lowercased(),
             "alert": CloudAlertFixtures.alert(id: id, node: node, metric: "cpu", tint: "warn", value: 0.9, start: now - 60,
                                               ackedAt: now)]
        }
        let reply = CloudAlertFixtures.data(["results": results])
        server.on("POST", "/v1/alerts/bulk") { _ in .json(200, reply) }
        let m = makeModel()
        await m.load()
        m.toggleAll()
        XCTAssertEqual(m.selected, Set(ids))

        await m.ack(Array(m.selected))
        let req = try XCTUnwrap(requests("POST", "/v1/alerts/bulk").first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: req.body) as? [String: Any])
        XCTAssertEqual(body["action"] as? String, "ack")
        XCTAssertEqual(Set((body["ids"] as? [String] ?? []).compactMap(UUID.init(uuidString:))), Set(ids))
        XCTAssertTrue(m.selected.isEmpty)
        XCTAssertEqual(m.counts.action, 0)
    }

    func testViewerGetsTheRoleError() async throws {
        let id = UUID()
        serve([CloudAlertFixtures.alert(id: id, node: node, metric: "cpu", tint: "warn", value: 0.9, start: now - 60)])
        server.on("POST", "/v1/alerts/\(id.uuidString)/ack") { _ in
            .json(403, Data(#"{"error":{"code":"forbidden","message":"role member needed"}}"#.utf8))
        }
        let m = makeModel()
        await m.load()
        await m.ack([id])
        XCTAssertEqual(m.error, CloudAlertError.forbidden.errorDescription)
        XCTAssertEqual(m.alerts.first?.state(at: now), .open)
    }

    func testStreamUpdateChangesTheRowAndAnEventLoadsAgain() async throws {
        let id = UUID()
        serve([CloudAlertFixtures.alert(id: id, node: node, metric: "cpu", tint: "critical", value: 0.97, start: now - 60)])
        let feed = CloudAlertFeed()
        let m = makeModel(feed: feed)
        await m.load()
        let watch = Task { await m.watch() }
        defer { watch.cancel() }
        try await Task.sleep(for: .milliseconds(50))

        feed.publish(.updated(try CloudAlertFixtures.remoteAlert(id: id, node: node, acked: true)), node: node)
        try await waitFor { m.alerts.first?.state(at: self.now) == .acked }

        let second = UUID()
        serve([
            CloudAlertFixtures.alert(id: id, node: node, metric: "cpu", tint: "critical", value: 0.97, start: now - 60,
                                     ackedAt: now),
            CloudAlertFixtures.alert(id: second, node: node, metric: "mem", tint: "warn", value: 0.9, start: now),
        ])
        let event = StreamEvent(nodeId: node, metric: "mem", tint: "warn", kind: "threshold_crossed", alertId: second,
                                notify: nil, title: nil, text: nil)
        feed.publish(.event(event), node: node)
        try await waitFor { m.alerts.count == 2 }
        XCTAssertEqual(m.counts.action, 1)
        XCTAssertEqual(requests("GET", "/v1/alerts").count, 2)
    }

    func testDetailLoadsTheAlertAndTheWebLink() async throws {
        let id = UUID()
        serve([CloudAlertFixtures.alert(id: id, node: node, metric: "cpu", tint: "critical", value: 0.97, start: now - 600)])
        let detail = CloudAlertFixtures.data([
            "alert": CloudAlertFixtures.alert(id: id, node: node, metric: "cpu", tint: "critical", value: 0.97, start: now - 600),
            "timeline": [["ts": CloudAlertFixtures.stamp(now - 600), "kind": "opened", "tint": "critical"]],
        ])
        server.on("GET", "/v1/alerts/\(id.uuidString)") { _ in .json(200, detail) }
        server.on("GET", "/v1/nodes/\(node.uuidString)/history") { _ in
            .json(200, CloudAlertFixtures.data([
                "node_id": self.node.uuidString, "from": CloudAlertFixtures.stamp(self.now - 1_500),
                "to": CloudAlertFixtures.stamp(self.now), "resolution": "raw",
                "series": ["cpu": [["ts": CloudAlertFixtures.stamp(self.now - 300), "value": 90],
                                   ["ts": CloudAlertFixtures.stamp(self.now - 60), "value": 97]]],
            ]))
        }
        let m = makeModel()
        await m.load()
        await m.toggleDetail(id)

        XCTAssertEqual(m.expanded, id)
        XCTAssertEqual(m.details[id]?.timeline?.map(\.kind), ["opened"])
        XCTAssertEqual(m.series[id]?.map(\.v), [90, 97])
        let url = try XCTUnwrap(m.webURL(for: try XCTUnwrap(m.alerts.first)))
        XCTAssertEqual(url.path, "/alerts")
        XCTAssertTrue(url.query?.contains("open=\(id.uuidString.lowercased())") == true)
        XCTAssertTrue(url.query?.contains("host=\(node.uuidString.lowercased())") == true)
    }
}
