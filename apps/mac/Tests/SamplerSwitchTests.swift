import XCTest
@testable import Towertail

/// Records the switch calls. It can fail or wait.
@MainActor
final class FakeSwitchSetter: SamplerSwitchSetter {
    struct Call: Equatable {
        let node: UUID
        let on: Bool
    }

    var calls: [Call] = []
    var error: Error?
    /// Seconds to wait before the answer, for a running state.
    var delay: Double = 0
    /// Runs before the answer, for an order check.
    var onCall: () -> Void = {}

    func allowDiskScan(node: Node, on: Bool) async throws -> String {
        calls.append(Call(node: node.id, on: on))
        onCall()
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        if let error { throw error }
        return "restarted, pid 9"
    }
}

@MainActor
final class SamplerSwitchTests: XCTestCase {
    private let sshHost = Node(displayName: "mini", kind: .ssh, sshUser: "u", sshHost: "mini",
                               cloud: CloudLink(enrolledAt: Date()))
    private let cloudOnly = Node(displayName: "edge", kind: .cloud, cloud: CloudLink(enrolledAt: Date()))

    private func with(_ node: Node, allows: [String]?, overSSH: [String]? = nil) -> Node {
        var n = node
        n.cloud?.samplerAllows = allows
        n.cloud?.allowedOverSSH = overSSH
        return n
    }

    // MARK: Decoding and the node copy

