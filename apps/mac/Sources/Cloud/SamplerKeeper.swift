import Foundation
import Observation

/// Restarts a stopped sampler on a Cloud host that Cloud marks as alerted,
/// and runs the update that Cloud orders. It also visits Cloud hosts that
/// run an older sampler than the bundled one, so that they get the update.
@MainActor
final class SamplerKeeper {
    static let revisit: TimeInterval = 600

    private let alerted: @MainActor () -> Set<UUID>
    private let nodes: NodeStore
    private let manifest: SamplerManifest?
    /// The sampler version (version+sha) that the Cloud stream gave for a host.
    private let liveVersion: @MainActor (UUID) -> String?
    private let autoUpdate: @MainActor () -> Bool
    private let connect: CloudInstaller.Connect
    private let upload: CloudInstaller.Upload
    private let binary: CloudInstaller.BinaryLookup
    private let now: () -> Date
    private var lastVisit: [UUID: Date] = [:]
    private var timer: Task<Void, Never>?

    init(
        alerted: @escaping @MainActor () -> Set<UUID>,
        nodes: NodeStore,
        manifest: SamplerManifest?,
        liveVersion: @escaping @MainActor (UUID) -> String? = { _ in nil },
        autoUpdate: @escaping @MainActor () -> Bool = { true },
        connect: @escaping CloudInstaller.Connect = CloudInstaller.sshConnect,
        upload: @escaping CloudInstaller.Upload = CloudInstaller.sshUpload,
        binary: @escaping CloudInstaller.BinaryLookup = { SSHBootstrap.bundledBinary(forTriple: $0) },
        now: @escaping () -> Date = Date.init
    ) {
        self.alerted = alerted
        self.nodes = nodes
        self.manifest = manifest
        self.liveVersion = liveVersion
        self.autoUpdate = autoUpdate
        self.connect = connect
        self.upload = upload
        self.binary = binary
        self.now = now
    }

    convenience init(session: CloudSession, servers: ServerStore, nodes: NodeStore, settings: ServerSettings, manifest: SamplerManifest?) {
        self.init(
            alerted: { session.feed?.alerted ?? [] },
            nodes: nodes,
            manifest: manifest,
            liveVersion: { id in servers.serverVMs.first { $0.id == id }?.samplerVersion },
            autoUpdate: { settings.autoUpdateSamplersEnabled }
        )
    }

    /// Runs when the alerts, the hosts, the versions or the setting change,
    /// and each 10 minutes for the hosts that are not current yet.
    func start() {
        observe()
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.revisit))
                guard let self else { return }
                await self.handle(self.alerted())
            }
        }
    }

    private func observe() {
        let current = withObservationTracking {
            let ids = alerted()
            _ = targets(ids)
            return ids
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        Task { await handle(current) }
    }

    /// One try for each host in each 10 minutes.
    func handle(_ alerted: Set<UUID>) async {
        for node in targets(alerted) {
            if let last = lastVisit[node.id], now().timeIntervalSince(last) < Self.revisit { continue }
            lastVisit[node.id] = now()
            await visit(node)
        }
    }

    /// The Cloud hosts with SSH access that are alerted or not current.
    private func targets(_ alerted: Set<UUID>) -> [Node] {
        nodes.nodes.filter { node in
            guard node.cloud != nil, node.kind == .ssh,
                  node.sshUser?.isEmpty == false, node.sshHost?.isEmpty == false else { return false }
            return alerted.contains(node.id) || isBehind(node)
        }
    }

    /// True when auto-update is on and the host runs an older or an unknown sampler.
    private func isBehind(_ node: Node) -> Bool {
        guard autoUpdate(), let manifest else { return false }
        guard let have = knownVersion(node) else { return true }
        return Self.isOlder(have, than: manifest.version)
    }

    /// The Cloud stream first, then the last `status` over SSH, then the install.
    private func knownVersion(_ node: Node) -> String? {
        let candidates = [liveVersion(node.id), node.cloud?.lastStatus?.version, node.cloud?.samplerVersion]
        return candidates.compactMap { $0 }.first { !$0.isEmpty }
    }

    /// Compares the semver part of `have` ("1.8.0+c0ad739") with `bundled`.
    /// A version that does not parse counts as older.
    nonisolated static func isOlder(_ have: String, than bundled: String) -> Bool {
        let semver = String(have.split(separator: "+", maxSplits: 1).first ?? "")
        if semver == bundled { return false }
        guard let a = numbers(semver), let b = numbers(bundled) else { return true }
        return a.lexicographicallyPrecedes(b)
    }

    nonisolated private static func numbers(_ version: String) -> [Int]? {
        let core = version.hasPrefix("v") ? version.dropFirst() : Substring(version)
        let parts = core.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, !parts.contains(nil) else { return nil }
        return Array((parts.compactMap { $0 } + [0, 0, 0]).prefix(3))
    }

    private func visit(_ node: Node) async {
        let session: any SamplerSession
        do {
            session = try await connect(node)
        } catch {
            Logger.shared.warn("keeper: SSH failed: \(error.localizedDescription)", category: "cloud", hostID: node.id, host: node.displayName)
            return
        }
        let upload = self.upload
        let lifecycle = SamplerLifecycle(session: session, enroller: nil, upload: { try await upload(session, $0) })
        do {
            var status = try await lifecycle.status()
            if !status.running {
                _ = try await lifecycle.restart()
                Logger.shared.info("restarted the sampler on \(node.displayName)", category: "cloud", hostID: node.id, host: node.displayName)
                status = (try? await lifecycle.status()) ?? status
            } else if let error = status.lastError, !error.isEmpty {
                Logger.shared.warn("sampler cannot reach Cloud: \(error)", category: "cloud", hostID: node.id, host: node.displayName)
            }
            save(status, for: node.id)
            try await applyUpdate(status, lifecycle)
        } catch {
            Logger.shared.warn("keeper: \(error.localizedDescription)", category: "cloud", hostID: node.id, host: node.displayName)
        }
        await session.close()
    }

    /// Runs the update when Cloud asks for the version that the app bundles.
    private func applyUpdate(_ status: SamplerStatus, _ lifecycle: SamplerLifecycle) async throws {
        guard autoUpdate(), let want = status.update, !want.isEmpty, let manifest else { return }
        let have = manifest.expectedSamplerField
        guard want == have || have.hasPrefix(want + "+"), status.version != have else { return }
        let triple = try await lifecycle.triple()
        guard let file = binary(triple) else { return }
        try await lifecycle.update(binary: file)
    }

    private func save(_ status: SamplerStatus, for id: UUID) {
        guard var node = nodes.node(withId: id), var link = node.cloud else { return }
        link.lastStatus = status
        node.cloud = link
        nodes.update(node)
    }
}
