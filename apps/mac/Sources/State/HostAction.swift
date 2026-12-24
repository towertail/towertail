import Foundation
import Observation

/// The texts of one action on a host.
struct HostActionCopy: Equatable, Sendable {
    var title: String
    var text: String
    var approve: String
    var cancel = "Not now"
    /// The commands. They show only behind "Show details".
    var details: String
    var running: String
    var runningText = "This takes a few seconds."
    var done: String
    var doneText = ""
    var failed: String
    /// Nil gives the general connect texts.
    var connectTitle: String? = nil
    var connectText: String? = nil
    /// A narrow dialog with a red approve button.
    var destructive = false
    /// The label of a checkbox of the approval. It is on at first.
    var option: String? = nil
    /// A card in the window, not a sheet: it has no cancel or close button.
    var inline = false
    /// The work continues after the action, so the done state shows a spinner.
    var continues = false
}

/// The button that repairs a failed action.
enum HostActionFix: Equatable, Sendable {
    case retry, connect, changeSSHUser, updateSampler, setUpKey, usePassword
}

/// Why an action failed, as a reason and a fix.
struct HostActionError: LocalizedError, Equatable {
    let reason: String
    let fix: HostActionFix
    /// The text of the host. It shows only behind "Show the output".
    var output = ""

    var errorDescription: String? { reason }

    init(reason: String, fix: HostActionFix, output: String = "") {
        self.reason = reason
        self.fix = fix
        self.output = output
    }

    /// The one map from SSH, permission and old sampler errors.
    init(_ error: Error, node: Node) {
        if let known = error as? HostActionError {
            self = known
            return
        }
        let host = node.displayName
        let output = Self.output(of: error)
        let lower = output.lowercased()
        switch error {
        case let e as SSHConnectionFactory.NoCredential:
            if node.authMethod == .password {
                self.init(reason: "\(host) does not accept the password.", fix: .usePassword, output: e.reason)
            } else {
                self.init(reason: "Set up a new key, or sign in with a password.", fix: .setUpKey, output: e.reason)
            }
        case is SSHConnectionFactory.HostKeyMismatch, is SSHConnectionFactory.HostKeyRejected:
            self.init(reason: "The host key of \(host) is not the saved key. Towertail did not connect.", fix: .retry,
                      output: error.localizedDescription)
        case AgentClientError.samplerTooOld:
            self = .oldSampler(output: output)
        default:
            if SamplerAgentClient.isUnknownCommand(output) {
                self = .oldSampler(output: output)
            } else if lower.contains("permission denied") || lower.contains("operation not permitted"),
                      let user = node.sshUser, user != "root" {
                let what = lower.contains("sampler") || lower.contains(".towertail")
                    ? "The sampler on \(host) belongs to root, and Towertail connects as \(user)."
                    : "Towertail connects as \(user), and \(user) does not have permission to do this on \(host)."
                self.init(reason: "\(what) Connect as root to change it.", fix: .changeSSHUser, output: output)
            } else if error is LocalizedError {
                self.init(reason: error.localizedDescription, fix: .retry, output: output)
            } else {
                self.init(reason: "Towertail could not connect to \(host) over SSH.", fix: .retry,
                          output: String(describing: error))
            }
        }
    }

    private static func oldSampler(output: String) -> HostActionError {
        HostActionError(reason: "Towertail installs it over SSH. This takes a few seconds.", fix: .updateSampler,
                        output: output)
    }

    private static func output(of error: Error) -> String {
        switch error {
        case let e as RemoteCommandFailed: return e.stderr
        case LifecycleError.startFailed(let detail): return detail
        case SamplerInvokeError.sshFailed(let stderr, _): return stderr
        case AgentClientError.failed(let text): return text
        default: return ""
        }
    }
}

/// One action on a host: ask, connect when there is no SSH, run, and the result.
@MainActor
@Observable
final class HostActionModel: Identifiable {
    enum Phase: Equatable {
        case ask
        case connect
        case running
        case done
        case failed(HostActionError)
    }

    private(set) var phase = Phase.ask
    /// The host. A new SSH connection replaces it.
    private(set) var node: Node
    let copy: HostActionCopy
    /// The state of the checkbox of `copy.option`.
    var option = true
    @ObservationIgnored private let needsSSH: Bool
    @ObservationIgnored private let run: @MainActor (HostActionModel) async throws -> Void

    init(node: Node, copy: HostActionCopy, needsSSH: Bool, run: @escaping @MainActor (HostActionModel) async throws -> Void) {
        self.node = node
        self.copy = copy
        self.needsSSH = needsSSH
        self.run = run
    }

    /// The approval of the user. It also repeats a failed action. `update`
    /// first puts a newer sampler on the host.
    func approve(updating update: (@MainActor (Node) async throws -> Void)? = nil) async {
        guard phase != .running else { return }
        if (needsSSH || update != nil) && !node.hasSSH {
            phase = .connect
            return
        }
        phase = .running
        do {
            try await update?(node)
            try await run(self)
            phase = .done
        } catch {
            phase = .failed(HostActionError(error, node: node))
        }
    }

    /// The connect sheet saved an SSH connection. The action continues.
    func connected(_ node: Node) async {
        self.node = node
        await approve()
    }
}

extension HostActionModel {
    /// Puts a newer sampler on the host, then does `then`.
    static func updateSampler(node: Node, update: @escaping @MainActor (Node) async throws -> Void,
                              then: @escaping @MainActor () async throws -> Void) -> HostActionModel {
        let host = node.displayName
        var copy = HostActionCopy(
            title: "\(host) needs a newer sampler for this",
            text: "Towertail installs it over SSH. This takes a few seconds.",
            approve: "Update sampler",
            details: "",
            running: "Updating the sampler on \(host)",
            done: "The sampler on \(host) is up to date",
            failed: "Could not update the sampler on \(host)")
        copy.inline = true
        return HostActionModel(node: node, copy: copy, needsSSH: true) { action in
            try await update(action.node)
            try await then()
        }
    }
}
