import XCTest
@testable import Towertail

/// The keys are in a temporary folder. The host is a fake session.
final class SSHKeyInstallerTests: XCTestCase {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-key-\(UUID().uuidString)")
    private let session = FakeSamplerSession()
    private let node = Node(displayName: "web-1", kind: .ssh, sshUser: "ubuntu", sshHost: "web-1")

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func installer(_ connect: ConnectSSHModel.Connect? = nil) -> SSHKeyInstaller {
        let session = session
        return SSHKeyInstaller(sshDir: dir, connect: connect ?? { _, _, _ in session })
    }

    private var key: URL { dir.appendingPathComponent("id_ed25519") }

    func testMakesAKeyOnceAndKeepsIt() async throws {
        let first = try await installer().ensureKey()
        XCTAssertTrue(first.hasPrefix("ssh-ed25519 "))
        let bytes = try Data(contentsOf: key)
        let second = try await installer().ensureKey()
        XCTAssertEqual(second, first)
        XCTAssertEqual(try Data(contentsOf: key), bytes, "an existing key is never overwritten")
    }

    func testAKeyThatTowertailCannotUseStays() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pub = URL(fileURLWithPath: key.path + ".pub")
        try Data("ssh-ed25519 AAAA mine\n".utf8).write(to: pub)
        try await assertFails(.noPrivateKey) { _ = try await self.installer().ensureKey() }
        XCTAssertEqual(try String(contentsOf: pub, encoding: .utf8), "ssh-ed25519 AAAA mine\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: key.path))

        try FileManager.default.removeItem(at: pub)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        p.arguments = ["-t", "ed25519", "-N", "secret phrase", "-q", "-f", key.path]
        try p.run()
        p.waitUntilExit()
        try await assertFails(.passphrase) { _ = try await self.installer().ensureKey() }
    }

    /// Runs the script of the install in `/bin/sh` with a temporary home.
    func testAddsTheKeyLineOnlyOnce() async throws {
        let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIabc it's $HOME mac"
        _ = try await installer().install(on: node, key: line, password: "hunter2")
        let command = try XCTUnwrap(session.commands.first)
        XCTAssertTrue(command.hasPrefix("sh -c "))
        XCTAssertFalse(command.contains("hunter2"))
        XCTAssertTrue(session.closed)

        let home = dir.appendingPathComponent("home")
        let file = home.appendingPathComponent(".ssh/authorized_keys")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The old last line has no line break.
        try Data("ssh-rsa OLD old".utf8).write(to: file)
        for _ in 0..<2 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", command]
            p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "ssh-rsa OLD old\n\(line)\n")
    }

    func testPasswordFirstThenTheKeyOnly() async throws {
        let session = session
        let seen = Seen()
        let host = try await installer { node, password, onTrust in
            await seen.add("\(node.authMethod.rawValue) \(password ?? "-") \(node.knownHostFingerprint ?? "-")")
            onTrust("SHA256:abc")
            return session
        }.setUp(node, password: "hunter2")
        XCTAssertEqual(host.authMethod, .key)
        XCTAssertEqual(host.knownHostFingerprint, "SHA256:abc")
        let calls = await seen.list
        XCTAssertEqual(calls, ["password hunter2 -", "key - SHA256:abc"])
    }

    func testAWrongPasswordChangesNothing() async throws {
        let installer = installer { _, _, _ in throw SSHConnectionFactory.NoCredential(reason: "rejected") }
        try await assertFails(.wrongPassword) { _ = try await installer.setUp(self.node, password: "nope") }
        XCTAssertEqual(session.commands, [])
    }

    private func assertFails(_ expected: SSHKeyInstaller.Failure, line: UInt = #line,
                             _ body: () async throws -> Void) async throws {
        do {
            try await body()
            XCTFail("expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? SSHKeyInstaller.Failure, expected, line: line)
        }
    }
}

private actor Seen {
    private(set) var list: [String] = []
    func add(_ s: String) { list.append(s) }
}
