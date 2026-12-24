import XCTest
@testable import Towertail

@MainActor
final class HostActionTests: XCTestCase {
    private let ssh = Node(displayName: "mpc", kind: .ssh, sshUser: "larco", sshHost: "mpc")
    private let cloud = Node(displayName: "build-7", kind: .cloud, cloud: CloudLink(enrolledAt: Date()))

    private let copy = HostActionCopy(title: "Allow?", text: "Text", approve: "Allow", details: "cmd",
                                      running: "Running", done: "Done", failed: "Could not do it")

    private final class Runs {
        var nodes: [Node] = []
        var errors: [Error] = []
    }

    private func model(_ node: Node, needsSSH: Bool = true, _ runs: Runs) -> HostActionModel {
        HostActionModel(node: node, copy: copy, needsSSH: needsSSH) { action in
            runs.nodes.append(action.node)
            if !runs.errors.isEmpty { throw runs.errors.removeFirst() }
        }
    }

    func testApproveRunsAndEndsDone() async {
        let runs = Runs()
        let model = model(ssh, runs)
        XCTAssertEqual(model.phase, .ask)
        XCTAssertTrue(runs.nodes.isEmpty, "nothing runs before the approval")

        await model.approve()

        XCTAssertEqual(model.phase, .done)
        XCTAssertEqual(runs.nodes, [ssh])
    }

    func testFailureShowsTheReasonAndRetryRuns() async {
        let runs = Runs()
        runs.errors = [RemoteCommandFailed(exitCode: 1, stderr: "sampler.json: permission denied")]
        let model = model(ssh, runs)

        await model.approve()
        XCTAssertEqual(model.phase, .failed(HostActionError(
            reason: "The sampler on mpc belongs to root, and Towertail connects as larco. Connect as root to change it.",
            fix: .changeSSHUser, output: "sampler.json: permission denied")))

        await model.approve()
        XCTAssertEqual(model.phase, .done)
        XCTAssertEqual(runs.nodes.count, 2)
    }

    func testNoSSHContinuesAfterConnect() async {
        let runs = Runs()
        let model = model(cloud, runs)

        await model.approve()
        XCTAssertEqual(model.phase, .connect)
        XCTAssertTrue(runs.nodes.isEmpty)

        var connected = cloud
        connected.kind = .ssh
        connected.sshUser = "u"
        connected.sshHost = "build-7"
        await model.connected(connected)

        XCTAssertEqual(model.phase, .done)
        XCTAssertEqual(runs.nodes, [connected])
    }

    func testActionWithoutSSHRunsAtOnce() async {
        let runs = Runs()
        let model = model(cloud, needsSSH: false, runs)
        await model.approve()
        XCTAssertEqual(model.phase, .done)
    }

    func testUpdateRunsFirstThenTheActionAgain() async {
        let runs = Runs()
        runs.errors = [AgentClientError.samplerTooOld]
        let model = model(ssh, runs)
        await model.approve()
        guard case .failed(let error) = model.phase else { return XCTFail("\(model.phase)") }
        XCTAssertEqual(error.fix, .updateSampler)

        var actionsBeforeUpdate = 0
        await model.approve(updating: { _ in actionsBeforeUpdate = runs.nodes.count })

        XCTAssertEqual(actionsBeforeUpdate, 1)
        XCTAssertEqual(runs.nodes.count, 2)
        XCTAssertEqual(model.phase, .done)
    }

    func testUpdateSamplerCardActionStopsWhenTheUpdateFails() async {
        var repeats = 0
        var fails = true
        let model = HostActionModel.updateSampler(
            node: ssh,
            update: { _ in if fails { throw RemoteCommandFailed(exitCode: 1, stderr: "no space") } },
            then: { repeats += 1 })

        await model.approve()
        XCTAssertEqual(repeats, 0)

        fails = false
        await model.approve()
        XCTAssertEqual(repeats, 1)
        XCTAssertEqual(model.phase, .done)
    }

    func testEachErrorGivesItsFix() {
        var password = ssh
        password.authMethod = .password
        var root = ssh
        root.sshUser = "root"
        let cases: [(String, Error, Node, HostActionFix)] = [
            ("key rejected", SSHConnectionFactory.NoCredential(reason: "all SSH keys rejected"), ssh, .setUpKey),
            ("password rejected", SSHConnectionFactory.NoCredential(reason: "password rejected"), password, .usePassword),
            ("host key", SSHConnectionFactory.HostKeyRejected(host: "mpc"), ssh, .retry),
            ("other user", RemoteCommandFailed(exitCode: 1, stderr: "pid 7: operation not permitted"), ssh, .changeSSHUser),
            ("root has no other user", RemoteCommandFailed(exitCode: 1, stderr: "permission denied"), root, .retry),
            ("unknown command", RemoteCommandFailed(exitCode: 2, stderr: "No help topic for 'cleanup set'"), ssh, .updateSampler),
            ("unknown flag", LifecycleError.startFailed("flag provided but not defined: -stop"), ssh, .updateSampler),
            ("old agents command", AgentClientError.samplerTooOld, ssh, .updateSampler),
            ("app is too old", LifecycleError.samplerTooOld("1.0"), ssh, .retry),
            ("network", NSError(domain: "NIO", code: 1), ssh, .retry),
            ("known", HostActionError(reason: "r", fix: .connect), ssh, .connect),
        ]
        for (name, error, node, fix) in cases {
            let got = HostActionError(error, node: node)
            XCTAssertEqual(got.fix, fix, name)
            XCTAssertFalse(got.reason.isEmpty, name)
        }
    }
}
