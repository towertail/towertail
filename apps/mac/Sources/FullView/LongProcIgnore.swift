import Foundation

/// The rule edits of the cloud that an ignore needs.
@MainActor
protocol CloudIgnoreRules: CloudRulesSource {
    func ignore(_ name: String, host nodeID: UUID) async throws
    func ignoreOnAllHosts(_ name: String) async throws
}

extension CloudRules: CloudIgnoreRules {}

/// Adds a process name to an ignore list, saves it and pushes the new list
/// to each host at once. A Cloud host writes the rules of the cloud: the
/// host rules, or the org rule for all hosts. Other hosts write the local
/// lists through the backend.
@MainActor
struct LongProcIgnore {
    enum Scope {
        case allHosts
        case host(UUID)
    }

    let settings: ServerSettings
    let nodes: NodeStore
    let servers: ServerStore
    let backend: (any Backend)?
    /// The rules of the cloud. Nil when no Cloud account is signed in.
    var cloud: (any CloudIgnoreRules)? = nil

    /// `source` is the host where the user picked the process. It selects
    /// the cloud or the local lists for the `allHosts` scope.
    func ignore(_ name: String, on scope: Scope, from source: UUID? = nil) async throws {
        defer { applyRules() }
        var hostID = source
        if case .host(let id) = scope { hostID = id }
        if let hostID, nodes.node(withId: hostID)?.isCloud == true {
            guard let cloud else { throw CloudHostError.signedOut }
            switch scope {
            case .allHosts: try await cloud.ignoreOnAllHosts(name)
            case .host(let id): try await cloud.ignore(name, host: id)
            }
            return
        }
        switch scope {
        case .allHosts:
            guard !settings.longProc.ignoreSet().contains(name.lowercased()) else { return }
            settings.longProc.ignore.append(name)
            if let backend { try await backend.updateServerSettings(settings) } else { settings.persist() }
        case .host(let id):
            guard var node = nodes.node(withId: id),
                  !Set(node.ignoredProcs.map { $0.lowercased() }).contains(name.lowercased())
            else { return }
            node.ignoredProcs.append(name)
            if let backend { try await backend.updateNode(node) } else { nodes.update(node) }
        }
    }

    private func applyRules() {
        for vm in servers.serverVMs {
            guard let node = nodes.node(withId: vm.id) else { continue }
            if node.isCloud {
                if let rules = cloud?.effective(for: vm.id) { vm.applyCloudRules(rules) }
            } else {
                vm.applyLongProc(node: node, global: settings.longProc)
            }
        }
    }
}
