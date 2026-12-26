import Foundation
import SwiftUI

/// Builds the objects of the app and gives them to the scenes.
@MainActor
final class AppEnvironment {
    let backend: LocalBackend
    let updater = Updater()
    /// The Cloud account and data path.
    let cloud: CloudSession
    /// Installs samplers that report to Cloud.
    let installer: CloudInstaller
    /// Moves hosts back to SSH and deletes the Cloud account.
    let exit: CloudExit
    /// Restarts stopped samplers of Cloud hosts and keeps them current.
    let keeper: SamplerKeeper
    /// Moves SSH hosts that exist already to Cloud.
    let move: CloudMove
    /// Moves the local rules of this Mac to the cloud.
    let rulesMove: CloudRulesMove

    var viewLease: ViewLeaseController { cloud.viewLease }
    var store: ServerStore { backend.servers }
    var nodeStore: NodeStore { backend.nodes }
    var clientSettings: ClientSettings { backend.clientSettings }
    var serverSettings: ServerSettings { backend.serverSettings }
    var samplerUpdater: SamplerUpdateCoordinator { backend.samplerUpdater }

    init() {
        let backend = LocalBackend()
        let endpoint = CloudAccount.configuredEndpoint()
        let account = CloudAccount(
            endpoint: endpoint, keychain: CloudKeychain(), client: CloudAuthClient(endpoint: endpoint)
        )
        let cloud = CloudSession(account: account, backend: backend)
        backend.cloud = cloud
        let installer = CloudInstaller(
            session: cloud, servers: backend.servers, nodes: backend.nodes, settings: backend.serverSettings
        )
        self.backend = backend
        self.cloud = cloud
        self.installer = installer
        exit = CloudExit(account: account, installer: installer, nodes: backend.nodes)
        keeper = SamplerKeeper(
            session: cloud, servers: backend.servers, nodes: backend.nodes,
            settings: backend.serverSettings, manifest: SamplerManifestLoader.load()
        )
        move = CloudMove(session: cloud, installer: installer, nodes: backend.nodes)
        rulesMove = CloudRulesMove(session: cloud, settings: backend.serverSettings, nodes: backend.nodes)
    }

    func start() {
        backend.start()
        updater.start()
        viewLease.startObservingSleep()
        keeper.start()
        let account = cloud.account
        Task { await account.restore() }
        let settings = serverSettings
        store.startStaleWatchdog { settings.pollingInterval(for: $0) }
    }
}
