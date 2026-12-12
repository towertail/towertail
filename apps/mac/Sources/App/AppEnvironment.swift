import Foundation
import SwiftUI

/// Thin shell around a `Backend` implementation. Exposes accessors so
/// existing `@Environment(...)` injection sites don't have to go through
/// `env.backend.servers` at every callsite. The backend owns all
/// construction and lifecycle.
@MainActor
final class AppEnvironment {
    let backend: any Backend
    let updater = Updater()
    /// The Cloud account and data path. Nil in remote mode.
    let cloud: CloudSession?
    /// Installs samplers that report to Cloud. Nil in remote mode.
    let installer: CloudInstaller?
    /// Moves hosts back to SSH and deletes the Cloud account. Nil in remote mode.
    let exit: CloudExit?
    /// Restarts stopped samplers of Cloud hosts and keeps them current. Nil in remote mode.
    let keeper: SamplerKeeper?
    /// Moves SSH hosts that exist already to Cloud. Nil in remote mode.
    let move: CloudMove?
    /// Moves the local rules of this Mac to the cloud. Nil in remote mode.
    let rulesMove: CloudRulesMove?

    /// Remote mode is a developer override. It needs the env vars
    /// `TOWERTAIL_REMOTE_URL` and `TOWERTAIL_REMOTE_TOKEN` and a debug
    /// build. Else the app runs in .local mode with the Cloud account.
    static var defaultMode: BackendMode {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["TOWERTAIL_REMOTE_URL"] != nil, env["TOWERTAIL_REMOTE_TOKEN"] != nil {
            return .remote
        }
        #endif
        return .local
    }

    /// The lease of the Cloud stream, or of the remote backend.
    var viewLease: ViewLeaseController? {
        cloud?.viewLease ?? (backend as? RemoteBackend)?.viewLease
    }

    var store: ServerStore { backend.servers }
    var nodeStore: NodeStore { backend.nodes }
    var clientSettings: ClientSettings { backend.clientSettings }
    var serverSettings: ServerSettings { backend.serverSettings }
    var samplerUpdater: SamplerUpdateCoordinator { backend.samplerUpdater }

    init(mode: BackendMode = AppEnvironment.defaultMode) {
        switch mode {
        case .local:
            let local = LocalBackend()
            self.backend = local
            let cloud = Self.makeCloud(backend: local)
            local.cloud = cloud
            self.cloud = cloud
            let installer = CloudInstaller(
                session: cloud, servers: local.servers, nodes: local.nodes, settings: local.serverSettings
            )
            self.installer = installer
            self.exit = CloudExit(account: cloud.account, installer: installer, nodes: local.nodes)
            self.keeper = SamplerKeeper(
                session: cloud, servers: local.servers, nodes: local.nodes,
                settings: local.serverSettings, manifest: SamplerManifestLoader.load()
            )
            self.move = CloudMove(session: cloud, installer: installer, nodes: local.nodes)
            self.rulesMove = CloudRulesMove(session: cloud, settings: local.serverSettings, nodes: local.nodes)
        case .remote:
            let env = ProcessInfo.processInfo.environment
            guard
                let raw = env["TOWERTAIL_REMOTE_URL"],
                let url = URL(string: raw),
                let token = env["TOWERTAIL_REMOTE_TOKEN"]
            else {
                Logger.shared.warn(
                    "remote: env missing — falling back to local",
                    category: "lifecycle"
                )
                self.backend = LocalBackend()
                self.cloud = nil
                self.installer = nil
                self.exit = nil
                self.keeper = nil
                self.move = nil
                self.rulesMove = nil
                return
            }
            self.backend = RemoteBackend(endpoint: url, token: token)
            self.cloud = nil
            self.installer = nil
            self.exit = nil
            self.keeper = nil
            self.move = nil
            self.rulesMove = nil
        }
    }

    private static func makeCloud(backend: LocalBackend) -> CloudSession {
        let endpoint = CloudAccount.configuredEndpoint()
        let account = CloudAccount(
            endpoint: endpoint,
            keychain: CloudKeychain(),
            client: CloudAuthClient(endpoint: endpoint)
        )
        return CloudSession(account: account, backend: backend)
    }

    func start() {
        backend.start()
        updater.start()
        cloud?.viewLease.startObservingSleep()
        keeper?.start()
        if let account = cloud?.account {
            Task { await account.restore() }
        }
        let settings = serverSettings
        store.startStaleWatchdog { settings.pollingInterval(for: $0) }
    }
    func stop() {
        store.stopStaleWatchdog()
        backend.stop()
    }
}
