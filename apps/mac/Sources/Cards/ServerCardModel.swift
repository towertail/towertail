import Foundation

/// What a `ServerCardView` reads of its node, and the snooze action.
@MainActor
struct ServerCardModel {
    let node: Node?
    let isUpdatingSampler: Bool
    let tag: HostTag?

    private let backend: LocalBackend?

    init(
        nodeID: UUID,
        nodeStore: NodeStore,
        samplerUpdater: SamplerUpdateCoordinator,
        backend: LocalBackend?,
        cloud: CloudSession?
    ) {
        self.node = nodeStore.node(withId: nodeID)
        self.tag = HostTag.tag(forNode: nodeID, in: nodeStore, cloud: cloud)
        self.isUpdatingSampler = samplerUpdater.isUpdating(id: nodeID)
        self.backend = backend
    }

    var isSnoozed: Bool { node?.isSnoozed == true }
    var isFavorite: Bool { node?.favorite == true }

    func snooze(id: UUID, until: Date?) {
        let b = backend
        Task {
            do {
                try await b?.setNodeSnooze(id: id, until: until)
            } catch {
                Logger.shared.warn("snooze failed: \(error.localizedDescription)", category: "servers", hostID: id)
            }
        }
    }
}
