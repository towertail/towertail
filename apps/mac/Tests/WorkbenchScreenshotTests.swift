import AppKit
import SwiftUI
import XCTest
@testable import Towertail

/// Renders the host workbench to PNG files for a visual check.
/// Runs only when TT_SCREENSHOT_DIR is set (pass TEST_RUNNER_TT_SCREENSHOT_DIR to xcodebuild).
@MainActor
final class WorkbenchScreenshotTests: XCTestCase {
    private var dir: URL!
    private var settingsURL: URL!

    override func setUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["TT_SCREENSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("TT_SCREENSHOT_DIR is not set")
        }
        dir = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        settingsURL = FileManager.default.temporaryDirectory.appendingPathComponent("tt-wb-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        if let settingsURL { try? FileManager.default.removeItem(at: settingsURL) }
    }

    private func render(_ view: some View, size: CGSize, name: String, dark: Bool = true) throws {
        let root = view
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.scenePhase, .active)
        let host = NSHostingView(rootView: root)
        let rect = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.appearance = window.appearance
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("\(name).png"))
        window.close()
    }

    /// A host with 100 minutes of varied samples and a few busy processes.
    /// `checks` adds the Docker, mount and sampler blocks.
    /// `incident` adds 11 h of history with the OrbStack NFS churn of the evidence.
    private func filledVM(node: Node, checks: Bool = false, incident: Bool = false) -> ServerViewModel {
        let vm = ServerViewModel(id: node.id, hostname: "mbp", dnsName: "fritz@mbp", osArch: "macOS arm64")
        vm.everConnected = true
        var rule = LongProcRule.defaults
        rule.sustainSeconds = 1800
        vm.applyLongProc(node: node, global: rule)
        let now = Date()
        let start = now.addingTimeInterval(-3 * 86_400)
        let mb: Int64 = 1_048_576
        for m in stride(from: incident ? -660 : -100, through: 0, by: 1) {
            let t = now.addingTimeInterval(Double(m * 60))
            let wave = sin(Double(m) / 9)
            let cpu = 45 + 30 * wave + (m > -25 ? 12 : 0)
            let items = [
                ProcSample(pid: 812, name: "OrbStack Helper", cmd: "OrbStack Helper --vm", user: "fritz", cpuPct: 55 + 25 * wave,
                           rss: 3_300_000_000, threads: 40, startTS: start, readBps: 2 * mb, writeBps: mb),
                ProcSample(pid: 4410, name: "node", cmd: "node vitest", user: "fritz", cpuPct: m > -41 ? 62.4 : 5,
                           rss: 412_000_000, threads: 12, startTS: now.addingTimeInterval(-5 * 3600), readBps: 0, writeBps: 4 * mb),
                ProcSample(pid: 402, name: "WindowServer", user: "_windowserver", cpuPct: 18.2, rss: 690_000_000,
                           threads: 20, startTS: start, readBps: 0, writeBps: 0),
                ProcSample(pid: 311, name: "postgres", cmd: "postgres: main", user: "fritz", cpuPct: 8 + 6 * wave,
                           rss: 900_000_000, threads: 8, startTS: start, readBps: 6 * mb, writeBps: 2 * mb),
            ]
            vm.ingest(Sample(
                v: 1, ts: t,
                host: HostInfo(name: "mbp", os: "darwin", arch: "arm64", kernel: "24.6.0", uptimeS: 360_000, sampler: "x", machineID: nil),
                cpu: CPUInfo(pct: cpu, load1: 2 + 3 * wave + 3, load5: 0, load15: 0, cores: 10),
                mem: MemInfo(used: Int64(10_000_000_000 + 2_000_000_000 * wave), total: 16_000_000_000),
                swap: MemInfo(used: 0, total: 0),
                disks: [
                    DiskSample(mount: "/", fs: "apfs", used: 400_000_000_000 + Int64(m) * 10_000_000, total: 1_000_000_000_000,
                               volumes: checks ? ["/System/Volumes/Data", "/System/Volumes/Preboot", "/System/Volumes/VM",
                                                  "/System/Volumes/Update", "/System/Volumes/xarts", "/System/Volumes/iSCPreboot"] : nil),
                    DiskSample(mount: "/Volumes/Data", fs: "apfs", used: 880_000_000_000, total: 1_000_000_000_000),
                ],
                diskIO: DiskIOInfo(
                    readBps: Int64(20 + 18 * wave) * mb, writeBps: Int64(8 + 6 * wave) * mb, readCum: 0, writeCum: 0, devices: nil
                ),
                net: NetInfo(rxBps: Int64(3 + 2 * wave) * mb, txBps: Int64(1 + wave) * mb, rxCum: 0, txCum: 0),
                procs: ProcList(root: false, topN: 20, total: items.count, visible: items.count, items: items),
                health: checks ? Self.checksHealth(now: t, incident: incident ? m : nil)
                    : HealthInfo(procs: 640, zombies: 0, memPressure: 1),
                errors: []
            ), now: t)
        }
        return vm
    }

    /// The "before the prune" state of the approved preview.
    /// `incident` is the minute of the sample before now. The churn starts 350 min before now.
    private static func checksHealth(now: Date, incident: Int? = nil) -> HealthInfo {
        let ts = { (age: TimeInterval) in SampleCodec.formatRFC3339UTC(now.addingTimeInterval(-age)) }
        func run(_ name: String, _ tier: Int, _ ms: Int64, _ result: String = "ok", age: TimeInterval = 1) -> CollectorRun {
            CollectorRun(name: name, tier: tier, tookMs: ms, result: result, lastTS: ts(age))
        }
        var nfs: NFSInfo?
        var crashes: CrashInfo?
        var runtime: DockerRuntime?
        if let minute = incident {
            let wobble = Double((abs(minute) * 37) % 11) / 100
            let hot = minute > -350
            nfs = NFSInfo(windowS: 600, log: true, sources: [
                NFSSource(source: "OrbStack", mountsPerH: hot ? Int(1408 * (0.9 + wobble)) : 0,
                          resetsPerH: hot ? Int(1402 * (0.9 + wobble)) : 0),
                NFSSource(source: "nas", mountsPerH: 2, resetsPerH: 0),
            ])
            crashes = CrashInfo(panics7d: 1, panics: [
                PanicReport(
                    ts: ts(8 * 3600),
                    message: "Some one has grabbed a ref 1 state flags = 0x80004700 @nfs_vfsops.c:4912",
                    kext: "com.apple.filesystems.nfs", uptimeS: 466_800, osVersion: "macOS 15.7.3 (24G419)",
                    incident: "2F6C1D52", file: "panic-full-2026-12-14-060628.0002.panic"),
            ])
            runtime = DockerRuntime(name: "orbstack", state: "running", socket: "~/.orbstack/run/docker.sock", answers: true)
        }
        return HealthInfo(
            procs: 817, zombies: 0, memPressure: 1, memPressurePct: 45,
            mounts: MountInfo(local: 2, network: 282, virtual: 9, networkByType: ["nfs": 281, "smbfs": 1]),
            docker: DockerInfo(
                collectedTS: ts(5), volumes: 253, volumesUnused: 234, images: 34, imagesUnused: 24,
                containers: 17, containersStopped: 17, buildCache: 126,
                reclaimable: DockerBytes(volumes: 43_600_000_000, images: 12_300_000_000, containers: 700_000_000,
                                         buildCache: 6_900_000_000, total: 63_500_000_000),
                runtime: runtime
            ),
            sampler: SamplerInfo(sampleMs: 904, timeouts10m: 1, timeoutCollectors: ["ports"], collectors: [
                run("cpu", 1, 4), run("mem", 1, 2), run("disks", 1, 3), run("net", 1, 5),
                run("procs", 2, 380), run("ports", 2, 3000, "timeout", age: 40), run("health", 2, 120),
                run("docker", 2, 90), run("mounts", 2, 6),
            ]),
            nfs: nfs, crashes: crashes
        )
    }

    /// The Health tab with the Sampler, Docker and Mounts cards. The cloud
    /// loader gives the sparklines of the new checks.
    func testHealthTabCardsRender() throws {
        let node = Node.localMac()
        let vm = filledVM(node: node, checks: true)
        vm.liveSource = .cloud
        let size = CGSize(width: 1280, height: 1500)
        try render(cloudWindow(node, vm: vm, tab: .health, loader: cloudLoader()), size: size, name: "mac-health-cards", dark: false)
        try render(cloudWindow(node, vm: vm, tab: .health, loader: cloudLoader()), size: size, name: "mac-health-cards-dark")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mac-health-cards.png").path))
    }

    /// The NFS alert card, the NFS table and chart in Mounts, the Docker Runtime row and the Crashes card.
    func testHealthTabNFSCardsRender() throws {
        let size = CGSize(width: 1280, height: 2900)
        let node = Node.localMac()
        let local = filledVM(node: node, checks: true, incident: true)
        XCTAssertEqual(local.nfsAlerts.map(\.source), ["OrbStack"])
        let tab: (FullViewModel) -> Void = { $0.range = .h24 }
        try render(window(node, vm: local, tab: .health, prepare: tab), size: size, name: "mac-health-nfs-local", dark: false)
        try render(window(node, vm: local, tab: .health, prepare: tab), size: size, name: "mac-health-nfs-local-dark")

        let cloudNode = Node(displayName: "mbp", kind: .cloud)
        let remote = filledVM(node: cloudNode, checks: true, incident: true)
        remote.liveSource = .cloud
        remote.applyCloudAlerts([CloudAlert(
            id: UUID(), nodeId: cloudNode.id, kind: "threshold_crossed", metric: "nfs/OrbStack", tint: "critical",
            ts: Date().addingTimeInterval(-340 * 60), source: "OrbStack")])
        try render(cloudWindow(cloudNode, vm: remote, tab: .health, loader: cloudLoader(), prepare: tab),
                   size: size, name: "mac-health-nfs-cloud", dark: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mac-health-nfs-cloud.png").path))
    }

    /// The Crashes card with the link to the alert that was open before the panic.
    func testCrashesCardLinkRenders() throws {
        let panic = PanicReport(
            ts: SampleCodec.formatRFC3339UTC(Date().addingTimeInterval(-3600)),
            message: "Some one has grabbed a ref 1 state flags = 0x80004700 @nfs_vfsops.c:4912",
            kext: "com.apple.filesystems.nfs", uptimeS: 466_800, osVersion: "macOS 15.7.3 (24G419)", incident: "2F6C1D52",
            file: "panic-full-2026-12-14-060628.0002.panic")
        let card = CrashesCard(
            info: CrashInfo(panics7d: 1, panics: [panic]),
            link: NFSPanicLink(source: "OrbStack", lead: 5 * 3600 + 39 * 60), canOpenReport: true
        )
        .frame(width: 640).padding(14).background(WB.bg)
        try render(card, size: CGSize(width: 668, height: 400), name: "mac-crashes-card", dark: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mac-crashes-card.png").path))
    }

    func testEachTabRenders() throws {
        let node = Node.localMac()
        let vm = filledVM(node: node)
        let store = ServerStore()
        store.register(vm)
        let nodes = NodeStore(nodes: [node], url: settingsURL)
        let tabs: [(HostTab, String)] = [
            (.overview, "overview"), (.processes, "processes"), (.agents, "agents"), (.health, "health"),
            (.disks, "disks"), (.alerts, "alerts"), (.settings, "settings"),
        ]
        for (tab, name) in tabs {
            let view = FullViewWindow(context: FullViewContext(hostId: node.id, metric: .cpu), initialTab: tab)
                .environment(store)
                .environment(ServerSettings(url: settingsURL))
                .environment(ClientSettings(url: settingsURL))
                .environment(nodes)
                .environment(SamplerUpdateCoordinator(manifest: nil))
            try render(view, size: CGSize(width: 1180, height: 760), name: "workbench-\(name)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("workbench-\(name).png").path))
        }
        let light = FullViewWindow(context: FullViewContext(hostId: node.id, metric: .cpu))
            .environment(store)
            .environment(ServerSettings(url: settingsURL))
            .environment(ClientSettings(url: settingsURL))
            .environment(nodes)
            .environment(SamplerUpdateCoordinator(manifest: nil))
        try render(light, size: CGSize(width: 1180, height: 760), name: "workbench-overview-light", dark: false)
    }

    /// A host with the agents fixture, 12 minutes of AI CPU history and one over-limit session.
    private func agentsVM(node: Node) throws -> ServerViewModel {
        let base = try AgentFixtures.sample()
        let list = try XCTUnwrap(base.agents)
        let alpha = list.items[0]
        let vm = ServerViewModel(id: node.id, hostname: "dev-host", dnsName: "fritz@dev-host", osArch: "macOS arm64")
        vm.everConnected = true
        let now = Date()
        for i in stride(from: -60, through: 0, by: 1) {
            let t = now.addingTimeInterval(Double(i) * 12)
            let ramp = i < -15 ? 40 + 25 * sin(Double(i) / 6) : 500.5
            var l = AgentList(
                total: list.total, active: list.active, cpuPct: ramp, rss: list.rss, procs: list.procs,
                idle: list.idle, items: list.items,
                over: i == 0 ? [AgentOver(pid: alpha.pid, startTS: alpha.startTS, limit: "sessionCpu", level: "critical", since: now.addingTimeInterval(-6 * 60))] : nil
            )
            if i < 0 { l = AgentList(total: l.total, active: l.active, cpuPct: l.cpuPct, rss: l.rss, procs: l.procs, idle: l.idle, items: l.items) }
            vm.ingest(Sample(
                v: 1, ts: t, host: base.host, cpu: CPUInfo(pct: 62.5, load1: 9, load5: 7, load15: 5, cores: 10),
                mem: base.mem, swap: base.swap, procs: base.procs, agents: l, errors: []
            ), now: t)
        }
        return vm
    }

    func testAgentsTabRenders() throws {
        let node = Node.localMac()
        let vm = try agentsVM(node: node)
        let size = CGSize(width: 1280, height: 800)
        let alpha = try XCTUnwrap(vm.agents.latest?.list.items[0])
        let gamma = try XCTUnwrap(vm.agents.latest?.list.items[3])
        try render(window(node, vm: vm, tab: .agents) { $0.agents.toggle(.session(alpha.key)) }, size: size, name: "mac-agents-tab", dark: false)
        try render(window(node, vm: vm, tab: .agents) {
            $0.agents.select(.session(gamma.key))
            $0.agents.expandAll(in: AgentTree(list: vm.agents.latest!.list, procs: [], grouping: .driver))
        }, size: size, name: "mac-agents-panel", dark: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mac-agents-tab.png").path))
    }

    /// The Processes tab with the Session column.
    func testProcessesSessionColumnRenders() throws {
        let node = Node.localMac()
        let vm = try agentsVM(node: node)
        try render(window(node, vm: vm, tab: .processes) { _ in }, size: CGSize(width: 1280, height: 800), name: "mac-processes-session", dark: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mac-processes-session.png").path))
    }

    /// The context panel of a session, with the stop confirm open.
    func testAgentsStopConfirmRenders() throws {
        let node = Node.localMac()
        let vm = try agentsVM(node: node)
        let alpha = try XCTUnwrap(vm.agents.latest?.list.items[0])
        let client = FakeAgentHostClient()
        client.detailResult = .success(try AgentFixtures.detail())
        try render(window(node, vm: vm, tab: .agents) {
            $0.agents.attach(client, host: node.id)
            $0.agents.select(.session(alpha.key), reveal: true, in: AgentTree(list: vm.agents.latest!.list, procs: [], grouping: .driver))
            $0.agents.confirmStop = .session(alpha.key)
        }, size: CGSize(width: 1280, height: 1100), name: "mac-agents-stop", dark: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mac-agents-stop.png").path))
    }

    private func window(
        _ node: Node, vm: ServerViewModel, tab: HostTab = .overview, prepare: @escaping (FullViewModel) -> Void
    ) -> some View {
        let store = ServerStore()
        store.register(vm)
        return FullViewWindow(context: FullViewContext(hostId: node.id, metric: .cpu), initialTab: tab, prepare: prepare)
            .environment(store)
            .environment(ServerSettings(url: settingsURL))
            .environment(ClientSettings(url: settingsURL))
            .environment(NodeStore(nodes: [node], url: settingsURL))
            .environment(SamplerUpdateCoordinator(manifest: nil))
    }

    func testProcessPanelRenders() throws {
        let node = Node.localMac()
        let vm = filledVM(node: node)
        let size = CGSize(width: 1180, height: 760)
        let nodeRef = ProcessRef(
            key: ProcessRef.key(name: "node", cmd: "node vitest"), pid: 4410, name: "node", cmd: "node vitest"
        )
        let orb = ProcessRef(
            key: ProcessRef.key(name: "OrbStack Helper", cmd: "OrbStack Helper --vm"), pid: 812,
            name: "OrbStack Helper", cmd: "OrbStack Helper --vm"
        )
        let gone = ProcessRef(key: ProcessRef.key(name: "ffmpeg", cmd: "ffmpeg -i in.mov"), pid: 99, name: "ffmpeg", cmd: "ffmpeg -i in.mov")
        try render(window(node, vm: vm) { $0.openProcess = nodeRef }, size: size, name: "panel-live")
        try render(window(node, vm: vm) { $0.openProcess = orb }, size: size, name: "panel-live-light", dark: false)
        try render(window(node, vm: vm) { $0.openProcess = nodeRef }, size: CGSize(width: 1180, height: 1250), name: "panel-full")
        try render(window(node, vm: vm) {
            $0.openProcess = nodeRef
            $0.pin(at: Date().addingTimeInterval(-50 * 60))
        }, size: size, name: "panel-pinned")
        try render(window(node, vm: vm) { $0.openProcess = gone }, size: size, name: "panel-not-running")
        try render(window(node, vm: vm, tab: .processes) { $0.openProcess = orb; $0.offenderSelected = orb }, size: size, name: "panel-processes-tab")
        try render(window(node, vm: vm, tab: .health) { $0.openProcess = nodeRef }, size: size, name: "panel-health-tab")
        try render(window(node, vm: vm) { _ in }, size: CGSize(width: 980, height: 640), name: "workbench-overview-narrow")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("panel-live.png").path))
    }

    // MARK: - Cloud host

    private static let iso = ISO8601DateFormatter()

    private func cloudLoader() -> FakeCloudLoader {
        let fake = FakeCloudLoader()
        let mb = 1_048_576.0
        fake.windowProvider = { name, window, step in
            let secs = max(Double(step.components.seconds), 10)
            let n = Int(window.upperBound.timeIntervalSince(window.lowerBound) / secs)
            return (0...n).map { i in
                let t = window.lowerBound.addingTimeInterval(Double(i) * secs)
                let w = sin(Double(i) / 40)
                let v: Double
                switch name {
                case "cpu": v = 40 + 30 * w + (i > n - 60 ? 12 : 0)
                case "mem": v = 0.62 + 0.08 * w
                case "load": v = 3 + 2 * w
                case "disk": v = 0.41 + Double(i) / Double(n) * 0.03
                case "net_rx": v = (3 + 2 * w) * mb
                case "net_tx": v = (1 + w) * mb
                case "disk_read": v = (20 + 18 * w) * mb
                case "disk_write": v = (8 + 6 * w) * mb
                case "procs": v = 640 + 20 * w
                case "zombies": v = 0
                case "pids": v = 0.12
                case "files": v = 0.2
                case "inodes": v = 0.05
                case "mem_pressure": v = 1
                case "docker_volumes": v = 200 + 40 * w
                case "docker_reclaim": v = (55 + 8 * w) * 1e9
                case "network_mounts": v = 250 + 30 * w
                case "collector_timeouts": v = max(0, (2 * w).rounded())
                case "sample_time": v = 0.9 + 0.3 * w
                case "nfs_mounts": v = i > n / 2 ? 1408 + 90 * w : 0
                case "nfs_resets": v = i > n / 2 ? 1402 + 90 * w : 0
                default: v = 0
                }
                return (t, v)
            }
        }
        let rows = [
            #"{"key":"a1.b3JiU3RhY2s","pid":812,"user":"fritz","name":"OrbStack Helper","cmd":"OrbStack Helper --vm","cpu_pct":71.2,"rss":3300000000,"threads":40,"io_bps":3145728}"#,
            #"{"key":"a2.bm9kZQ","pid":4410,"user":"fritz","name":"node","cmd":"node vitest","cpu_pct":62.4,"rss":412000000,"threads":12,"io_bps":4194304}"#,
            #"{"key":"a3.V2luZG93U2VydmVy","pid":402,"user":"_windowserver","name":"WindowServer","cmd":"","cpu_pct":18.2,"rss":690000000,"threads":20}"#,
            #"{"key":"a4.cG9zdGdyZXM","pid":311,"user":"fritz","name":"postgres","cmd":"postgres: main","cpu_pct":9.5,"rss":900000000,"threads":8,"io_bps":8388608}"#,
        ]
        fake.snapshotProvider = { b in
            let snap = FakeCloudLoader.snapshot(ts: b.start.addingTimeInterval(b.tier == .raw ? 0 : 0), rows: rows)
            return snap
        }
        fake.offendersProvider = { window in
            let span = window.upperBound.timeIntervalSince(window.lowerBound)
            let step = Int((span / 60).rounded(.up))
            func series(_ base: Double, _ amp: Double) -> String {
                (0..<60).map { String(format: "%.1f", max(0, base + amp * sin(Double($0) / 5))) }.joined(separator: ",")
            }
            func rss(_ v: Double) -> String { (0..<60).map { _ in String(Int(v)) }.joined(separator: ",") }
            func one(_ key: String, _ name: String, _ cmd: String, _ avg: Double, _ max: Double, _ r: Double, repo: String? = nil) -> String {
                let repoPart = repo.map { #","repo":"\#($0)""# } ?? ""
                return #"{"key":"\#(key)","name":"\#(name)","cmd":"\#(cmd)"\#(repoPart),"cpu_pct_avg":\#(avg),"cpu_pct_max":\#(max),"rss_max":\#(Int(r)),"series":{"cpu":[\#(series(avg, avg / 2))],"rss":[\#(rss(r))],"io":[\#(series(2, 1))]}}"#
            }
            let list = [
                one("a1.b3JiU3RhY2s", "OrbStack Helper", "OrbStack Helper --vm", 55, 96, 3_300_000_000),
                one("a2.bm9kZQ", "node", "node vitest", 31, 88, 412_000_000, repo: "towertail"),
                one("a4.cG9zdGdyZXM", "postgres", "postgres: main", 9, 40, 900_000_000),
                one("a3.V2luZG93U2VydmVy", "WindowServer", "", 6, 22, 690_000_000),
            ].joined(separator: ",")
            let f = Self.iso
            return FakeCloudLoader.decode("""
            {"node_id":"\(FakeCloudLoader.node)","from":"\(f.string(from: window.lowerBound))","to":"\(f.string(from: window.upperBound))",
             "series_from":"\(f.string(from: window.lowerBound))","series_step_s":\(step),"processes":[\(list)]}
            """)
        }
        fake.detailProvider = { key, window, step in
            let secs = max(Double(step.components.seconds), 10)
            let n = min(Int(window.upperBound.timeIntervalSince(window.lowerBound) / secs), 400)
            let f = Self.iso
            let pts = (0...n).map { i -> String in
                let t = window.lowerBound.addingTimeInterval(Double(i) * secs)
                let cpu = 40 + 35 * sin(Double(i) / 12)
                return #"{"ts":"\#(f.string(from: t))","cpu_pct":\#(cpu),"rss":\#(400_000_000 + i * 200_000),"io_bps":\#(2_000_000 + i * 1000)}"#
            }.joined(separator: ",")
            let seen = f.string(from: window.upperBound)
            return FakeCloudLoader.decode("""
            {"node_id":"\(FakeCloudLoader.node)","key":"\(key)","name":"node","cmd":"node vitest","repo":"towertail",
             "from":"\(f.string(from: window.lowerBound))","to":"\(seen)","resolution":"\(secs)s","points":[\(pts)],
             "facts":{"seen_at":"\(seen)","pid":4410,"ppid":311,"parent":"zsh","user":"fritz","cwd":"/Users/fritz/towertail",
                      "state":"R","threads":12,"start_ts":"\(f.string(from: window.upperBound.addingTimeInterval(-5 * 3600)))",
                      "listen_tcp":[5173],"listen_udp":[]}}
            """)
        }
        return fake
    }

    private func cloudWindow(
        _ node: Node, vm: ServerViewModel, tab: HostTab = .overview, loader: FakeCloudLoader,
        prepare: @escaping (FullViewModel) -> Void = { _ in }
    ) -> some View {
        let store = ServerStore()
        store.register(vm)
        return FullViewWindow(
            context: FullViewContext(hostId: node.id, metric: .cpu), initialTab: tab, cloudLoader: loader, prepare: prepare
        )
        .environment(store)
        .environment(ServerSettings(url: settingsURL))
        .environment(ClientSettings(url: settingsURL))
        .environment(NodeStore(nodes: [node], url: settingsURL))
        .environment(SamplerUpdateCoordinator(manifest: nil))
    }

    func testCloudHostRenders() throws {
        let node = Node.localMac()
        let vm = filledVM(node: node)
        vm.liveSource = .cloud
        let size = CGSize(width: 1180, height: 760)
        let nodeRef = ProcessRef(key: "a2.bm9kZQ", pid: nil, name: "node", cmd: "node vitest")
        try render(cloudWindow(node, vm: vm, loader: cloudLoader()), size: size, name: "cloud-overview")
        try render(cloudWindow(node, vm: vm, tab: .processes, loader: cloudLoader()), size: size, name: "cloud-processes")
        try render(cloudWindow(node, vm: vm, tab: .health, loader: cloudLoader()), size: size, name: "cloud-health")
        try render(cloudWindow(node, vm: vm, tab: .disks, loader: cloudLoader()), size: size, name: "cloud-disks")
        try render(cloudWindow(node, vm: vm, loader: cloudLoader()) { $0.openProcess = nodeRef }, size: size, name: "cloud-panel")
        try render(cloudWindow(node, vm: vm, loader: cloudLoader()) {
            $0.range = .h24
            $0.pin(at: Date().addingTimeInterval(-3 * 3600))
        }, size: size, name: "cloud-pinned")
        let hang = cloudLoader()
        hang.hangsSnapshots = true
        try render(cloudWindow(node, vm: vm, loader: hang) {
            $0.range = .h24
            $0.pin(at: Date().addingTimeInterval(-3 * 3600))
        }, size: size, name: "cloud-loading")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("cloud-overview.png").path))
    }
}
