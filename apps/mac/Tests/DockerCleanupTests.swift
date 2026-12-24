import XCTest
@testable import Towertail

final class DockerCleanupTests: XCTestCase {
    private let session = FakeSamplerSession()
    private let sizes = DockerBytes(volumes: 18, images: 22, containers: 3, buildCache: 9, total: 52)

    private var shell: HostShell {
        let session = session
        let node = Node(displayName: "mini", kind: .ssh, sshUser: "fritz", sshHost: "mini")
        return .ssh(SSHSamplerCommandRunner(connect: { _ in session }), on: node)
    }

    /// The Docker arguments of each command that went over SSH.
    private var calls: [String] {
        session.commands.compactMap { line in
            guard let start = line.range(of: "exec \"$p\" "), let end = line.range(of: "; done") else { return nil }
            return String(line[start.upperBound..<end.lowerBound])
        }
    }

    func testGroupsAtTheStartAndSum() {
        var c = DockerCleanup(reclaimable: sizes)
        XCTAssertEqual(c.groups, [.buildCache, .images])
        XCTAssertEqual(c.bytes, 31)
        XCTAssertEqual(c.commands, ["image prune -a -f", "builder prune -f"])
        c.groups = []
        XCTAssertEqual(c.bytes, 0, "the button is off")
        XCTAssertEqual(c.commands, [])
    }

    func testRunsTheGroupsInOrder() async throws {
        var c = DockerCleanup(reclaimable: sizes)
        c.groups = Set(DockerCleanup.Group.allCases)
        try await c.run(on: shell)
        XCTAssertEqual(calls, ["container prune -f", "image prune -a -f", "volume prune -a -f", "builder prune -f"])
        XCTAssertTrue(session.commands[0].contains("/usr/local/bin/docker"))
    }

    func testOldDockerPrunesVolumesWithoutAll() async throws {
        session.fail("volume prune -a", RemoteCommandFailed(exitCode: 125, stderr: "unknown shorthand flag: 'a' in -a\n"))
        var c = DockerCleanup(reclaimable: sizes)
        c.groups = [.volumes, .buildCache]
        try await c.run(on: shell)
        XCTAssertEqual(calls, ["volume prune -a -f", "volume prune -f", "builder prune -f"])
    }

    func testAnOtherErrorStopsTheRun() async {
        session.fail("image prune", RemoteCommandFailed(exitCode: 1, stderr: "permission denied\n"))
        do {
            try await DockerCleanup(reclaimable: sizes).run(on: shell)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, "permission denied\n")
        }
        XCTAssertEqual(calls, ["image prune -a -f"])
    }

    @MainActor
    func testAnSSHHostWithoutSSHAsksForTheConnection() async {
        let node = Node(displayName: "build-7", kind: .cloud)
        let action = DockerCleanup(reclaimable: sizes).action(for: node)
        XCTAssertEqual(action.copy.details, "docker image prune -a -f\ndocker builder prune -f", "only the selected groups")
        await action.approve()
        XCTAssertEqual(action.phase, .connect)
    }
}
