import XCTest
@testable import Towertail

/// Runs a command on a `FakeSamplerSession`, as an SSH host does.
private struct SessionRunner: SamplerCommandRunner {
    let runner: SSHSamplerCommandRunner

    init(_ session: FakeSamplerSession) {
        runner = SSHSamplerCommandRunner(connect: { _ in session })
    }

    func run(_ arguments: [String], on node: Node, timeout: TimeInterval) async throws -> (stdout: Data, stderr: Data, exitCode: Int32) {
        try await runner.run(arguments, on: node, timeout: timeout)
    }
}

final class SamplerAgentClientTests: XCTestCase {
    private let node = Node(displayName: "dev", kind: .ssh, sshUser: "ops", sshHost: "dev-host")
    private let key = AgentKey(pid: 62092, start: SampleCodec.parseRFC3339UTC("2026-12-01T14:40:08.000Z")!)
    private var target: TreeStopTarget { TreeStopTarget(pid: key.pid, start: key.start, name: "claude", count: 4) }

    private func client(_ session: FakeSamplerSession) -> SamplerAgentClient {
        SamplerAgentClient(node: node, runner: SessionRunner(session))
    }

    private func exit(_ code: Int, stdout: String = "", stderr: String = "") -> RemoteCommandFailed {
        RemoteCommandFailed(exitCode: code, stderr: stderr, stdout: Data(stdout.utf8))
    }

    func testDetailRunsAgentsCommand() async throws {
        let session = FakeSamplerSession()
        session.reply("'agents'", String(decoding: try AgentFixtures.fixture("agents-detail"), as: UTF8.self))
        let detail = try await client(session).detail(of: key)
        XCTAssertEqual(
            session.commands,
            ["~/.towertail/bin/towertail-sampler 'agents' '--pid' '62092' '--start' '2026-12-01T14:40:08.000Z'"]
        )
        XCTAssertEqual(detail.pid, 62092)
        XCTAssertEqual(detail.tree.map(\.pid), [62092, 62098, 69920, 69924])
        XCTAssertTrue(session.closed)
    }

    func testStopRunsTreeKill() async throws {
        let session = FakeSamplerSession()
        session.reply("'kill'", String(decoding: try AgentFixtures.fixture("kill-result"), as: UTF8.self))
        let outcome = await client(session).stop(target)
        XCTAssertEqual(outcome, .stopped(4))
        let command = try XCTUnwrap(session.commands.first)
        XCTAssertTrue(command.hasSuffix("'kill' '--pid' '62092' '--start' '2026-12-01T14:40:08.000Z' '--tree' '--grace' '5'"), command)
    }

