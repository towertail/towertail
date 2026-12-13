import XCTest
@testable import Towertail

private final class CountingInvoker: SamplerInvoker, @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [UUID] = []

    var calledIDs: [UUID] { lock.withLock { ids } }

    func invokeOnce(node: Node) async throws -> Sample {
        lock.withLock { ids.append(node.id) }
        return makeSample(cpuPct: 10, memFrac: 0.2, diskFrac: 0.3)
    }
}

@MainActor
final class RealCollectorTests: XCTestCase {
    func testCollectorSkipsCloudNodes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-collector-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("settings.json")

        let ssh = Node(displayName: "ssh-only", kind: .ssh, sshUser: "u", sshHost: "h")
        let linked = Node(displayName: "linked", kind: .ssh, sshUser: "u", sshHost: "h2",
                          cloud: CloudLink(enrolledAt: Date()))
        let cloudOnly = Node(displayName: "cloud-only", kind: .cloud)
        let store = NodeStore(nodes: [ssh, linked, cloudOnly], url: url)
        let invoker = CountingInvoker()
        let collector = RealCollector(
            nodeStore: store,
            settings: ServerSettings(url: url),
            invokerFactory: { _ in invoker }
        )
        let sink = ServerStore()

        let run = Task.detached { await collector.run(sink: sink) }
        try await waitFor(timeout: 10) { !invoker.calledIDs.isEmpty }
        try await Task.sleep(nanoseconds: 300_000_000)
        run.cancel()