    func testRemoteNodeDecodesSamplerAllows() throws {
        let base = """
        {"id":"\(UUID().uuidString)","displayName":"mini","kind":"ssh","tags":[],"enabled":true,\
        "iconOnWarn":true,"iconOnCritical":true,"notifyOnWarn":true,"notifyOnCritical":true,"favorite":false
        """
        let known = try JSONDecoder().decode(RemoteNode.self, from: Data((base + #","samplerAllows":["cleanup","disk_scan"]}"#).utf8))
        XCTAssertEqual(known.samplerAllows, ["cleanup", "disk_scan"])
        let none = try JSONDecoder().decode(RemoteNode.self, from: Data((base + #","samplerAllows":[]}"#).utf8))
        XCTAssertEqual(none.samplerAllows, [])
        let unknown = try JSONDecoder().decode(RemoteNode.self, from: Data((base + "}").utf8))
        XCTAssertNil(unknown.samplerAllows)
        let encoded = String(decoding: try JSONEncoder().encode(known), as: UTF8.self)
        XCTAssertFalse(encoded.contains("samplerAllows"), "a request never sends it")
    }

    func testAllowsPrefersTheServerList() {
        XCTAssertNil(with(sshHost, allows: nil).samplerAllows(.diskScan))
        XCTAssertEqual(with(sshHost, allows: nil, overSSH: ["disk_scan"]).samplerAllows(.diskScan), true)
        XCTAssertEqual(with(sshHost, allows: ["disk_scan"]).samplerAllows(.diskScan), true)
        XCTAssertEqual(with(sshHost, allows: ["cleanup"], overSSH: ["disk_scan"]).samplerAllows(.diskScan), false)
        XCTAssertNil(Node(displayName: "plain", kind: .ssh, sshUser: "u", sshHost: "h").samplerAllows(.diskScan))
    }

    func testSetAllowedOverSSH() {
        var link = CloudLink(enrolledAt: Date())
        link.allowedOverSSH = ["control"]
        link.setAllowedOverSSH(.diskScan, true)
        link.setAllowedOverSSH(.diskScan, true)
        XCTAssertEqual(link.allowedOverSSH, ["control", "disk_scan"])
        link.setAllowedOverSSH(.diskScan, false)
        XCTAssertEqual(link.allowedOverSSH, ["control"])
    }

    // MARK: Disk scan approval

    private final class Calls {
        var order: [String] = []
        var serverAllows: [[String]?] = []
        var serverError: Error?
    }

    private func access(_ node: Node, _ setter: FakeSwitchSetter, _ calls: Calls) -> DiskScanAccess {
        setter.onCall = { calls.order.append("sampler") }
        return DiskScanAccess(
            node: node, switches: setter,
            setServer: { on in
                if let error = calls.serverError { throw error }
                calls.order.append("server \(on)")
            },
            serverAllows: {
                calls.order.append("poll")
                return calls.serverAllows.isEmpty ? nil : calls.serverAllows.removeFirst()
            },
            pollInterval: .zero)
    }

    /// Server first, then the sampler over SSH, then the wait for the server.
    func testSetPerHost() async throws {
        let polled = Node(displayName: "nas", kind: .ssh, sshUser: "u", sshHost: "nas")
        let rows: [(String, Node, Bool, [String])] = [
            ("Cloud host with SSH", sshHost, true, ["server true", "sampler", "poll", "poll"]),
            ("turn off", sshHost, false, ["server false", "sampler"]),
            ("Cloud host without SSH", cloudOnly, true, ["server true"]),
            ("host that the server polls", polled, true, ["server true"]),
        ]
        for (name, node, on, order) in rows {
            let calls = Calls()
            calls.serverAllows = [["cleanup"], ["disk_scan"]]
            try await access(node, FakeSwitchSetter(), calls).set(on, node: node)
            XCTAssertEqual(calls.order, order, name)
        }
    }

    func testOffAndNeedsSSH() {
        func state(_ node: Node, allows: [String]?, server: Bool = true) -> [Bool] {
            var n = with(node, allows: allows)
            n.allowDiskScan = server
            let a = access(n, FakeSwitchSetter(), Calls())
            return [a.isOff, a.needsSSH]
        }
        XCTAssertEqual(state(sshHost, allows: nil), [true, true], "unknown sampler switch, SSH can set it")
        XCTAssertEqual(state(cloudOnly, allows: nil), [false, true])
        XCTAssertEqual(state(cloudOnly, allows: []), [true, true])
        XCTAssertEqual(state(cloudOnly, allows: ["disk_scan"]), [false, false])
        XCTAssertEqual(state(cloudOnly, allows: ["disk_scan"], server: false), [true, false])
    }

    func testOneApprovalSetsBothSwitchesTheDailyScanAndScans() async {
        for daily in [true, false] {
            let calls = Calls()
            let api = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk())
            var scans = 0
            let action = access(sshHost, FakeSwitchSetter(), calls)
                .allowAction(daily: DailyScanModel(nodeID: sshHost.id, api: api)) { scans += 1 }
            XCTAssertNotNil(action.copy.option)
            XCTAssertEqual(calls.order, [], "nothing runs before the approval")
            action.option = daily

            await action.approve()

            XCTAssertEqual(action.phase, .done)
            XCTAssertEqual(calls.order, ["server true", "sampler", "poll"])
            XCTAssertEqual(api.puts.map(\.on), daily ? [true] : [])
            XCTAssertEqual(scans, 1)
        }
    }

    func testAFailedServerSwitchDoesNothingOnTheHost() async {
        let setter = FakeSwitchSetter()
        let calls = Calls()
        calls.serverError = RemoteClient.RemoteError.forbidden("Only an org admin can change this.")
        var scans = 0
        let action = access(sshHost, setter, calls).allowAction(daily: nil) { scans += 1 }
        XCTAssertNil(action.copy.option, "no daily scan to offer")

        await action.approve()

        guard case .failed(let error) = action.phase else { return XCTFail("\(action.phase)") }
        XCTAssertEqual(error.reason, "Only an org admin can change this.")
        XCTAssertTrue(setter.calls.isEmpty)
        XCTAssertEqual(scans, 0)
    }

    func testCommandsShowOnlyInTheDetails() {
        let action = access(sshHost, FakeSwitchSetter(), Calls()).allowAction(daily: nil) {}
        XCTAssertFalse((action.copy.title + action.copy.text).contains("--"))
        XCTAssertEqual(action.copy.details, """
        Server: allow disk scans for mini
        ssh u@mini
        ~/.towertail/bin/towertail-sampler start --allow-disk-scan
        """)
        XCTAssertTrue(access(sshHost, FakeSwitchSetter(), Calls()).turnOffAction().copy.details
            .hasSuffix("start --allow-disk-scan=false"))
    }
}
