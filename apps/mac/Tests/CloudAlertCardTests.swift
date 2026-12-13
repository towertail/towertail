import XCTest
@testable import Towertail

/// The card state of a Cloud host follows the open cloud alerts.
@available(macOS 14.0, *)
@MainActor
final class CloudAlertCardTests: XCTestCase {
    private let now = Date()

    private func alerts(_ objects: [[String: Any]]) throws -> [CloudAlert] {
        try CloudAlertFixtures.decode(objects)
    }

    func testWorstOpenAlertTintsAndSilencedAlertsDoNot() throws {
        let node = UUID()
        let vm = ServerViewModel(id: node, hostname: "mini", dnsName: "mini", osArch: "linux", state: .online)
        let warn = CloudAlertFixtures.alert(node: node, metric: "cpu", tint: "warn", value: 0.9, start: now - 60)
        let crit = CloudAlertFixtures.alert(node: node, metric: "disk", tint: "critical", value: 0.95, start: now - 60)

        vm.applyCloudAlerts(try alerts([warn, crit]), now: now)
        XCTAssertEqual(vm.state, .critical)
        XCTAssertEqual(vm.alertLevel, .critical)
        XCTAssertEqual(vm.activeCloudAlerts(now: now).first?.group, .disk)

        let acked = CloudAlertFixtures.alert(node: node, metric: "disk", tint: "critical", value: 0.95, start: now - 60,
                                             ackedAt: now)
        vm.applyCloudAlerts(try alerts([warn, acked]), now: now)
        XCTAssertEqual(vm.state, .warn)
        XCTAssertEqual(vm.alertLevel, .warn)

        let snoozed = CloudAlertFixtures.alert(node: node, metric: "cpu", tint: "warn", value: 0.9, start: now - 60,
                                               snoozedUntil: now + 600)
        vm.applyCloudAlerts(try alerts([snoozed, acked]), now: now)
        XCTAssertEqual(vm.state, .online)
        XCTAssertEqual(vm.alertLevel, .nominal)
        XCTAssertTrue(vm.activeCloudAlerts(now: now).isEmpty)

        // The snooze ends: the alert tints again.
        vm.applyCloudAlerts(try alerts([snoozed, acked]), now: now + 601)
        XCTAssertEqual(vm.state, .warn)
    }

    func testLongRunningAlertTintsAndReachabilityDoesNot() throws {
        let node = UUID()
        let vm = ServerViewModel(id: node, hostname: "mini", dnsName: "mini", osArch: "linux", state: .online)
        let long = CloudAlertFixtures.alert(node: node, kind: "long_process", metric: "proc/ffmpeg", tint: "warn",
                                            value: 250, start: now - 3_600, proc: ["name": "ffmpeg", "pid": 9])
        let gone = CloudAlertFixtures.alert(node: node, kind: "reachability_changed", metric: "reachability",
                                            tint: "critical", value: 300, start: now - 60)
        vm.applyCloudAlerts(try alerts([long, gone]), now: now)
        XCTAssertEqual(vm.alertLevel, .warn)
        XCTAssertEqual(vm.activeCloudAlerts(now: now).map { $0.title(now: now) }, ["Long-running ffmpeg"])
    }

    func testNoCloudAlertsKeepsTheLocalCheck() {
        let vm = ServerViewModel(hostname: "ssh", dnsName: "ssh", osArch: "linux", state: .online)
        vm.applyCloudAlerts([], now: now)
        XCTAssertEqual(vm.alertLevel, .nominal)
        vm.applyCloudAlerts(nil)
        XCTAssertNil(vm.cloudTint)
        XCTAssertNil(vm.cloudAlerts)
    }

    // MARK: Feed

    private let token = "cloud-user-token"

