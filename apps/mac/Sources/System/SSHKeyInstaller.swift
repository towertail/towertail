import Foundation

/// Puts the SSH key of this Mac on a host.
struct SSHKeyInstaller: Sendable {
    enum Failure: LocalizedError, Equatable {
        case passphrase, noPrivateKey, badPublicKey, keygen(String), wrongPassword, keyRejected

        var errorDescription: String? {
            switch self {
            case .passphrase: return "The key ~/.ssh/id_ed25519 has a passphrase, so Towertail cannot use it. Use a password."
            case .noPrivateKey:
                return "~/.ssh/id_ed25519.pub has no private key next to it. Towertail does not overwrite it. Use a password."
            case .badPublicKey: return "The public key of ~/.ssh/id_ed25519 is not valid."
            case .keygen(let text): return text
            case .wrongPassword: return "The password is not correct."
            case .keyRejected: return "The key is on the host, but the host does not accept it. Use a password."
            }
        }
    }

    var sshDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
    var connect: ConnectSSHModel.Connect = ConnectSSHModel.ssh

    /// Makes a key if there is none, adds it to the host and tests it.
    /// Returns the host that signs in with the key.
    func setUp(_ node: Node, password: String) async throws -> Node {
        var next = node
        next.authMethod = .key
        next.knownHostFingerprint = try await install(on: node, key: ensureKey(), password: password)
        try await test(next)
        return next
    }

    /// The public key line of `id_ed25519`. It makes the key only when no
    /// file of that name exists, so it never overwrites one.
    func ensureKey() async throws -> String {
        let key = sshDir.appendingPathComponent("id_ed25519")
        let files = FileManager.default
        if !files.fileExists(atPath: key.path) {
            guard !files.fileExists(atPath: key.path + ".pub") else { throw Failure.noPrivateKey }
            try files.createDirectory(at: sshDir, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            _ = try await keygen(["-t", "ed25519", "-N", "", "-q", "-f", key.path])
        }
        let line = try await keygen(["-y", "-P", "", "-f", key.path])
        let parts = line.split(separator: " ")
        guard !line.contains(where: \.isNewline), parts.count >= 2, parts[0] == "ssh-ed25519",
              Data(base64Encoded: String(parts[1])) != nil else { throw Failure.badPublicKey }
        return line
    }

    /// Signs in with the password and adds the key when the host does not
    /// have it. Returns the host key that the connect accepted.
    func install(on node: Node, key: String, password: String) async throws -> String? {
        var node = node
        node.authMethod = .password
        let fingerprint = ConnectSSHModel.Fingerprint()
        let session: any SamplerSession
        do {
            session = try await connect(node, password) { fingerprint.value = $0 }
        } catch is SSHConnectionFactory.NoCredential {
            throw Failure.wrongPassword
        }
        let data = DiskScanRequest.shellQuote(String(key.split(separator: " ")[1]))
        // A last line with no line break would join the new key.
        let script = """
        umask 077; f="$HOME/.ssh/authorized_keys"
        mkdir -p "$HOME/.ssh" && touch "$f" || exit 1
        grep -v '^[[:space:]]*#' "$f" | grep -qF -- \(data) && exit 0
        if [ -n "$(tail -c 1 "$f")" ]; then echo >> "$f"; fi
        printf '%s\\n' \(DiskScanRequest.shellQuote(key)) >> "$f"
        """
        do {
            _ = try await session.run("sh -c " + DiskScanRequest.shellQuote(script))
        } catch {
            await session.close()
            throw error
        }
        await session.close()
        return fingerprint.value ?? node.knownHostFingerprint
    }

    /// A new connection with the key only.
    func test(_ node: Node) async throws {
        do {
            try await connect(node, nil) { _ in }.close()
        } catch is SSHConnectionFactory.NoCredential {
            throw Failure.keyRejected
        }
    }

    /// Runs `/usr/bin/ssh-keygen`. Returns its output without the last line break.
    private func keygen(_ arguments: [String]) async throws -> String {
        let r = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ssh-keygen"), arguments: arguments)
        guard r.exitCode == 0 else {
            let text = String(decoding: r.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw text.contains("passphrase") ? Failure.passphrase : Failure.keygen(text)
        }
        return String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
