import Foundation

enum CloudHostError: LocalizedError, Equatable {
    case signedOut

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to Cloud to change this host."
        }
    }
}

/// The node routes of the cloud that change a Cloud host.
@MainActor
protocol CloudNodeAPI: AnyObject {
    func snoozeNode(id: UUID, until: Date?) async throws -> RemoteNode
}

extension RemoteClient: CloudNodeAPI {}

/// Changes Cloud hosts through the cloud. The cloud holds the value, and
/// the reply of the cloud goes onto the local node.
@MainActor
final class CloudHosts {
    private let api: any CloudNodeAPI
    private let nodes: NodeStore

    init(api: any CloudNodeAPI, nodes: NodeStore) {
        self.api = api
        self.nodes = nodes
    }

    /// Sets or clears (nil) the snooze of the host.
    func snooze(_ id: UUID, until: Date?) async throws {
        let saved = try await api.snoozeNode(id: id, until: until)
        nodes.setSnooze(id: id, until: saved.snoozedUntil)
    }
}
