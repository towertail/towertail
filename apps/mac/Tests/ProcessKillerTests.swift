import XCTest
@testable import Towertail

@MainActor
final class ProcessKillerTests: XCTestCase {
    private let start = SampleCodec.parseRFC3339UTC("2026-12-01T14:40:08.000Z")!
    private let ssh = Node(displayName: "db", kind: .ssh, sshUser: "ops", sshHost: "db", sshPort: 2222)
    private let linked = Node(
        displayName: "web", kind: .ssh, sshUser: "ops", sshHost: "web", cloud: CloudLink(enrolledAt: Date())
    )
    private let cloudOnly = Node(displayName: "c", kind: .cloud)

    private func runner(_ session: FakeSamplerSession) -> SSHSamplerCommandRunner {
        SSHSamplerCommandRunner(connect: { _ in session })
    }

    private func failure(_ outcome: ProcessKiller.Outcome) -> HostActionError? {
        if case .failure(let error) = outcome { return error }
        return nil
    }

    func testSSHAndCloudHostsKillWithTheSamplerOverSSH() async {
        for node in [ssh, linked] {
            let session = FakeSamplerSession()
            session.reply("'kill'", #"{"pid":42,"termed":[],"killed":[42],"gone":[]}"#)
            let outcome = await ProcessKiller.kill(pid: 42, start: start, node: node, runner: runner(session))
            XCTAssertEqual(outcome, .success)
            XCTAssertEqual(session.commands, [
                "~/.towertail/bin/towertail-sampler 'kill' '--pid' '42' '--start' '2026-12-01T14:40:08.000Z' '--grace' '0'",
            ])
        }
    }

    func testNothingIsSentWithoutAStartTimeOrAConnection() async {
        let session = FakeSamplerSession()
        let noStart = await ProcessKiller.kill(pid: 42, start: nil, node: ssh, runner: runner(session))
        XCTAssertEqual(failure(noStart)?.reason, "Load the list again.")
        let noSSH = await ProcessKiller.kill(pid: 42, start: start, node: cloudOnly, runner: runner(session))
        XCTAssertEqual(failure(noSSH)?.fix, .connect)
        XCTAssertTrue(session.commands.isEmpty)
    }

    func testTheSamplerRefusalIsTheReason() async {
        let session = FakeSamplerSession()
        session.fail("'kill'", RemoteCommandFailed(
            exitCode: 1, stderr: "kill: pid 42: operation not permitted",
            stdout: Data(#"{"pid":42,"error":"pid 42: operation not permitted"}"#.utf8)))
        let outcome = await ProcessKiller.kill(pid: 42, start: start, node: ssh, runner: runner(session))
        XCTAssertEqual(failure(outcome)?.fix, .changeSSHUser)
    }

    func testPreviewForEachNodeKind() {
        let command = "~/.towertail/bin/towertail-sampler kill --pid 42 --start 2026-12-01T14:40:08.000Z --grace 0"
        XCTAssertEqual(ProcessKiller.preview(pid: 42, start: start, node: .localMac()), "kill -9 42")
        XCTAssertEqual(ProcessKiller.preview(pid: 42, start: start, node: ssh), "ssh -p 2222 ops@db\n\(command)")
        XCTAssertEqual(ProcessKiller.preview(pid: 42, start: start, node: linked), "ssh ops@web\n\(command)")
        XCTAssertEqual(ProcessKiller.preview(pid: 42, start: start, node: cloudOnly), command)
    }

    func testLocalKillOfMissingPidReportsExit() async {
        let outcome = await ProcessKiller.kill(pid: 99999, start: nil, node: .localMac())
        XCTAssertTrue(failure(outcome)?.reason.hasPrefix("kill exited 1") == true)
    }

    func testStopQuestionOfACloudHostConnectsFirst() async {
        let action = HostActionModel.stop(KillTarget(pid: 42, name: "node", start: start), node: cloudOnly)
        XCTAssertEqual(action.copy.title, "Stop node on c?")
        await action.approve()
        XCTAssertEqual(action.phase, .connect)
    }

    func testStopTreeCallsClient() async {
        let client = FakeAgentHostClient()
        client.stopResult = .stopped(3)
        let target = TreeStopTarget(pid: 62092, start: start, name: "claude", count: 4)
        let outcome = await ProcessKiller.stopTree(target, client: client)
        XCTAssertEqual(outcome, .stopped(3))
        XCTAssertEqual(client.stops, [target])
        XCTAssertEqual(target.grace, 5)
    }
}
