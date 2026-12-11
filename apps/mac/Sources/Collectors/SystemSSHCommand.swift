import Foundation

/// The `/usr/bin/ssh` target of an `.ssh` node. The kill flow and the
/// cleanup run use it, so that both send the same flags and the port.
struct SystemSSHCommand: Equatable, Sendable {
    let user: String
    let host: String
    let port: Int?

    static let executable = URL(fileURLWithPath: "/usr/bin/ssh")

    static let baseOptions = [
        "-T",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=10",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=4",
    ]

    init(node: Node) throws {
        guard node.kind == .ssh else { throw CleanupRunError.notSSH }
        guard let user = node.sshUser, !user.isEmpty,
              let host = node.sshHost, !host.isEmpty else { throw CleanupRunError.missingUserOrHost }
        self.user = user
        self.host = host
        self.port = node.sshPort
    }

    var target: String { "\(user)@\(host)" }

    /// `--` stops option parsing, so a host that starts with `-` is not a flag.
    func arguments(remote: String) -> [String] {
        var args = Self.baseOptions
        if let port { args += ["-p", String(port)] }
        return args + ["--", target, remote]
    }

    /// The shell-quoted line for a preview.
    func display(remote: String) -> String {
        (["ssh"] + arguments(remote: remote)).map(DiskScanRequest.shellQuote).joined(separator: " ")
    }
}
