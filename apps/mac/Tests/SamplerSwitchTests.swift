import XCTest
@testable import Towertail

/// Records the switch calls. It can fail or wait.
@MainActor
final class FakeSwitchSetter: SamplerSwitchSetter {
    struct Call: Equatable {
        let node: UUID
        let diskScan: Bool?
        let control: Bool?
    }

    var calls: [Call] = []
    var error: Error?
    /// Seconds to wait before the answer, for a busy state.
    var delay: Double = 0
    /// Runs before the answer, for an order check.
    var onCall: () -> Void = {}

    func allow(node: Node, diskScan: Bool?, control: Bool?) async throws -> String {
        calls.append(Call(node: node.id, diskScan: diskScan, control: control))
        onCall()
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        if let error { throw error }
        return "restarted, pid 9"
    }
}

@MainActor
private final class FakeKillAPI: CloudKillAPI {
    var pids: [Int32] = []
    var errors: [Error] = []

    func killProcess(nodeID: UUID, pid: Int32, start: Date?, tree: Bool, graceS: Int) async throws {
        pids.append(pid)
        if !errors.isEmpty { throw errors.removeFirst() }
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
        let known = try JSONDecoder().decode(RemoteNode.self, from: Data((base + #","samplerAllows":["control","disk_scan"]}"#).utf8))
        XCTAssertEqual(known.samplerAllows, ["control", "disk_scan"])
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
        XCTAssertNil(Node(displayName: "plain", kind: .ssh, sshUser: "u", sshHost: "h").samplerAllows(.control))
    }

    func testSetAllowedOverSSH() {
        var link = CloudLink(enrolledAt: Date())
        link.setAllowedOverSSH(.diskScan, true)
        link.setAllowedOverSSH(.control, true)
        link.setAllowedOverSSH(.diskScan, true)
        XCTAssertEqual(link.allowedOverSSH, ["control", "disk_scan"])
        link.setAllowedOverSSH(.diskScan, false)
        link.setAllowedOverSSH(.control, false)
        XCTAssertNil(link.allowedOverSSH)
    }

    func testShortCommands() {
        XCTAssertEqual(SamplerSwitch.diskScan.command, "towertail-sampler start --allow-disk-scan")
        XCTAssertEqual(SamplerSwitch.control.command, "towertail-sampler start --allow-control")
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
        XCTAssertEqual(setter.calls, [.init(node: sshHost.id, diskScan: true, control: nil)])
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
        XCTAssertEqual(setter.calls, [.init(node: sshHost.id, diskScan: false, control: nil)])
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

    // MARK: Kill

    func testKillAsksOnceThenRunsSSHThenSends() async {
        let setter = FakeSwitchSetter()
        let api = FakeKillAPI()
        let flow = KillFlowModel()
        let t = KillTarget(pid: 42, name: "yes")
        XCTAssertTrue(KillFlowModel.mustAsk(sshHost, switches: setter))

        await flow.run(t, node: sshHost, cloud: api, switches: setter)
        XCTAssertEqual(flow.ask, t)
        XCTAssertTrue(api.pids.isEmpty)

        var order: [String] = []
        setter.onCall = { order.append("ssh \(api.pids.count)") }
        await flow.allowAndRun(t, node: sshHost, cloud: api, switches: setter)
        XCTAssertNil(flow.ask)
        XCTAssertEqual(setter.calls, [.init(node: sshHost.id, diskScan: nil, control: true)])
        XCTAssertEqual(order, ["ssh 0"])
        XCTAssertEqual(api.pids, [42])
        XCTAssertEqual(flow.result, .sent(pid: 42, name: "yes"))

        // The installer notes the switch on the node, so the next kill does not ask.
        let after = with(sshHost, allows: nil, overSSH: ["control"])
        XCTAssertFalse(KillFlowModel.mustAsk(after, switches: setter))
        flow.result = nil
        await flow.run(KillTarget(pid: 43, name: "no"), node: after, cloud: api, switches: setter)
        XCTAssertNil(flow.ask)
        XCTAssertEqual(api.pids, [42, 43])
        XCTAssertEqual(setter.calls.count, 1)
    }

    func testKillDoesNotAskWhenTheSamplerAllows() async {
        let setter = FakeSwitchSetter()
        let api = FakeKillAPI()
        let flow = KillFlowModel()
        await flow.run(KillTarget(pid: 42, name: "x"), node: with(sshHost, allows: ["control"]), cloud: api, switches: setter)
        XCTAssertNil(flow.ask)
        XCTAssertEqual(api.pids, [42])
        XCTAssertTrue(setter.calls.isEmpty)
    }

    func testServerRefusalAsksThenFailsAfterOneTry() async {
        let setter = FakeSwitchSetter()
        let api = FakeKillAPI()
        api.errors = [AgentClientError.controlOff, AgentClientError.controlOff]
        let flow = KillFlowModel()
        let node = with(sshHost, allows: nil, overSSH: ["control"])
        let t = KillTarget(pid: 42, name: "x")
        await flow.run(t, node: node, cloud: api, switches: setter)
        XCTAssertEqual(flow.ask, t, "409 sampler_control_off asks")
        await flow.allowAndRun(t, node: node, cloud: api, switches: setter)
        XCTAssertNil(flow.ask)
        XCTAssertEqual(flow.result, .failure(message: KillFlowModel.controlOffMessage("mini")))
        XCTAssertEqual(api.pids, [42, 42])
    }

    func testSSHErrorDoesNotSend() async {
        let setter = FakeSwitchSetter()
        setter.error = LifecycleError.samplerTooOld("1.13.0")
        let api = FakeKillAPI()
        let flow = KillFlowModel()
        await flow.allowAndRun(KillTarget(pid: 42, name: "x"), node: sshHost, cloud: api, switches: setter)
        XCTAssertTrue(api.pids.isEmpty)
        guard case .failure(let message) = flow.result else { return XCTFail("expected a failure") }
        XCTAssertTrue(message.hasPrefix("Towertail could not turn on --allow-control on mini over SSH:"), message)
    }

    func testCloudOnlyHostShowsTheCommand() async {
        let api = FakeKillAPI()
        let flow = KillFlowModel()
        await flow.run(KillTarget(pid: 42, name: "x"), node: with(cloudOnly, allows: ["disk_scan"]), cloud: api,
                       switches: FakeSwitchSetter())
        XCTAssertNil(flow.ask)
        XCTAssertTrue(api.pids.isEmpty, "a known refusal sends nothing")
        XCTAssertEqual(flow.result, .failure(message: KillFlowModel.controlOffMessage("edge")))
        XCTAssertTrue(KillFlowModel.controlOffMessage("edge").hasSuffix("towertail-sampler start --allow-control"))

        // Unknown: the server decides.
        flow.result = nil
        api.errors = [AgentClientError.controlOff]
        await flow.run(KillTarget(pid: 43, name: "x"), node: cloudOnly, cloud: api, switches: nil)
        XCTAssertEqual(api.pids, [43])
        XCTAssertEqual(flow.result, .failure(message: KillFlowModel.controlOffMessage("edge")))
    }

    func testAskTexts() {
        XCTAssertEqual(KillFlowModel.askTitle("mini"), "Let Towertail stop processes on mini?")
        XCTAssertEqual(KillFlowModel.askMessage("mini"), "This turns on --allow-control in the sampler of mini.")
    }
}