    /// The feed reads the open list, then follows `alert_updated` and `event` frames.
    func testCardFollowsTheFeed() async throws {
        let server = try LocalTestServer(token: token)
        try server.start()
        defer { server.stop() }
        let servers = ServerStore()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tt-cardalerts-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let nodes = NodeStore(nodes: [], url: url)
        let cloudNode = Node(displayName: "web", kind: .ssh, sshUser: "u", sshHost: "h", cloud: CloudLink(enrolledAt: Date()))
        let sshNode = Node(displayName: "nuc", kind: .ssh, sshUser: "u", sshHost: "n")
        for n in [cloudNode, sshNode] {
            nodes.add(n)
            servers.register(ServerViewModel(id: n.id, hostname: n.displayName, dnsName: "x", osArch: "linux", state: .online))
        }
        let nodesBody = (try? JSONEncoder().encode([cloudNode.toRemote(global: .defaults)])) ?? Data()
        server.on("GET", "/v1/nodes") { _ in .json(200, nodesBody) }
        let alertID = UUID()
        let open = CloudAlertFixtures.data(["alerts": [
            CloudAlertFixtures.alert(id: alertID, node: cloudNode.id, metric: "cpu", tint: "critical", value: 0.97, start: now - 60),
            CloudAlertFixtures.alert(node: sshNode.id, metric: "cpu", tint: "critical", value: 0.97, start: now - 60),
        ]])
        server.on("GET", "/v1/alerts") { _ in .json(200, open) }

        let client = RemoteClient(config: .init(endpoint: server.baseURL, token: token))
        let feed = CloudFeed(client: client, servers: servers, nodes: nodes,
                             released: ReleasedHosts(defaults: UserDefaults(suiteName: "tt-cardalerts-\(UUID().uuidString)")!))
        let alertFeed = CloudAlertFeed()
        feed.alertFeed = alertFeed
        let signals = alertFeed.subscribe(nodeID: cloudNode.id)
        feed.start()
        defer { feed.stop() }
        let vm = try XCTUnwrap(servers.serverVMs.first { $0.id == cloudNode.id })
        let sshVM = try XCTUnwrap(servers.serverVMs.first { $0.id == sshNode.id })
        try await waitFor { server.hasWebSocketClient }
        // The test server does not answer a ping, so a frame starts the connection.
        server.sendToAllWebSockets(text: "{\"type\":\"hello\"}")
        try await waitFor { vm.alertLevel == .critical }
        XCTAssertEqual(vm.state, .critical)
        XCTAssertEqual(servers.aggregateState, .critical)
        XCTAssertNil(sshVM.cloudAlerts, "an SSH-only host keeps the local check")
        XCTAssertEqual(sshVM.alertLevel, .nominal)

        // An ack in the cloud takes the tint away and reaches the Alerts tab.
        let ackedList = CloudAlertFixtures.data(["alerts": [
            CloudAlertFixtures.alert(id: alertID, node: cloudNode.id, metric: "cpu", tint: "critical", value: 0.97,
                                     start: now - 60, ackedAt: now),
        ]])
        server.on("GET", "/v1/alerts") { _ in .json(200, ackedList) }
        server.sendToAllWebSockets(text: String(decoding: CloudAlertFixtures.data([
            "type": "alert_updated", "nodeId": cloudNode.id.uuidString,
            "alert": ["id": alertID.uuidString, "node_id": cloudNode.id.uuidString, "kind": "threshold_crossed",
                      "metric": "cpu", "tint": "critical", "ts": CloudAlertFixtures.stamp(now), "value": 0.97,
                      "acked_by": UUID().uuidString],
        ]), as: UTF8.self))
        try await waitFor { vm.alertLevel == .nominal }
        XCTAssertEqual(vm.state, .online)
        var it = signals.makeAsyncIterator()
        guard case .updated(let u)? = await it.next() else { return XCTFail("no alert_updated signal") }
        XCTAssertEqual(u.id, alertID)

        // A new warn alert opens.
        let memID = UUID()
        server.sendToAllWebSockets(text: String(decoding: CloudAlertFixtures.data([
            "type": "event",
            "event": ["id": UUID().uuidString, "alertId": memID.uuidString, "ts": CloudAlertFixtures.stamp(now),
                      "kind": "threshold_crossed", "nodeId": cloudNode.id.uuidString, "metric": "mem", "tint": "warn"],
        ]), as: UTF8.self))
        try await waitFor { vm.alertLevel == .warn }
        XCTAssertEqual(vm.state, .warn)

        // It closes.
        server.sendToAllWebSockets(text: String(decoding: CloudAlertFixtures.data([
            "type": "event",
            "event": ["id": UUID().uuidString, "alertId": memID.uuidString, "ts": CloudAlertFixtures.stamp(now),
                      "kind": "threshold_crossed", "nodeId": cloudNode.id.uuidString, "metric": "mem", "tint": "ok"],
        ]), as: UTF8.self))
        try await waitFor { vm.alertLevel == .nominal }

        feed.stop()
        XCTAssertNil(vm.cloudAlerts, "a sign-out gives the host back to the local check")
    }
}
