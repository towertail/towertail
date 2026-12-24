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
    /// Seconds to wait before the answer, for a busy state.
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

    // MARK: Disk scan opt-in

    func testAllowSetsTheServerThenTheSampler() async throws {
        let setter = FakeSwitchSetter()
        var order: [String] = []
        setter.onCall = { order.append("ssh") }
        let flow = ScanAllowFlow(node: sshHost, switches: setter) { on in order.append("server \(on)") }
        XCTAssertTrue(flow.viaSSH)
        try await flow.allow()
        XCTAssertEqual(order, ["server true", "ssh"])
        XCTAssertEqual(setter.calls, [.init(node: sshHost.id, on: true)])
        XCTAssertNil(flow.error)
        XCTAssertFalse(flow.busy)
    }

    func testAllowOnHostSkipsTheServer() async throws {
        let setter = FakeSwitchSetter()
        var server = 0
        let flow = ScanAllowFlow(node: sshHost, switches: setter) { _ in server += 1 }
        try await flow.allowOnHost()
        XCTAssertEqual(server, 0)
        XCTAssertEqual(setter.calls.count, 1)
    }

    func testSSHErrorIsClear() async {
        let setter = FakeSwitchSetter()
        setter.error = LifecycleError.startFailed("config not writable")
        let flow = ScanAllowFlow(node: sshHost, switches: setter) { _ in }
        do {
            try await flow.allow()
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(flow.error, "The server switch is on. Towertail could not turn on --allow-disk-scan on mini over SSH: The sampler did not start: config not writable")
        XCTAssertFalse(flow.busy)
    }

    func testServerErrorStopsBeforeSSH() async {
        let setter = FakeSwitchSetter()
        let flow = ScanAllowFlow(node: sshHost, switches: setter) { _ in
            throw RemoteClient.RemoteError.forbidden("Only an org admin can change this.")
        }
        do {
            try await flow.allow()
            XCTFail("expected an error")
        } catch {}
        XCTAssertEqual(flow.error, "Only an org admin can change this.")
        XCTAssertTrue(setter.calls.isEmpty)
    }

    func testDisallowTurnsOffBoth() async throws {
        let setter = FakeSwitchSetter()
        var server: [Bool] = []
        let flow = ScanAllowFlow(node: sshHost, switches: setter) { server.append($0) }
        try await flow.disallow()
        XCTAssertEqual(server, [false])
        XCTAssertEqual(setter.calls, [.init(node: sshHost.id, on: false)])
    }

    func testCloudOnlyHostSetsOnlyTheServer() async throws {
        let setter = FakeSwitchSetter()
        var server = 0
        let flow = ScanAllowFlow(node: cloudOnly, switches: setter) { _ in server += 1 }
        XCTAssertFalse(flow.viaSSH)
        try await flow.allow()
        XCTAssertEqual(server, 1)
        XCTAssertTrue(setter.calls.isEmpty)
        XCTAssertFalse(ScanAllowFlow(node: sshHost, switches: nil) { _ in }.viaSSH, "no installer: no SSH")
    }

    func testStepTwoOnlyForHostsWithoutSSH() {
        let ssh = ScanOptInPanel(nodeAllows: true, host: "mini", message: nil,
                                 flow: ScanAllowFlow(node: sshHost, switches: FakeSwitchSetter()) { _ in }, onScan: {})
        XCTAssertFalse(ssh.showsHostStep)
        let edge = ScanOptInPanel(nodeAllows: true, host: "edge", message: nil,
                                  flow: ScanAllowFlow(node: cloudOnly, switches: FakeSwitchSetter()) { _ in }, onScan: {})
        XCTAssertTrue(edge.showsHostStep)
        XCTAssertEqual(ScanOptInPanel.hostCommand, "towertail-sampler start --allow-disk-scan")
    }

    func testFirstStepNeedsTheSamplerForSSHHosts() {
        let flow = ScanAllowFlow(node: sshHost, switches: FakeSwitchSetter()) { _ in }
        func panel(_ host: Bool?, off: Bool = false) -> ScanOptInPanel {
            ScanOptInPanel(nodeAllows: true, hostAllows: host, samplerOff: off, host: "mini", message: nil, flow: flow, onScan: {})
        }
        XCTAssertFalse(panel(nil).firstDone, "unknown and not set over SSH")
        XCTAssertFalse(panel(false).firstDone)
        XCTAssertTrue(panel(true).firstDone)
        XCTAssertFalse(panel(true, off: true).firstDone, "the server refused the scan")
    }
}
