import Foundation

/// A POSIX shell on this Mac or on an SSH host.
struct HostShell: Sendable {
    /// Runs a script. A non-zero exit throws `RemoteCommandFailed`.
    let run: @Sendable (_ script: String) async throws -> Void

    private static let timeout: TimeInterval = 600

    /// Runs the first of `paths` that exists. An SSH session has a short PATH, so the list is fixed.
    func run(firstOf paths: [String], _ arguments: String, missing: String) async throws {
        try await run("for p in \(paths.joined(separator: " ")); do [ -x \"$p\" ] && exec \"$p\" \(arguments); done; "
                      + "echo \(DiskScanRequest.shellQuote(missing)) >&2; exit 1")
    }

    static func on(_ node: Node) -> HostShell {
        if node.kind == .local {
            return HostShell { script in
                try check(await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                                  arguments: ["-c", script], timeout: timeout))
            }
        }
        return ssh(SSHSamplerCommandRunner(connect: SSHSamplerInvoker.citadelConnect(
            hostKeyPrompt: HostKeyTrust.prompt, onTrust: HostKeyTrust.onTrust)), on: node)
    }

    static func ssh(_ runner: SSHSamplerCommandRunner, on node: Node) -> HostShell {
        // The login shell can be fish, so `sh` reads the script.
        HostShell { script in
            try check(await runner.exec("sh -c " + DiskScanRequest.shellQuote(script), on: node, timeout: timeout))
        }
    }

    private static func check(_ r: (stdout: Data, stderr: Data, exitCode: Int32)) throws {
        guard r.exitCode == 0 else {
            throw RemoteCommandFailed(exitCode: Int(r.exitCode), stderr: String(decoding: r.stderr, as: UTF8.self))
        }
    }
}
