import XCTest
@testable import Towertail

final class OrbStackControlTests: XCTestCase {
    private let session = FakeSamplerSession()

    private var control: OrbStackControl {
        let session = session
        let node = Node(displayName: "mini", kind: .ssh, sshUser: "fritz", sshHost: "mini")
        return OrbStackControl(shell: .ssh(SSHSamplerCommandRunner(connect: { _ in session }), on: node))
    }

    /// The program and its arguments of each command that went over SSH.
    private var calls: [String] {
        session.commands.compactMap { line in
            XCTAssertTrue(line.hasPrefix("sh -c "), line)
            guard let start = line.range(of: "exec \"$p\" "), let end = line.range(of: "; done") else { return nil }
            let program = line.contains("/bin/brew") ? "brew" : "orb"
            return program + " " + line[start.upperBound..<end.lowerBound]
        }
    }

    func testRestartRunsStopThenStart() async throws {
        try await control.restart()
        XCTAssertEqual(calls, ["orb stop", "orb start"])
        XCTAssertTrue(session.commands[0].contains("/opt/homebrew/bin/orb"))
    }

    func testFailedStopSkipsStart() async {
        session.fail(#""$p" stop"#, RemoteCommandFailed(exitCode: 1, stderr: "not running\n"))
        do {
            try await control.restart()
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, "not running\n")
        }
        XCTAssertEqual(calls, ["orb stop"])
    }

    func testUpdateRunsBrew() async throws {
        try await control.update()
        XCTAssertEqual(calls, ["brew list --cask orbstack", "brew upgrade --cask orbstack"])
    }

    func testUpdateWithoutHomebrewInstall() async {
        session.fail(#""$p" list"#, RemoteCommandFailed(exitCode: 1, stderr: "Error: Cask 'orbstack' is not installed.\n"))
        do {
            try await control.update()
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Update OrbStack in the OrbStack app.")
        }
        XCTAssertEqual(calls, ["brew list --cask orbstack"])
    }
}
