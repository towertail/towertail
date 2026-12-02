import Foundation

/// The detail and the tree stop of a Cloud host, through the server API.
@MainActor
final class CloudAgentClient: AgentHostClient {
    private let host: UUID
    private let loader: any CloudHistoryLoader

    init(host: UUID, loader: any CloudHistoryLoader) {
        self.host = host
        self.loader = loader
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
        do {
            try await loader.stopTree(host: host, target: target)
            return .sent(target.count)
        } catch let error as AgentClientError {
            return .failure(error.localizedDescription)
        } catch {
            return .failure(CloudHistoryError.message(error))
        }
    }

    nonisolated func stopPreview(_ target: TreeStopTarget) -> String {
        "Cloud asks the sampler to stop pid \(target.pid) and its children."
    }
}
