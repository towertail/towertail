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

/// The local and the cloud form of a host both hold these fields.
protocol CloudHostFieldsHolder {
    var displayName: String { get set }
    var tags: [String] { get set }
    var enabled: Bool { get set }
    var iconOnWarn: Bool { get set }
    var iconOnCritical: Bool { get set }
    var notifyOnWarn: Bool { get set }
    var notifyOnCritical: Bool { get set }
}

extension Node: CloudHostFieldsHolder {}
extension RemoteNode: CloudHostFieldsHolder {}

extension CloudHostFieldsHolder {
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

/// Changes Cloud hosts through the cloud. The cloud holds the value, and
/// the reply of the cloud goes onto the local node.
@MainActor
final class CloudHosts {
    private let client: RemoteClient
    private let nodes: NodeStore

    init(client: RemoteClient, nodes: NodeStore) {
        self.client = client
        self.nodes = nodes
    }

    /// Saves the fields to the cloud node. It needs the admin role.
    @discardableResult
    func save(_ fields: CloudHostFields, for id: UUID) async throws -> RemoteNode {
        let saved = try await client.changeNode(id: id) { $0.cloudFields = fields }
        guard var node = nodes.node(withId: id) else { return saved }
        node.takeCloud(saved)
        nodes.update(node)
        return saved
    }

    /// Sets or clears (nil) the snooze of the host.
    func snooze(_ id: UUID, until: Date?) async throws {
        let saved = try await client.snoozeNode(id: id, until: until)
        nodes.setSnooze(id: id, until: saved.snoozedUntil)
    }
}
