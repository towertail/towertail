import Foundation

/// Wraps today's in-process collector stack — RealCollector, ServerStore,
/// NodeStore, HistoryStore, ThresholdNotifier, SamplerUpdateCoordinator,
/// SystemReachabilityMonitor — behind the `Backend` protocol. Behavior
/// is identical to the pre-refactor `AppEnvironment`: the split is
/// structural, not functional.
@MainActor
final class LocalBackend: Backend {
    let servers: ServerStore
    let nodes: NodeStore
    let clientSettings: ClientSettings
    let serverSettings: ServerSettings
    let samplerUpdater: SamplerUpdateCoordinator
    let diskScans: DiskScanStore

    let history: HistoryStore
    /// Gives the history loader of Cloud hosts while signed in.
    weak var cloud: CloudSession? {
        didSet { collector.cloudRules = cloud }
    }
    var cloudHistory: (any CloudHistoryLoader)? { cloud?.history }
    let collector: RealCollector
    let notifier: ThresholdNotifier
    let reachability: SystemReachabilityMonitor

    private var task: Task<Void, Never>?

    init(settingsURL: URL = SettingsPersistence.defaultURL(), historyURL: URL = HistoryStore.defaultURL()) {
        let clientSettings = ClientSettings(url: settingsURL)
        let serverSettings = ServerSettings(url: settingsURL)
        let nodeStore = NodeStore.loadFromDisk(url: settingsURL)
        let history = HistoryStore(url: historyURL)
        self.clientSettings = clientSettings
        self.serverSettings = serverSettings
        self.nodes = nodeStore
        self.history = history
        self.diskScans = DiskScanStore(url: historyURL)
        HostKeyTrust.bind(store: nodeStore)

        let servers = ServerStore(
            history: history,
            nodeLookup: { [weak nodeStore] id in nodeStore?.node(withId: id) }
        )
        self.servers = servers

        let manifest = SamplerManifestLoader.load()
        let updater = SamplerUpdateCoordinator(manifest: manifest)
        self.samplerUpdater = updater

        let reachability = SystemReachabilityMonitor(settings: serverSettings)
        self.reachability = reachability

        self.collector = RealCollector(
            nodeStore: nodeStore,
            settings: serverSettings,
            samplerUpdater: updater,
            reachability: reachability
        )
        let notifier = ThresholdNotifier(settings: serverSettings, reachability: reachability)
        self.notifier = notifier
        servers.notifier = notifier
        servers.traceRecorder = AgentTraceRecorder { [weak nodeStore] id in
            makeAgentHostClient(for: nodeStore?.node(withId: id), cloud: nil)
        }

        let expected = manifest?.expectedSamplerField ?? "(none)"
        Logger.shared.info(
            "app: launch",
            category: "lifecycle",
            kv: [
                "nodes": String(nodeStore.nodes.count),
                "bundled_sampler": expected,
                "auto_update": String(serverSettings.autoUpdateSamplersEnabled),
            ]
        )
    }

    func start() {
        guard task == nil else { return }
        Logger.shared.info("collector: starting", category: "lifecycle")
        let collector = self.collector
        let servers = self.servers
        reachability.start()
        notifier.start()
        task = Task.detached(priority: .utility) {
            await collector.run(sink: servers)
        }
        // The first loads of the charts come before the cleanup.
        Task { [history] in
            try? await Task.sleep(for: .seconds(60))
            history.removeOldRows()
        }
    }

    func stop() {
        Logger.shared.info("collector: stopping", category: "lifecycle")
        task?.cancel()
        task = nil
        reachability.stop()
    }

    // MARK: - Node CRUD

    func addNode(_ node: Node) async throws {
        nodes.add(node)
    }

    func addNodes(_ newNodes: [Node]) async throws {
        nodes.addMany(newNodes)
    }

    func updateNode(_ node: Node) async throws {
        nodes.update(node)
    }

    func removeNode(id: UUID) async throws {
        nodes.remove(id: id)
        history.deleteNode(nodeID: id)
        diskScans.removeAll(nodeID: id)
    }

    /// A Cloud host keeps "Monitor this server" in the cloud.
    func setNodeEnabled(id: UUID, enabled: Bool) async throws {
        guard let node = nodes.node(withId: id), node.isCloud else {
            nodes.setEnabled(id: id, enabled: enabled)
            return
        }
        guard let hosts = cloud?.hosts else { throw CloudHostError.signedOut }
        var fields = node.cloudFields
        fields.enabled = enabled
        try await hosts.save(fields, for: id)
    }

    /// A Cloud host keeps its snooze in the cloud, so every Mac and the web see it.
    func setNodeSnooze(id: UUID, until: Date?) async throws {
        guard nodes.node(withId: id)?.isCloud == true else {
            nodes.setSnooze(id: id, until: until)
            return
        }
        guard let hosts = cloud?.hosts else { throw CloudHostError.signedOut }
        try await hosts.snooze(id, until: until)
    }

    func setNodeFavorite(id: UUID, favorite: Bool) async throws {
        nodes.setFavorite(id: id, favorite: favorite)
    }

    func respawnPacer(id: UUID) async {
        collector.respawnPacer(id: id)
    }

    func diskScanner(for node: Node) -> any DiskScanner {
        let updater = samplerUpdater
        let settings = serverSettings
        return makeDiskScanner(for: node, cloud: diskCloud(for: node), prepareSSH: { node, versionOutput in
            let enabled = await settings.autoUpdateSamplersEnabled
            try await updater.prepareForScan(node: node, versionOutput: versionOutput, enabled: enabled)
        })
    }

    /// A Cloud host keeps its disk data in Cloud while the user is signed in.
    func diskCloud(for node: Node) -> DiskCloud? {
        guard node.isCloud, let cloud, let client = cloud.client else { return nil }
        return DiskCloud(client: client, scanJobs: cloud.scanJobs, planFeed: cloud.cleanupPlanFeed)
    }

    func updateServerSettings(_ settings: ServerSettings) async throws {
        // ServerSettings is already the canonical @Observable — Local
        // callers mutate it directly and call persist(). This method
        // exists for protocol symmetry with Remote, which will POST the
        // payload to the server and refresh its local copy on success.
        settings.persist()
    }
}
