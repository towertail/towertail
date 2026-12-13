import Foundation
import Observation

/// Takes the data of Cloud hosts from `/v1/stream`. Hosts without a Cloud
/// link stay on SSH polling.
@MainActor
@Observable
final class CloudFeed {
    private(set) var connected = false
    /// Nodes with an open reachability alert.
    private(set) var alerted: Set<UUID> = []

    @ObservationIgnored private let client: RemoteClient
    @ObservationIgnored private let servers: ServerStore
    @ObservationIgnored private let nodes: NodeStore
    @ObservationIgnored private let viewLease: ViewLeaseController?
    @ObservationIgnored private let released: ReleasedHosts
    @ObservationIgnored private let notifier: CloudAlertPoster?
    @ObservationIgnored private var stream: RemoteStream?
    /// The rules of the cloud. A change on the server fetches them again.
    @ObservationIgnored weak var rules: CloudRules?
    /// Sends the local name and tags of a newly linked host to the cloud.
    @ObservationIgnored weak var hosts: CloudHosts?
    /// Hosts whose first push ran in this session. A failed push (for
    /// example, no admin role) is not sent again until the next launch.
    @ObservationIgnored private var seedSent: Set<UUID> = []
    /// Reachability events since the last connect. They win over the
    /// open alerts, which can be older than the events.
    @ObservationIgnored private var eventAlerts: [UUID: Bool] = [:]
    /// Gets the alert frames for the Alerts tab.
    @ObservationIgnored weak var alertFeed: CloudAlertFeed?
    /// The open alerts of the org. The cards of Cloud hosts follow them.
    @ObservationIgnored private var open = CloudOpenAlerts()
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var refetch: Task<Void, Never>?

    init(client: RemoteClient, servers: ServerStore, nodes: NodeStore, viewLease: ViewLeaseController? = nil, released: ReleasedHosts = ReleasedHosts(), notifier: CloudAlertPoster? = nil) {
        self.notifier = notifier
        self.client = client
        self.released = released
        self.servers = servers
        self.nodes = nodes
        self.viewLease = viewLease
    }