    func testStopCountsTermedAndKilledOnce() async {
        let session = FakeSamplerSession()
        session.reply("'kill'", #"{"pid":1,"start_ts":"2026-12-01T14:40:08.000Z","termed":[1,2,3],"killed":[3],"gone":[]}"#)
        let outcome = await client(session).stop(target)
        XCTAssertEqual(outcome, .stopped(3))
    }

    func testStopReusedGivesFailure() async {
        let session = FakeSamplerSession()
        let line = #"{"pid":62092,"start_ts":"2026-12-01T14:40:08.000Z","termed":[],"killed":[],"gone":[],"error":"pid 62092 has a new start time"}"#
        session.fail("'kill'", exit(1, stdout: line, stderr: "kill: pid 62092 has a new start time"))
        let outcome = await client(session).stop(target)
        XCTAssertEqual(outcome, .failure(HostActionError(
            reason: "pid 62092 has a new start time", fix: .retry, output: "pid 62092 has a new start time")))
    }

    func testDetailGoneGivesFailed() async {
        let session = FakeSamplerSession()
        session.fail("'agents'", exit(1, stdout: #"{"v":1,"pid":62092,"start_ts":"2026-12-01T14:40:08.000Z","error":"process is gone"}"#))
        do {
            _ = try await client(session).detail(of: key)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AgentClientError, .failed("process is gone"))
        }
    }

    func testOldSamplerGivesTooOld() async {
        let session = FakeSamplerSession()
        session.fail("'agents'", exit(2, stderr: "flag provided but not defined: -pid"))
        session.fail("'kill'", exit(2, stderr: "flag provided but not defined: -pid"))
        do {
            _ = try await client(session).detail(of: key)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? AgentClientError, .samplerTooOld)
            XCTAssertEqual(error.localizedDescription, "This host needs a newer sampler for this.")
        }
        guard case .failure(let error) = await client(session).stop(target) else { return XCTFail("expected a failure") }
        XCTAssertEqual(error.fix, .updateSampler)
    }

    func testMissingSamplerThrowsBinaryMissing() async {
        let session = FakeSamplerSession()
        session.fail("'agents'", exit(127, stderr: "not found"))
        do {
            _ = try await client(session).detail(of: key)
            XCTFail("expected an error")
        } catch {
            guard case SamplerInvokeError.remoteBinaryMissing = error else { return XCTFail("\(error)") }
        }
    }

    func testCloudNodeHasNoRunner() {
        XCTAssertNil(makeSamplerCommandRunner(for: Node(displayName: "c", kind: .cloud)))
        XCTAssertNotNil(makeSamplerCommandRunner(for: .localMac()))
    }

    func testShellCommandQuotesEachArgument() {
        XCTAssertEqual(
            SSHSamplerCommandRunner.shellCommand(["a b", "it's", ""]),
            "~/.towertail/bin/towertail-sampler 'a b' 'it'\\''s' ''"
        )
    }

    func testPreviewShowsRemoteCommand() {
        let c = SamplerAgentClient(node: node, runner: SessionRunner(FakeSamplerSession()))
        XCTAssertEqual(
            c.stopPreview(target),
            "ssh ops@dev-host\n~/.towertail/bin/towertail-sampler kill --pid 62092 --start 2026-12-01T14:40:08.000Z --tree --grace 5"
        )
    }

    func testKillResultDecodesFixture() throws {
        let r = try SampleCodec.decoder().decode(KillResult.self, from: AgentFixtures.fixture("kill-result"))
        XCTAssertEqual(r.stopped, 4)
        XCTAssertEqual(r.killed, [69924])
        XCTAssertNil(r.error)
    }

    func testSSHRunnerRejectsNodeWithoutHost() async {
        let runner = SSHSamplerCommandRunner(connect: { _ in FakeSamplerSession() })
        do {
            _ = try await runner.run(["agents"], on: Node(displayName: "n", kind: .ssh), timeout: 1)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "SSH node missing user or host")
        }
    }

    /// Opt-in: runs a real sampler on a process tree that the caller starts.
    /// Set TT_E2E_SAMPLER (binary), TT_E2E_PID and TT_E2E_START (RFC 3339 with milliseconds).
    func testRealSamplerDetailAndTreeStop() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let bin = env["TT_E2E_SAMPLER"], let pid = env["TT_E2E_PID"].flatMap(Int32.init),
              let start = env["TT_E2E_START"].flatMap(SampleCodec.parseRFC3339UTC) else {
            throw XCTSkip("TT_E2E_SAMPLER, TT_E2E_PID and TT_E2E_START are not set")
        }
        struct Real: SamplerCommandRunner {
            let bin: String
            func run(_ arguments: [String], on node: Node, timeout: TimeInterval) async throws -> (stdout: Data, stderr: Data, exitCode: Int32) {
                try await ProcessRunner.run(executable: URL(fileURLWithPath: bin), arguments: arguments, timeout: timeout)
            }
        }
        let c = SamplerAgentClient(node: .localMac(), runner: Real(bin: bin))
        let detail = try await c.detail(of: AgentKey(pid: pid, start: start))
        XCTAssertEqual(detail.tree.count, 3)
        let reused = await c.stop(TreeStopTarget(pid: pid, start: start.addingTimeInterval(1), name: "t", count: 3))
        guard case .failure = reused else { return XCTFail("a new start time must refuse: \(reused)") }
        let outcome = await c.stop(TreeStopTarget(pid: pid, start: start, name: "t", count: 3))
        XCTAssertEqual(outcome, .stopped(3))
    }
}
