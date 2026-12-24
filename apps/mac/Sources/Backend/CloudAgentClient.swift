import Foundation

/// The detail of a Cloud host comes through the server API. The tree stop goes over SSH.
@MainActor
final class CloudAgentClient: AgentHostClient {
    private let host: UUID
    private let loader: any CloudHistoryLoader
    /// Nil when this Mac has no SSH connection to the host.
    private let ssh: SamplerAgentClient?

    init(host: UUID, loader: any CloudHistoryLoader, ssh: SamplerAgentClient? = nil) {
        self.host = host
        self.loader = loader
        self.ssh = ssh
    }

    func detail(of key: AgentKey) async throws -> AgentDetail {
        do {
            let detail = try await loader.agentDetail(host: host, key: key)
            if let error = detail.error, !error.isEmpty { throw AgentClientError.failed(error) }
            return detail
        } catch let error as AgentClientError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AgentClientError.failed(CloudHistoryError.message(error))
        }
    }

    func stop(_ target: TreeStopTarget) async -> TreeStopOutcome {
        guard let ssh else {
            return .failure(HostActionError(reason: "This Mac has no SSH connection to the host.", fix: .connect))
        }
        return await ssh.stop(target)
    }

    nonisolated func stopPreview(_ target: TreeStopTarget) -> String {
        ssh?.stopPreview(target)
            ?? "towertail-sampler \(SamplerAgentClient.killArguments(target).joined(separator: " "))"
    }
}
