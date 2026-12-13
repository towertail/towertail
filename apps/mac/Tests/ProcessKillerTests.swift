import XCTest
@testable import Towertail

final class ProcessKillerTests: XCTestCase {
    private func ssh(user: String? = nil, host: String? = nil) -> Node {
        Node(displayName: "n", kind: .ssh, sshUser: user, sshHost: host)
    }

    private let linked = Node(
        displayName: "web", kind: .ssh, sshUser: "ops", sshHost: "web", cloud: CloudLink(enrolledAt: Date())
    )

    @MainActor
    private final class FakeKillAPI: CloudKillAPI {
        struct Call: Equatable {
            let nodeID: UUID
            let pid: Int32
            let start: Date?
            let tree: Bool
        }
        var calls: [Call] = []
        var error: Error?
        func killProcess(nodeID: UUID, pid: Int32, start: Date?, tree: Bool, graceS: Int) async throws {
            calls.append(Call(nodeID: nodeID, pid: pid, start: start, tree: tree))
            if let error { throw error }
        }
    }

    private func failure(_ outcome: ProcessKiller.Outcome) -> String? {
        if case .failure(let message) = outcome { return message }
        return nil
    }

    func testPreviewForEachNodeKind() {
        XCTAssertEqual(ProcessKiller.preview(pid: 42, node: nil), "kill -9 42")
        XCTAssertEqual(ProcessKiller.preview(pid: 42, node: .localMac()), "kill -9 42")
        XCTAssertEqual(ProcessKiller.preview(pid: 42, node: ssh(user: "ops", host: "db")), "ssh ops@db 'kill -9 42'")
        XCTAssertEqual(ProcessKiller.preview(pid: 42, node: ssh()), "ssh ?@? 'kill -9 42'")
        XCTAssertEqual(
            ProcessKiller.preview(pid: 42, node: Node(displayName: "c", kind: .cloud)),
            "Cloud asks the sampler on c to stop PID 42."
        )
        XCTAssertEqual(ProcessKiller.preview(pid: 42, node: linked), "Cloud asks the sampler on web to stop PID 42.")
    }

    func testPreviewShowsPort() {
        let node = Node(displayName: "n", kind: .ssh, sshUser: "ops", sshHost: "db", sshPort: 2222)
        XCTAssertEqual(ProcessKiller.preview(pid: 42, node: node), "ssh -p 2222 ops@db 'kill -9 42'")
    }

    func testKillFailsWithoutCloudOrSSHTarget() async {
        let cloud = await ProcessKiller.kill(pid: 42, node: Node(displayName: "c", kind: .cloud))
        XCTAssertEqual(failure(cloud), "Sign in to Cloud to stop processes on this host.")
        let signedOut = await ProcessKiller.kill(pid: 42, node: linked)
        XCTAssertEqual(failure(signedOut), "Sign in to Cloud to stop processes on this host.")
        let noHost = await ProcessKiller.kill(pid: 42, node: ssh())
        XCTAssertEqual(failure(noHost), "SSH node missing user or host")
    }

    @MainActor
    func testKillOfLinkedSSHHostGoesThroughCloud() async {
        let api = FakeKillAPI()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let outcome = await ProcessKiller.kill(pid: 42, start: start, node: linked, cloud: api)
        guard case .sent = outcome else { return XCTFail("expected .sent, got \(outcome)") }
        XCTAssertEqual(api.calls, [.init(nodeID: linked.id, pid: 42, start: start, tree: false)])
    }

    @MainActor
    func testKillShowsTheServerError() async {
        let api = FakeKillAPI()
        api.error = AgentClientError.notAllowed("Only an org admin can stop processes.")
        let outcome = await ProcessKiller.kill(pid: 42, node: Node(displayName: "c", kind: .cloud), cloud: api)
        XCTAssertEqual(failure(outcome), "Only an org admin can stop processes.")
        api.error = RemoteClient.RemoteError.http(402, #"{"error":{"code":"plan","message":"Your plan does not allow this."}}"#)
        let plan = await ProcessKiller.kill(pid: 42, node: linked, cloud: api)
        XCTAssertEqual(failure(plan), "Your plan does not allow this.")
        api.error = AgentClientError.samplerTooOld
        let old = await ProcessKiller.kill(pid: 42, node: linked, cloud: api)
        XCTAssertEqual(failure(old), "Update the sampler to use this.")
    }

    @MainActor
    func testKillOfSSHOnlyHostDoesNotUseCloud() async {
        let api = FakeKillAPI()
        _ = await ProcessKiller.kill(pid: 42, node: ssh(), cloud: api)
        XCTAssertTrue(api.calls.isEmpty)
    }

    func testLocalKillOfMissingPidReportsExit() async {
        let outcome = await ProcessKiller.kill(pid: 99999, node: .localMac())
        XCTAssertTrue(failure(outcome)?.hasPrefix("kill exited 1") == true)
    }

    @MainActor
    func testStopTreeCallsClient() async {
        let client = FakeAgentHostClient()
        client.stopResult = .stopped(3)
        let target = TreeStopTarget(pid: 62092, start: Date(timeIntervalSince1970: 1_800_000_000), name: "claude", count: 4)
        let outcome = await ProcessKiller.stopTree(target, client: client)
        XCTAssertEqual(outcome, .stopped(3))
        XCTAssertEqual(client.stops, [target])
        XCTAssertEqual(target.grace, 5)
    }
}
