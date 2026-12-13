import SwiftUI

enum KillAlert: Equatable {
    case success(pid: Int32, name: String)
    /// Cloud took the request. The sampler stops the process later.
    case sent(pid: Int32, name: String)
    case failure(message: String)
}

/// The kill route of the cloud.
@MainActor
protocol CloudKillAPI: AnyObject {
    func killProcess(nodeID: UUID, pid: Int32, start: Date?, tree: Bool, graceS: Int) async throws
}

extension RemoteClient: CloudKillAPI {}

/// Dispatches SIGKILL against a PID locally via /bin/kill, through the
/// same SSH path the sampler uses, or through the cloud for a Cloud host.
/// Shared module-level helper rather than a method on ProcessTable so the
/// table stays focused on display and this logic can be tested / reused.
enum ProcessKiller {
    enum Outcome {
        case success
        /// Cloud took the request.
        case sent
        case failure(message: String)
    }

    /// A Cloud host (also an SSH host with a Cloud link) goes through the cloud, never over SSH.
    @MainActor
    static func kill(pid: Int32, start: Date? = nil, node: Node, cloud: (any CloudKillAPI)? = nil) async -> Outcome {
        if node.isCloud {
            guard let cloud else { return .failure(message: "Sign in to Cloud to stop processes on this host.") }
            Logger.shared.info("kill pid \(pid) through Cloud", category: "kill", hostID: node.id, host: node.displayName)
            do {
                try await cloud.killProcess(nodeID: node.id, pid: pid, start: start, tree: false, graceS: 0)
                return .sent
            } catch {
                return .failure(message: CloudHistoryError.message(error))
            }
        }
        switch node.kind {
        case .local:
            return await run("/bin/kill", ["-9", String(pid)], label: "kill")
        case .ssh:
            guard let ssh = try? SystemSSHCommand(node: node) else {
                return .failure(message: "SSH node missing user or host")
            }
            return await run(SystemSSHCommand.executable.path, ssh.arguments(remote: "kill -9 \(pid)"), label: "ssh")
        case .cloud:
            return .failure(message: "Sign in to Cloud to stop processes on this host.")
        }
    }

    /// Stops the process and all its children through the sampler. The start time guards against a reused pid.
    @MainActor
    static func stopTree(_ target: TreeStopTarget, client: any AgentHostClient) async -> TreeStopOutcome {
        Logger.shared.info("stop tree \(target.name) pid \(target.pid), \(target.count) processes", category: "kill")
        return await client.stop(target)
    }

    /// Shell preview. It shows the exact command, with the remote prefix.
    static func preview(pid: Int32, node: Node?) -> String {
        guard let node else { return "kill -9 \(pid)" }
        if node.isCloud { return "Cloud asks the sampler on \(node.displayName) to stop PID \(pid)." }
        switch node.kind {
        case .local:
            return "kill -9 \(pid)"
        case .ssh:
            let port = node.sshPort.map { "-p \($0) " } ?? ""
            return "ssh \(port)\(node.sshUser ?? "?")@\(node.sshHost ?? "?") 'kill -9 \(pid)'"
        case .cloud:
            return "Cloud asks the sampler on \(node.displayName) to stop PID \(pid)."
        }
    }

    private static func run(_ executable: String, _ arguments: [String], label: String) async -> Outcome {
        do {
            let result = try await ProcessRunner.run(
                executable: URL(fileURLWithPath: executable),
                arguments: arguments
            )
            if result.exitCode == 0 { return .success }
            let err = String(data: result.stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failure(message: err.isEmpty
                ? "\(label) exited \(result.exitCode)"
                : "\(label) exited \(result.exitCode): \(err)")
        } catch {
            return .failure(message: SamplerInvokeError.shortDescription(for: error))
        }
    }
}

/// The process that the tree stop asks about. `count` includes the root.
struct TreeStopTarget: Equatable, Sendable {
    let pid: Int32
    let start: Date
    let name: String
    let count: Int
    let grace: TimeInterval = 5
}

/// The process that the kill flow asks about. The start time, when known,
/// lets Cloud refuse a reused pid.
struct KillTarget: Equatable, Sendable {
    let pid: Int32
    let name: String
    var start: Date? = nil
}

/// Dialog and result alert of a kill. Shared by every view that kills a process.
private struct ProcessKillFlow: ViewModifier {
    let node: Node?
    @Binding var target: KillTarget?
    @Environment(CloudSession.self) private var cloud: CloudSession?
    /// The alert needs an OK, so the user sees stderr.
    @State private var result: KillAlert?
    @State private var inFlight = false

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                target.map { "Kill \($0.name)?" } ?? "Kill process",
                isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
                titleVisibility: .visible,
                presenting: target
            ) { t in
                Button(role: .destructive) {
                    run(t)
                } label: {
                    Text(verbatim: "Kill \(t.pid)")
                }
                .disabled(inFlight || node == nil)
                Button("Cancel", role: .cancel) { }
            } message: { t in
                if node?.isCloud == true {
                    Text("\(ProcessKiller.preview(pid: t.pid, node: node))\n\nThe sampler stops the process at its next check.")
                } else {
                    Text("This will run:\n\n\(ProcessKiller.preview(pid: t.pid, node: node))\n\nThe process will be terminated immediately with SIGKILL.")
                }
            }
            .alert(
                alertTitle,
                isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } }),
                presenting: result
            ) { _ in
                Button("OK", role: .cancel) { result = nil }
            } message: { r in
                switch r {
                case .success(let pid, let name):
                    Text(verbatim: "Sent SIGKILL to \(name) (PID \(pid)).")
                case .sent(let pid, let name):
                    Text(verbatim: "Cloud sent the stop request for \(name) (PID \(pid)) to the sampler.")
                case .failure(let message):
                    Text(message)
                }
            }
    }

    private var alertTitle: String {
        switch result {
        case .success: return "Process killed"
        case .sent: return "Stop request sent"
        case .failure: return "Kill failed"
        case nil: return ""
        }
    }

    private func run(_ t: KillTarget) {
        guard let node else { return }
        inFlight = true
        let client = cloud?.client
        Task { @MainActor in
            let outcome = await ProcessKiller.kill(pid: t.pid, start: t.start, node: node, cloud: client)
            inFlight = false
            target = nil
            switch outcome {
            case .success: result = .success(pid: t.pid, name: t.name)
            case .sent: result = .sent(pid: t.pid, name: t.name)
            case .failure(let message): result = .failure(message: message)
            }
        }
    }
}

extension View {
    func processKillFlow(node: Node?, target: Binding<KillTarget?>) -> some View {
        modifier(ProcessKillFlow(node: node, target: target))
    }
}
