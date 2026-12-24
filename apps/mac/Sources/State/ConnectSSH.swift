import Foundation
import Observation

/// The SSH fields of a form.
struct SSHAddress: Equatable {
    var user = NSUserName()
    var host = ""
    var port = ""
    var authMethod = AuthMethod.key
    var password = ""

    init() {}

    /// The fields of a host. A host from Cloud starts with its name.
    init(node: Node) {
        user = node.sshUser ?? NSUserName()
        host = node.sshHost ?? node.displayName
        port = node.sshPort.map(String.init) ?? ""
        authMethod = node.authMethod
    }

    var isValid: Bool {
        if user.trimmingCharacters(in: .whitespaces).isEmpty
            || host.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        let port = port.trimmingCharacters(in: .whitespaces)
        return port.isEmpty || Int(port).map { (1...65535).contains($0) } == true
    }

    /// The host with this connection. A new address drops the saved host key.
    func applied(to node: Node) -> Node {
        var next = node
        next.kind = .ssh
        next.sshUser = user.trimmingCharacters(in: .whitespaces)
        next.sshHost = host.trimmingCharacters(in: .whitespaces)
        next.sshPort = Int(port.trimmingCharacters(in: .whitespaces))
        next.authMethod = authMethod
        if next.sshHost != node.sshHost || next.sshPort != node.sshPort { next.knownHostFingerprint = nil }
        return next
    }
}

/// Adds or changes the SSH connection of a host. It saves only after the
/// sign-in works, and for a Cloud host only when it is the same computer.
@MainActor
@Observable
final class ConnectSSHModel: Identifiable {
    typealias Connect = @Sendable (Node, _ password: String?, _ onTrust: @escaping @Sendable (String) -> Void) async throws
        -> any SamplerSession

    static let ssh: Connect = { node, password, onTrust in
        let client = try await SSHConnectionFactory.connect(
            node: node, hostKeyPrompt: HostKeyTrust.prompt, onTrust: onTrust,
            passwordProvider: { id in password ?? (try? KeychainStore.getPassword(for: id)) ?? nil }
        )
        return CitadelSession(client: client)
    }

    var address: SSHAddress
    private(set) var busy = false
    private(set) var error: HostActionError?
    /// The host name to compare, when the machine ids cannot be compared.
    private(set) var hostNameToConfirm: String?

    let node: Node
    @ObservationIgnored private var pending: Node?
    /// Nil for a host that does not report to Cloud.
    @ObservationIgnored private let cloudMachineID: (@MainActor () async throws -> String?)?
    @ObservationIgnored private let save: @MainActor (Node, _ password: String?) throws -> Void
    @ObservationIgnored private let connect: Connect

    init(node: Node, cloudMachineID: (@MainActor () async throws -> String?)?,
         save: @escaping @MainActor (Node, String?) throws -> Void, connect: @escaping Connect = ConnectSSHModel.ssh) {
        self.node = node
        self.address = SSHAddress(node: node)
        self.cloudMachineID = cloudMachineID
        self.save = save
        self.connect = connect
    }

    private var password: String? {
        address.authMethod == .password && !address.password.isEmpty ? address.password : nil
    }

    /// The saved host, or nil when there is an error or a question.
    func submit() async -> Node? {
        guard !busy, address.isValid else { return nil }
        busy = true
        error = nil
        hostNameToConfirm = nil
        defer { busy = false }
        var next = address.applied(to: node)
        let fingerprint = Fingerprint()
        do {
            let session = try await connect(next, password) { fingerprint.value = $0 }
            defer { Task { await session.close() } }
            if let accepted = fingerprint.value { next.knownHostFingerprint = accepted }
            if let cloudMachineID {
                let expected = try await cloudMachineID() ?? ""
                let found = await SamplerLifecycle(session: session, enroller: nil, upload: { _ in "" }).machineID()
                if expected.isEmpty || found == nil {
                    let name = String(decoding: try await session.run("hostname"), as: UTF8.self)
                    pending = next
                    hostNameToConfirm = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    return nil
                }
                if found != expected {
                    error = HostActionError(reason: "This is a different computer", fix: .retry)
                    return nil
                }
            }
            return saved(next)
        } catch {
            self.error = HostActionError(error, node: next)
            return nil
        }
    }

    /// The user says that the host name is the correct computer.
    func confirm() -> Node? {
        pending.flatMap(saved)
    }

    private func saved(_ next: Node) -> Node? {
        var next = next
        if next.cloud == nil, node.isCloud { next.cloud = CloudLink(enrolledAt: Date()) }
        do {
            try save(next, password)
        } catch {
            self.error = HostActionError(error, node: next)
            return nil
        }
        return next
    }

    /// The host key that the connect accepted. The SSH library writes it from its thread.
    private final class Fingerprint: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        var value: String? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