        XCTAssertEqual(invoker.calledIDs, [ssh.id])
        XCTAssertEqual(sink.serverVMs.count, 3, "each node still gets a view model")
    }

    // MARK: - Cloud rules

    private final class FakeCloudRules: CloudRulesSource {
        var byNode: [UUID: RemoteEffectiveRules] = [:]
        func effective(for nodeID: UUID) -> RemoteEffectiveRules? { byNode[nodeID] }
    }

    private func makeSettings(cpuWarn: Double) -> ServerSettings {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tt-collector-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("settings.json")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings = ServerSettings(url: url)
        var t = settings.thresholds
        t.cpuWarn = cpuWarn
        t.cpuCritical = max(cpuWarn, t.cpuCritical)
        settings.thresholds = t
        return settings
    }

    private func cloudRules() -> RemoteEffectiveRules {
        var t = MetricThresholds.defaults
        t.cpuWarn = 0.8
        t.cpuCritical = 0.95
        var alerts = AlertRules.defaults
        alerts.cpu = AlertRule(sustainSeconds: 77, notify: .critical)
        return RemoteEffectiveRules(thresholds: t, alerts: alerts, muted: MutedSignals([.disk], long: true),
                                    ignore: ["backup"])
    }

    func testCloudHostUsesCloudRules() {
        let cloud = Node(displayName: "cloud", kind: .ssh, sshUser: "u", sshHost: "c", cloud: CloudLink(enrolledAt: Date()))
        let ssh = Node(displayName: "ssh", kind: .ssh, sshUser: "u", sshHost: "s")
        let settings = makeSettings(cpuWarn: 0.5)
        let source = FakeCloudRules()
        source.byNode[cloud.id] = cloudRules()
        source.byNode[ssh.id] = cloudRules()
        let store = ServerStore()
        RealCollector.syncViewModels(for: [cloud, ssh], store: store, settings: settings, cloud: source)
        let cloudVM = store.serverVMs.first { $0.id == cloud.id }
        let sshVM = store.serverVMs.first { $0.id == ssh.id }
        XCTAssertEqual(cloudVM?.thresholds.cpuWarn, 0.8)
        XCTAssertEqual(cloudVM?.alertRules.cpu.sustainSeconds, 77)
        XCTAssertEqual(cloudVM?.mutedSignals, MutedSignals([.disk], long: true))
        XCTAssertEqual(cloudVM?.longProcRule.notify, .off, "a muted long-running alert does not notify")
        XCTAssertEqual(cloudVM?.ignoredProcs, ["backup"])
        XCTAssertEqual(sshVM?.thresholds.cpuWarn, 0.5, "an SSH host keeps the local rules")
        XCTAssertNotEqual(sshVM?.alertRules.cpu.sustainSeconds, 77)
    }

    func testCloudRulesChangeReachesExistingViewModel() {
        let cloud = Node(displayName: "cloud", kind: .ssh, sshUser: "u", sshHost: "c", cloud: CloudLink(enrolledAt: Date()))
        let settings = makeSettings(cpuWarn: 0.5)
        let source = FakeCloudRules()
        let store = ServerStore()
        RealCollector.syncViewModels(for: [cloud], store: store, settings: settings, cloud: source)
        XCTAssertEqual(store.serverVMs.first?.thresholds.cpuWarn, 0.5, "no cloud rules yet")
        source.byNode[cloud.id] = cloudRules()
        RealCollector.syncViewModels(for: [cloud], store: store, settings: settings, cloud: source)
        XCTAssertEqual(store.serverVMs.first?.thresholds.cpuWarn, 0.8)
    }

    func testCloudHostWithoutRulesHasNoLocalTint() throws {
        let cloud = Node(displayName: "cloud", kind: .ssh, sshUser: "u", sshHost: "c", cloud: CloudLink(enrolledAt: Date()))
        let ssh = Node(displayName: "ssh", kind: .ssh, sshUser: "u", sshHost: "s")
        let settings = makeSettings(cpuWarn: 0.5)
        var rules = AlertRules.defaults
        rules.cpu.sustainSeconds = 0
        settings.alertRules = rules
        let source = FakeCloudRules()
        let store = ServerStore()
        RealCollector.syncViewModels(for: [cloud, ssh], store: store, settings: settings, cloud: source)
        let cloudVM = try XCTUnwrap(store.serverVMs.first { $0.id == cloud.id })
        let sshVM = try XCTUnwrap(store.serverVMs.first { $0.id == ssh.id })
        XCTAssertTrue(cloudVM.awaitsCloudRules)
        XCTAssertFalse(sshVM.awaitsCloudRules)
        for vm in [cloudVM, sshVM] { vm.ingest(makeSample(cpuPct: 99, memFrac: 0.1, diskFrac: 0.1)) }
        XCTAssertEqual(cloudVM.tint(for: .cpu), .nominal, "no tint from the local rules")
        XCTAssertEqual(cloudVM.alertLevel, .nominal)
        XCTAssertEqual(cloudVM.state, .online)
        XCTAssertEqual(sshVM.tint(for: .cpu), .critical, "an SSH host keeps the local rules")

        RealCollector.syncViewModels(for: [cloud, ssh], store: store, settings: settings, cloud: nil)
        XCTAssertTrue(cloudVM.awaitsCloudRules, "no rules source also waits")

        var r = cloudRules()
        r.alerts.cpu.sustainSeconds = 0
        source.byNode[cloud.id] = r
        RealCollector.syncViewModels(for: [cloud, ssh], store: store, settings: settings, cloud: source)
        XCTAssertFalse(cloudVM.awaitsCloudRules)
        cloudVM.ingest(makeSample(cpuPct: 99, memFrac: 0.1, diskFrac: 0.1))
        XCTAssertEqual(cloudVM.tint(for: .cpu), .critical, "the rules of the cloud tint")
    }

    func testMovingHostToCloudDeletesLocalRows() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tt-move-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let history = HistoryStore(url: url)
        var node = Node(displayName: "web", kind: .ssh, sshUser: "u", sshHost: "w")
        let other = Node(displayName: "db", kind: .ssh, sshUser: "u", sshHost: "d")
        let now = Date()
        for id in [node.id, other.id] {
            history.append(nodeID: id, point: HistoryPoint(t: now, cpu: 0.5, mem: 0.2, disk: 0.3, net: 0, rxMBps: 0, txMBps: 0))
            history.appendProcs(nodeID: id, t: now, root: false, items: [ProcSample(pid: 1, name: "a", cmd: "a", cpuPct: 1, rss: 1)])
        }
        let settings = makeSettings(cpuWarn: 0.5)
        let nodes = NodeStore(nodes: [node, other], url: url.deletingPathExtension().appendingPathExtension("json"))
        let store = ServerStore(history: history, nodeLookup: { nodes.node(withId: $0) })
        RealCollector.syncViewModels(for: nodes.nodes, store: store, settings: settings)
        XCTAssertEqual(history.loadRecent(nodeID: node.id).count, 1, "an SSH host keeps its rows")

        node.cloud = CloudLink(enrolledAt: Date())
        nodes.update(node)
        RealCollector.syncViewModels(for: nodes.nodes, store: store, settings: settings)
        XCTAssertTrue(history.loadRecent(nodeID: node.id).isEmpty)
        XCTAssertTrue(history.loadRecentProcs(nodeID: node.id).isEmpty)
        XCTAssertEqual(history.loadRecent(nodeID: other.id).count, 1, "other hosts keep their rows")
        XCTAssertEqual(history.loadRecentProcs(nodeID: other.id).count, 1)
    }
}
