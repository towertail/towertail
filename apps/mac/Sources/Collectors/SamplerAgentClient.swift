import Foundation

enum AgentClientError: LocalizedError, Equatable {
    case samplerTooOld
    /// The server refused the role. The text is the text of the server.
    case notAllowed(String)
    case failed(String)
    case unavailable

    var errorDescription: String? {
        switch self {
        case .samplerTooOld: return "This host needs a newer sampler for this."
        case .notAllowed(let text), .failed(let text): return text
        case .unavailable: return "The host did not answer."
        }
    }
}

/// The detail and the tree stop of a local or SSH host, through the sampler `agents` and `kill` commands.
final class SamplerAgentClient: AgentHostClient {
    private let node: Node
    private let runner: any SamplerCommandRunner
    private let timeout: TimeInterval

    init(node: Node, runner: any SamplerCommandRunner, timeout: TimeInterval = 20) {
        self.node = node
        self.runner = runner
        self.timeout = timeout
    }

    func detail(of key: AgentKey) async throws -> AgentDetail {
        let out = try await runner.run(
            ["agents", "--pid", String(key.pid), "--start", SampleCodec.formatRFC3339UTC(key.start)],
            on: node, timeout: timeout
        )
        switch out.exitCode {
        case 0:
            let detail: AgentDetail
            do { detail = try SampleCodec.decoder().decode(AgentDetail.self, from: out.stdout) }
            catch { throw SamplerInvokeError.decodeFailed(underlying: error) }
            if let error = detail.error, !error.isEmpty { throw AgentClientError.failed(error) }
            return detail
        default:
            throw Self.failure(out)
        }
    }

    func stop(_ target: TreeStopTarget) async -> TreeStopOutcome {
        do {
            return .stopped(try await kill(Self.killArguments(target)).stopped)
        } catch {
            return .failure(HostActionError(error, node: node))
        }
    }

    /// Runs the sampler `kill`. A result with an error line throws.
    func kill(_ arguments: [String]) async throws -> KillResult {
        let out = try await runner.run(arguments, on: node, timeout: timeout)
        guard out.exitCode == 0 else { throw Self.failure(out) }
        guard let result = try? SampleCodec.decoder().decode(KillResult.self, from: out.stdout) else {
            throw AgentClientError.failed("The sampler gave no result.")
        }
        if let error = result.error, !error.isEmpty { throw AgentClientError.failed(error) }
        return result
    }

    func stopPreview(_ target: TreeStopTarget) -> String {
        let args = Self.killArguments(target).joined(separator: " ")
        return node.kind == .local ? "towertail-sampler \(args)"
            : node.sshDetails("\(SSHSamplerInvoker.remoteSamplerPath) \(args)")
    }

    static func killArguments(_ t: TreeStopTarget) -> [String] {
        killArguments(pid: t.pid, start: t.start, tree: true, grace: Int(t.grace))
    }

    static func killArguments(pid: Int32, start: Date, tree: Bool, grace: Int) -> [String] {
        ["kill", "--pid", String(pid), "--start", SampleCodec.formatRFC3339UTC(start)]
            + (tree ? ["--tree"] : []) + ["--grace", String(grace)]
    }

    // MARK: Errors

    private struct ErrorLine: Decodable { let error: String? }

    /// A sampler that does not know the command or flag prints a usage error and no JSON.
    static func isUnknownCommand(_ stderr: String) -> Bool {
        let s = stderr.lowercased()
        return ["flag provided but not defined", "no help topic", "unknown command", "unknown flag", "unknown subcommand"]
            .contains { s.contains($0) }
    }

    /// The error of a non-zero exit: the JSON line, else an old sampler, else the text of stderr.
    private static func failure(_ out: (stdout: Data, stderr: Data, exitCode: Int32)) -> AgentClientError {
        let line = try? JSONDecoder().decode(ErrorLine.self, from: out.stdout)
        if let text = line?.error, !text.isEmpty { return .failed(text) }
        let err = String(decoding: out.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if isUnknownCommand(err) { return .samplerTooOld }
        return .failed(err.isEmpty ? "The sampler exited with code \(out.exitCode)." : err)
    }
}

/// The client of a host, or nil when the app cannot stop or inspect on it.
/// A Cloud host reads the detail from Cloud and stops over SSH.
@MainActor
func makeAgentHostClient(for node: Node?, cloud: (any CloudHistoryLoader)?) -> (any AgentHostClient)? {
    guard let node else { return nil }
    let direct = makeSamplerCommandRunner(for: node).map { SamplerAgentClient(node: node, runner: $0) }
    guard node.isCloud else { return direct }
    return cloud.map { CloudAgentClient(host: node.id, loader: $0, ssh: node.hasSSH ? direct : nil) }
}
