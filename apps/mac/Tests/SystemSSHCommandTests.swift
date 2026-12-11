import XCTest
@testable import Towertail

final class SystemSSHCommandTests: XCTestCase {
    private func node(port: Int? = nil, user: String? = "ops", host: String? = "db") -> Node {
        Node(displayName: "n", kind: .ssh, sshUser: user, sshHost: host, sshPort: port)
    }

    func testArgumentsWithAndWithoutPort() throws {
        let plain = try SystemSSHCommand(node: node()).arguments(remote: "sh -s")
        XCTAssertEqual(plain, SystemSSHCommand.baseOptions + ["--", "ops@db", "sh -s"])
        XCTAssertFalse(plain.contains("-p"))

        let ported = try SystemSSHCommand(node: node(port: 2222))
        let args = ported.arguments(remote: "sh -s")
        XCTAssertEqual(args, SystemSSHCommand.baseOptions + ["-p", "2222", "--", "ops@db", "sh -s"])
        XCTAssertEqual(
            ported.display(remote: "sh -s"),
            "ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "
                + "-o ServerAliveInterval=15 -o ServerAliveCountMax=4 -p 2222 -- ops@db 'sh -s'"
        )
    }

    func testInitRejectsMissingUserOrHostAndNonSSH() {
        XCTAssertThrowsError(try SystemSSHCommand(node: node(user: ""))) {
            XCTAssertEqual($0 as? CleanupRunError, .missingUserOrHost)
        }
        XCTAssertThrowsError(try SystemSSHCommand(node: node(host: nil))) {
            XCTAssertEqual($0 as? CleanupRunError, .missingUserOrHost)
        }
        XCTAssertThrowsError(try SystemSSHCommand(node: .localMac())) {
            XCTAssertEqual($0 as? CleanupRunError, .notSSH)
        }
    }
}
