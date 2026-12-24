import SwiftUI

/// Stops one process: /bin/kill on this Mac, the sampler over SSH on each other host.
enum ProcessKiller {
    enum Outcome: Equatable {
        case success
        case failure(HostActionError)
    }

    /// The sampler checks the start time, so a reused pid stays alive.
    @MainActor
    static func kill(pid: Int32, start: Date?, node: Node, runner: (any SamplerCommandRunner)? = nil) async -> Outcome {
        if node.kind == .local { return await killLocal(pid: pid, node: node) }
        guard let start else { return .failure(HostActionError(reason: "Load the list again.", fix: .retry)) }
        guard node.hasSSH, let runner = runner ?? makeSamplerCommandRunner(for: node) else {
            return .failure(HostActionError(reason: "This Mac has no SSH connection to \(node.displayName).", fix: .connect))
        }
        Logger.shared.info("kill pid \(pid) over SSH", category: "kill", hostID: node.id, host: node.displayName)
        do {
            _ = try await SamplerAgentClient(node: node, runner: runner)
                .kill(SamplerAgentClient.killArguments(pid: pid, start: start, tree: false, grace: 0))
            return .success
        } catch {
            return .failure(HostActionError(error, node: node))
        }
    }

    /// Stops the process and all its children through the sampler. The start time guards against a reused pid.
    @MainActor
    static func stopTree(_ target: TreeStopTarget, client: any AgentHostClient) async -> TreeStopOutcome {
        Logger.shared.info("stop tree \(target.name) pid \(target.pid), \(target.count) processes", category: "kill")
        return await client.stop(target)
    }

    /// The command of a kill, for "Show details".
    static func preview(pid: Int32, start: Date?, node: Node) -> String {
        if node.kind == .local { return "kill -9 \(pid)" }
        let arguments = start.map { SamplerAgentClient.killArguments(pid: pid, start: $0, tree: false, grace: 0) }
            ?? ["kill", "--pid", String(pid)]
        return node.sshDetails(([SSHSamplerInvoker.remoteSamplerPath] + arguments).joined(separator: " "))
    }

    private static func killLocal(pid: Int32, node: Node) async -> Outcome {
        do {
            let result = try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/kill"), arguments: ["-9", String(pid)]
            )
            if result.exitCode == 0 { return .success }
            let err = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(HostActionError(
                reason: err.isEmpty ? "kill exited \(result.exitCode)" : "kill exited \(result.exitCode): \(err)",
                fix: .retry))
        } catch {
            return .failure(HostActionError(error, node: node))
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

/// The process that a row asks to stop. The start time guards against a reused pid.
struct KillTarget: Equatable, Sendable {
    let pid: Int32
    let name: String
    var start: Date? = nil
}

extension HostActionCopy {
    /// The question before a stop. `count` includes the root.
    static func stop(_ name: String, count: Int = 1, host: String, details: String) -> HostActionCopy {
        HostActionCopy(
            title: "Stop \(name) on \(host)?",
            text: count == 1 ? "The process ends immediately. Unsaved work in it is lost."
                : "\(count) processes end. Unsaved work in them is lost.",
            approve: count == 1 ? "Stop process" : "Stop \(count) processes",
            cancel: "Cancel",
            details: details,
            running: "Stopping \(name) on \(host)",
            done: "\(name) is stopped",
            failed: "Could not stop \(name) on \(host)",
            connectTitle: "Connect to \(host) to stop \(name)",
            connectText: "This Mac has no SSH connection to \(host). Add it one time. Then Towertail continues.",
            destructive: true
        )
    }
}

extension HostActionModel {
    static func stop(_ target: KillTarget, node: Node) -> HostActionModel {
        let copy = HostActionCopy.stop(
            target.name.isEmpty ? "PID \(target.pid)" : target.name, host: node.displayName,
            details: ProcessKiller.preview(pid: target.pid, start: target.start, node: node))
        return HostActionModel(node: node, copy: copy, needsSSH: node.kind != .local) { action in
            if case .failure(let error) = await ProcessKiller.kill(pid: target.pid, start: target.start, node: action.node) {
                throw error
            }
        }
    }
}

/// The stop dialog of each view that lists processes.
private struct StopProcessSheet: ViewModifier {
    let node: Node?
    @Binding var target: KillTarget?
    @Environment(NodeStore.self) private var nodeStore: NodeStore?
    @State private var action: HostActionModel?

    func body(content: Content) -> some View {
        content
            .onChange(of: target) { _, picked in
                guard let picked, let node else { return }
                // The store copy has the SSH connection that the app added.
                action = .stop(picked, node: nodeStore?.node(withId: node.id) ?? node)
                target = nil
            }
            .sheet(item: $action) { HostActionSheet(model: $0) }
    }
}

extension View {
    func stopProcessSheet(node: Node?, target: Binding<KillTarget?>) -> some View {
        modifier(StopProcessSheet(node: node, target: target))
    }
}