    func start() {
        guard stream == nil else { return }
        stream = client.openStream(
            lease: true,
            onConnect: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.connected = true
                    self.eventAlerts = [:]
                    self.viewLease?.streamDidConnect()
                    await self.syncNodes()
                    await self.loadAlerts()
                }
            },
            onDisconnect: { [weak self] in
                Task { @MainActor in self?.connected = false }
            },
            onMessage: { [weak self] raw in
                Task { @MainActor in self?.handle(raw) }
            }
        )
    }

    func stop() {
        stream?.cancel()
        stream = nil
        connected = false
        expiry?.cancel()
        refetch?.cancel()
        // Without the feed no data comes, so the stale check takes over.
        for vm in servers.serverVMs where vm.liveSource == .cloud { vm.liveSource = .poll }
        for vm in servers.serverVMs { vm.applyCloudAlerts(nil) }
    }

    /// Sends a `view` frame. The stream drops it when there is no connection.
    func send(_ view: LiveView) {
        guard let stream else { return }
        Task { await stream.send(view) }
    }

    /// Adds hosts that only Cloud knows. Links the SSH hosts that a sign-out
    /// released and that Cloud still holds. Removes the Cloud link of hosts that Cloud dropped.
    func syncNodes() async {
        let remote: [RemoteNode]
        do {
            remote = try await client.listNodes()
        } catch {
            Logger.shared.warn("cloud: node list failed: \(error)", category: "cloud")
            return
        }
        let remoteIDs = Set(remote.map(\.id))
        for r in remote where nodes.node(withId: r.id) == nil {
            nodes.add(Node(id: r.id, displayName: r.displayName, kind: .cloud, cloud: CloudLink(enrolledAt: Date())))
        }
        let freed = released.ids
        var relinked: Set<UUID> = []
        for r in remote where r.enabled && freed.contains(r.id) {
            guard var node = nodes.node(withId: r.id), node.kind == .ssh, node.cloud == nil else { continue }
            node.cloud = CloudLink(enrolledAt: Date())
            nodes.update(node)
            relinked.insert(r.id)
        }
        released.retain(remoteIDs.subtracting(relinked))
        for r in remote { take(r) }
        for node in nodes.nodes where node.isCloud && !remoteIDs.contains(node.id) {
            Logger.shared.info("cloud: host removed in Cloud", category: "cloud", hostID: node.id, host: node.displayName)
            if node.kind == .cloud {
                nodes.remove(id: node.id)
            } else {
                var local = node
                local.cloud = nil
                nodes.update(local)
            }
        }
    }

    func handle(_ raw: String) {
        switch StreamMessage.decode(raw) {
        case .sample(let id, let sample):
            guard nodes.node(withId: id)?.isCloud == true else { return }
            servers.ingest(sample, for: id)
        case .summary(let id, let summary):
            guard nodes.node(withId: id)?.isCloud == true else { return }
            servers.ingest(summary: summary, for: id)
        case .detail(let id, let tab, let detail):
            guard nodes.node(withId: id)?.isCloud == true else { return }
            servers.apply(detail: detail, tab: tab, for: id)
        case .event(let event):
            postIfNotify(event)
            alertFeed?.publish(.event(event), node: event.nodeId)
            if let node = self.open.apply(event) {
                publishCardAlerts(nodes: [node])
                refetchSoon()
            }
            guard event.metric == "reachability" else { return }
            if nodes.node(withId: event.nodeId)?.isCloud == true { servers.apply(reachability: event) }
            let open = event.tint == "critical"
            eventAlerts[event.nodeId] = open
            if open { alerted.insert(event.nodeId) } else { alerted.remove(event.nodeId) }
        case .nodeUpdated(let remote):
            guard nodes.node(withId: remote.id)?.isCloud == true else { return }
            rules?.refreshSoon()
            take(remote)
        case .hello:
            rules?.refreshSoon()
            // The server runs in lease mode: no data comes while no view is open.
            for vm in servers.serverVMs where nodes.node(withId: vm.id)?.isCloud == true {
                vm.liveSource = .cloud
            }
        case .lease(let notice):
            if notice.isLimit { viewLease?.didReceiveLimit() }
        case .alertUpdated(let alert):
            if alert.isSilenced() { notifier?.withdrawCloud(alertId: alert.id) }
            alertFeed?.publish(.updated(alert), node: alert.nodeId)
            if let node = open.apply(alert) { publishCardAlerts(nodes: [node]) }
        case .settingsUpdated:
            rules?.refreshSoon()
        case .diskScan, .cleanupPlan, .cleanupOrder, .other:
            break
        }
    }

    /// The cloud holds the settings of a Cloud host. The local node follows it.
    /// Before the first sync of a link, the local name and tags go to the
    /// cloud once where the cloud has none.
    private func take(_ remote: RemoteNode) {
        guard let node = nodes.node(withId: remote.id), node.isCloud else { return }
        var next = node
        if node.cloud?.seeded == true {
            next.takeCloud(remote)
        } else {
            var seeded = remote
            seeded.cloudFields = node.seedFields(from: remote)
            next.takeCloud(seeded)
            if seeded.cloudFields == remote.cloudFields {
                next.cloud?.seeded = true
            } else if !seedSent.contains(node.id) {
                seedSent.insert(node.id)
                Task { await push(seeded.cloudFields, for: node.id) }
            }
        }
        if next != node { nodes.update(next) }
    }

    private func push(_ fields: CloudHostFields, for id: UUID) async {
        guard let hosts else { return }
        do {
            try await hosts.save(fields, for: id)
            guard var node = nodes.node(withId: id) else { return }
            node.cloud?.seeded = true
            nodes.update(node)
        } catch {
            Logger.shared.warn("cloud: local tags not sent: \(error)", category: "cloud", hostID: id)
        }
    }

    /// The apps run no rules for cloud hosts. They show what the server says to show.
    private func postIfNotify(_ event: StreamEvent) {
        guard event.notify == true, let node = nodes.node(withId: event.nodeId), node.isCloud else { return }
        notifier?.postCloud(event: event, hostName: node.displayName)
    }

    /// Seeds `alerted` and the open alerts of the cards with the alerts
    /// that opened before the connection.
    private func loadAlerts() async {
        guard let list = try? await client.openAlerts() else { return }
        var ids = Set(list.filter { $0.metric == "reachability" && $0.tint == "critical" }.map(\.nodeId))
        for (id, isOpen) in eventAlerts {
            if isOpen { ids.insert(id) } else { ids.remove(id) }
        }
        alerted = ids
        open.replace(list)
        publishCardAlerts(nodes: nil)
    }

    /// Loads the open list again after a burst of events, for the values of new alerts.
    private func refetchSoon() {
        refetch?.cancel()
        refetch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.loadAlerts()
        }
    }

    /// Gives each Cloud host its open alerts. Nil `nodes` means all hosts.
    private func publishCardAlerts(nodes ids: Set<UUID>?) {
        let now = Date()
        for vm in servers.serverVMs where ids?.contains(vm.id) ?? true {
            if nodes.node(withId: vm.id)?.isCloud == true {
                vm.applyCloudAlerts(open.alerts(for: vm.id), now: now)
            } else if vm.cloudAlerts != nil {
                vm.applyCloudAlerts(nil)
            }
        }
        scheduleExpiry(now: now)
    }

    /// A snooze that ends tints the card again.
    private func scheduleExpiry(now: Date) {
        expiry?.cancel()
        guard let at = open.nextExpiry(after: now) else { return }
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow) + 0.5))
            guard !Task.isCancelled else { return }
            self?.publishCardAlerts(nodes: nil)
        }
    }
}
