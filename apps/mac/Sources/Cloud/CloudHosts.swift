import Foundation

enum CloudHostError: LocalizedError, Equatable {
    case signedOut

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Sign in to Cloud to change this host."
        }
    }
}

/// The settings of a Cloud host that the cloud holds. Favorite stays on each Mac.
struct CloudHostFields: Equatable, Sendable {
    var displayName: String
    var tags: [String]
    var enabled: Bool
    var iconOnWarn: Bool
    var iconOnCritical: Bool
    var notifyOnWarn: Bool
    var notifyOnCritical: Bool
}

extension Node {
    var cloudFields: CloudHostFields {
        get {
            CloudHostFields(
                displayName: displayName, tags: tags, enabled: enabled,
                iconOnWarn: iconOnWarn, iconOnCritical: iconOnCritical,
                notifyOnWarn: notifyOnWarn, notifyOnCritical: notifyOnCritical
            )
        }
        set {
            displayName = newValue.displayName
            tags = newValue.tags
            enabled = newValue.enabled
            iconOnWarn = newValue.iconOnWarn
            iconOnCritical = newValue.iconOnCritical
            notifyOnWarn = newValue.notifyOnWarn
            notifyOnCritical = newValue.notifyOnCritical
        }
    }
}

extension Node {
    /// The fields of the cloud, with the local name and tags where the cloud
    /// has none. A new enrollment has no tags, and they must not replace the
    /// local tags. The flags always have a value in the cloud.
    func seedFields(from remote: RemoteNode) -> CloudHostFields {
        var fields = remote.cloudFields
        if remote.tags.isEmpty { fields.tags = tags }
        if remote.displayName.trimmingCharacters(in: .whitespaces).isEmpty { fields.displayName = displayName }
        return fields
    }
}

extension RemoteNode {
    var cloudFields: CloudHostFields {
        get {
            CloudHostFields(
                displayName: displayName, tags: tags, enabled: enabled,
                iconOnWarn: iconOnWarn, iconOnCritical: iconOnCritical,
                notifyOnWarn: notifyOnWarn, notifyOnCritical: notifyOnCritical
            )
        }
        set {
            displayName = newValue.displayName
            tags = newValue.tags
            enabled = newValue.enabled
            iconOnWarn = newValue.iconOnWarn
            iconOnCritical = newValue.iconOnCritical
            notifyOnWarn = newValue.notifyOnWarn
            notifyOnCritical = newValue.notifyOnCritical
        }
    }
}

/// The node routes of the cloud that change a Cloud host.
@MainActor
protocol CloudNodeAPI: AnyObject {
    func getNode(id: UUID) async throws -> RemoteNode
    func updateNode(_ node: RemoteNode) async throws -> RemoteNode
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

    /// Saves the fields to the cloud node. `PUT /v1/nodes/:id` replaces the
    /// full node and needs the admin role, so it reads the node first and
    /// changes only these fields.
    @discardableResult
    func save(_ fields: CloudHostFields, for id: UUID) async throws -> RemoteNode {
        var remote = try await api.getNode(id: id)
        remote.cloudFields = fields
        // An origin in the body marks a change of the rules. This is no rules change.
        remote.rulesOrigin = nil
        let saved = try await api.updateNode(remote)
        guard var node = nodes.node(withId: id) else { return saved }
        node.takeCloud(saved)
        nodes.update(node)
        return saved
    }

    /// Sets or clears (nil) the snooze of the host.
    func snooze(_ id: UUID, until: Date?) async throws {
        let saved = try await api.snoozeNode(id: id, until: until)
        nodes.setSnooze(id: id, until: saved.snoozedUntil)
    }
}
