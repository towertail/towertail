import AppKit
import SwiftUI
import XCTest
@testable import Towertail

/// Renders the Usage sub-tab to PNG files for a visual check. Runs only
/// when TT_SCREENSHOT_DIR is set (pass TEST_RUNNER_TT_SCREENSHOT_DIR to
/// xcodebuild).
@MainActor
final class UsageScreenshotTests: XCTestCase {
    private var dir: URL!
    private var store: DiskScanStore!
    private var dbURL: URL!

    override func setUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["TT_SCREENSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("TT_SCREENSHOT_DIR is not set")
        }
        dir = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("tt-shot-\(UUID().uuidString).sqlite")
        store = DiskScanStore(url: dbURL)
    }

    override func tearDown() async throws {
        if let dbURL { try? FileManager.default.removeItem(at: dbURL) }
    }

    func render(_ model: DiskUsageModel, vm: ServerViewModel, via: ScanVia, scopes: [String], name: String,
                allowScan: Bool = true, scanAction: HostActionModel? = nil,
                daily: DailyScanModel? = nil, plans: CleanupPlansModel? = nil) throws {
        let scans = via == .server ? access(model.node, allow: allowScan) : nil
        let view = VStack(spacing: 14) {
            DiskUsageView(model: model, vm: vm, via: via, scopeChoices: scopes, scans: scans,
                          scanAction: scanAction ?? scans?.allowAction(daily: nil) {}, daily: daily, plans: plans) {
                Picker("Disk view", selection: .constant(DiskSubTab.usage)) {
                    ForEach(DiskSubTab.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
        try write(view, name: name)
    }

    private func access(_ node: Node, allow: Bool, switches: FakeSwitchSetter? = nil) -> DiskScanAccess {
        var node = node
        node.allowDiskScan = allow
        return DiskScanAccess(node: node, switches: switches, setServer: { _ in }, serverAllows: { nil })
    }

    func write(_ content: some View, name: String) throws {
        let view = content
            .padding(.vertical, 16)
            .frame(width: 1320, height: 880)
            .background(Color(.sRGB, red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255))
            .environment(\.colorScheme, .dark)

        let host = NSHostingView(rootView: view)
        let rect = CGRect(x: 0, y: 0, width: 1320, height: 880)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: dir.appendingPathComponent("\(name).png"))
        window.close()
    }

    /// Two scans of "/" on a Mac, one day apart.
    private static func whatChangedResults(now: Date) -> (a: DiskScanResult, b: DiskScanResult, t0: Date, t1: Date) {
        func gb(_ v: Double) -> Int64 { Int64(v * 1e9) }
        func leaf(_ n: String, _ v: Double, file: Bool = false) -> DiskNode { DiskNode(n: n, b: gb(v), f: file ? true : nil) }
        func dir(_ n: String, _ kids: [DiskNode]) -> DiskNode { DiskNode(n: n, b: kids.reduce(0) { $0 + $1.b }, c: kids) }
        func other(_ v: Double) -> DiskNode { DiskNode(n: "other", b: gb(v), o: true) }
        func tree(derived: (Double, Double), docker: Double, goBuild: Double, xcode: Double, wt: [DiskNode],
                  downloads: [DiskNode], caches: [DiskNode], folders: Double) -> DiskNode {
            dir("/", [
                dir("Users/dev", [
                    dir("Library", [
                        dir("Developer/Xcode/DerivedData", [leaf("Towertail-gzqa", derived.0), leaf("OverSire-bkdr", derived.1)]),
                        dir("Containers/com.docker.docker/Data/vms/0/data", [leaf("Docker.raw", docker, file: true)]),
                        dir("Caches", [leaf("go-build", goBuild), leaf("com.apple.dt.Xcode", xcode), other(0.6)] + caches),
                    ]),
                    dir("Projects/towertail-workspace/.wt", wt),
                    dir("Downloads", downloads),
                ]),
                dir("private/var/folders", [leaf("zz", folders)]),
            ])
        }
        func result(_ t: DiskNode, used: Double, at: Date) -> DiskScanResult {
            DiskScanResult(root: "/", os: "darwin", user: "dev", hostname: "mbp", home: "/Users/dev",
                           startedTs: SampleCodec.formatRFC3339UTC(at), durationMs: 228_000, files: 1_200_000,
                           scannedBytes: t.b, fs: DiskScanFS(mount: "/", total: gb(994), used: gb(used), free: gb(994 - used)),
                           tree: t)
        }
        let a = tree(derived: (17.1, 10.2), docker: 58.8, goBuild: 8.4, xcode: 2.7,
                     wt: [leaf("towertail-380", 7.4)],
                     downloads: [leaf("ubuntu-24.04-desktop-amd64.iso", 1.1, file: true), leaf("Archive", 7.4)],
                     caches: [], folders: 3.2)
        let b = tree(derived: (21.2, 12.9), docker: 64.0, goBuild: 11.3, xcode: 3.3,
                     wt: [leaf("towertail-380", 7.4), leaf("towertail-392", 1.2), leaf("towertail-393", 1.2)],
                     downloads: [leaf("Archive", 7.4)],
                     caches: [leaf("pip", 0.4)], folders: 4.1)
        let t0 = now.addingTimeInterval(-86_400 - 600), t1 = now.addingTimeInterval(-300)
        return (result(a, used: 438, at: t0), result(b, used: 459.4, at: t1), t0, t1)
    }

    private static let whatChangedOpen: Set<String> = [
        "/Users/dev", "/Users/dev/Library", "/Users/dev/Library/Developer/Xcode/DerivedData",
        "/Users/dev/Library/Caches", "/Users/dev/Downloads",
    ]

    func testWhatChanged() throws {
        let node = Node.localMac()
        let w = Self.whatChangedResults(now: Date())
        store.save(nodeID: node.id, scope: "/", result: w.a, finishedAt: w.t0)
        store.save(nodeID: node.id, scope: "/", result: w.b, finishedAt: w.t1)
        let m = DiskChangesModel(node: node, store: store, scope: "/")
        m.showShrunk = true
        m.expanded = Self.whatChangedOpen
        try write(DiskChangesView(model: m, scopeChoices: ["~", "/"]) {
            WBSegments(items: DiskSubTab.allCases, selection: .constant(DiskSubTab.changes), label: \.displayName)
        }, name: "usage-what-changed")
    }

    func testIdle() throws {
        let node = Node.localMac()
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "~")
        let vm = ServerViewModel(id: node.id, hostname: "mba", dnsName: "", osArch: "macOS")
        try render(m, vm: vm, via: .local, scopes: ["~", "/", "/System/Volumes/Data"], name: "usage-idle")
    }

    func testScanningOverSSH() async throws {
        let node = Node(displayName: "web-1", kind: .ssh, sshUser: "deploy", sshHost: "web-1")
        store.save(nodeID: node.id, scope: "/", result: try ScanFixtures.result("linux"),
                   finishedAt: Date().addingTimeInterval(-3 * 86_400))
        let fake = FakeDiskScanner()
        let started = Date().addingTimeInterval(-37)
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "/", now: { started })
        m.start()
        try await waitFor { fake.current != nil }
        fake.send(.progress(DiskScanProgress(
            files: 412_318, dirs: 30_211, bytes: 84_200_000_000, noAccessDirs: 7,
            current: "/var/lib/postgresql/16/main/base/16384", elapsedMs: 37_000, usedBytes: 182_000_000_000,
            top: [DiskScanTop(path: "/home/deploy", b: 52_100_000_000), DiskScanTop(path: "/var", b: 26_400_000_000),
                  DiskScanTop(path: "/usr", b: 5_700_000_000)]
        )))
        try await waitFor { m.progress != nil }
        let vm = ServerViewModel(id: node.id, hostname: "web-1", dnsName: "", osArch: "Ubuntu", kind: .ssh)
        try render(m, vm: vm, via: .ssh(user: "deploy"), scopes: ["~", "/"], name: "usage-scanning-ssh")
        m.cancel()
    }

    func testResultMacWithSelection() throws {
        let node = Node.localMac()
        store.save(nodeID: node.id, scope: "~", result: try ScanFixtures.result("darwin"),
                   finishedAt: Date().addingTimeInterval(-120))
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "~")
        let vm = ServerViewModel(id: node.id, hostname: "mba", dnsName: "", osArch: "macOS")
        try render(m, vm: vm, via: .local, scopes: ["~", "/"], name: "usage-result-mac")
    }

    func testResultLinuxWithSelection() throws {
        let node = Node(displayName: "web-1", kind: .ssh, sshUser: "deploy", sshHost: "web-1")
        let r = try ScanFixtures.result("linux")
        store.save(nodeID: node.id, scope: "/", result: r, finishedAt: Date().addingTimeInterval(-300))
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "/")
        if let review = r.recs.first(where: { $0.group == .review && $0.elevated }) { m.toggle(review.id) }
        let vm = ServerViewModel(id: node.id, hostname: "web-1", dnsName: "", osArch: "Ubuntu", kind: .ssh)
        try render(m, vm: vm, via: .ssh(user: "deploy"), scopes: ["~", "/"], name: "usage-result-linux")
    }

    func testResultWindows() throws {
        let node = Node(displayName: "win-dev", kind: .ssh, sshUser: "fritz", sshHost: "win-dev")
        let r = try ScanFixtures.result("windows")
        store.save(nodeID: node.id, scope: "~", result: r, finishedAt: Date().addingTimeInterval(-2 * 86_400))
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "~")
        let vm = ServerViewModel(id: node.id, hostname: "win-dev", dnsName: "", osArch: "Windows", kind: .ssh)
        try render(m, vm: vm, via: .ssh(user: "fritz"), scopes: ["~", "C:\\"], name: "usage-result-windows")
    }

    func testCleanupListMac() throws {
        let node = Node.localMac()
        let r = try ScanFixtures.result("darwin")
        store.save(nodeID: node.id, scope: "~", result: r, finishedAt: Date().addingTimeInterval(-7_200))
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "~")
        m.add(["Movies"])
        m.add([".Trash"])
        m.setMine("/Users/dev/.Trash", on: false)
        for rec in r.recs where ["go-build-cache", "xcode-device-support", "homebrew-cache", "npm-cache"].contains(rec.id) {
            m.hide(rec)
        }
        m.add(["Downloads"])
        m.notice = "Cache refreshed. 600 MB less than before."
        let vm = ServerViewModel(id: node.id, hostname: "mba", dnsName: "", osArch: "macOS")
        try render(m, vm: vm, via: .local, scopes: ["~", "/"], name: "usage-cleanup-list")
    }

    func testRefreshingFolder() async throws {
        let node = Node.localMac()
        store.save(nodeID: node.id, scope: "~", result: try ScanFixtures.result("darwin"),
                   finishedAt: Date().addingTimeInterval(-7_200))
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "~")
        m.open("Projects")
        m.add(["Projects", "web"])
        m.refresh(["Projects", "api"])
        try await waitFor { fake.current != nil }
        let vm = ServerViewModel(id: node.id, hostname: "mba", dnsName: "", osArch: "macOS")
        try render(m, vm: vm, via: .local, scopes: ["~", "/"], name: "usage-refreshing")
        m.cancelRefresh()
    }

    private func serverJob(_ node: Node, _ state: DiskScanJob.State, progress: DiskScanProgress? = nil) -> DiskScanJob {
        let created = Date().addingTimeInterval(-60)
        return DiskScanJob(
            id: "job-1", nodeId: node.id.uuidString, state: state, root: "/", progress: progress,
            createdTs: created, startedTs: created.addingTimeInterval(3),
            finishedTs: state.isFinal ? created.addingTimeInterval(51) : nil,
            resultBytes: state == .done ? 1_800_000 : 0
        )
    }

    func testRemoteStripDone() throws {
        let node = Node(displayName: "web-1", kind: .ssh, sshUser: "deploy", sshHost: "web-1", allowDiskScan: true)
        store.save(nodeID: node.id, scope: "/", result: try ScanFixtures.result("linux"), finishedAt: Date().addingTimeInterval(-5))
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "/")
        m.follow(job: serverJob(node, .done))
        let vm = ServerViewModel(id: node.id, hostname: "web-1", dnsName: "", osArch: "Ubuntu", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-remote-strip")
    }

    func testRemoteStripRunning() async throws {
        let node = Node(displayName: "web-1", kind: .ssh, sshUser: "deploy", sshHost: "web-1", allowDiskScan: true)
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "/")
        m.start()
        try await waitFor { fake.current != nil }
        let p = DiskScanProgress(files: 212_004, dirs: 18_311, bytes: 41_000_000_000, current: "/var/lib/docker/overlay2",
                                 elapsedMs: 21_000, usedBytes: 182_000_000_000,
                                 top: [DiskScanTop(path: "/var", b: 30_000_000_000), DiskScanTop(path: "/home", b: 9_000_000_000)])
        fake.send(.job(serverJob(node, .running, progress: p)))
        try await waitFor { m.job != nil && m.progress != nil }
        let vm = ServerViewModel(id: node.id, hostname: "web-1", dnsName: "", osArch: "Ubuntu", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-remote-running")
        m.cancel()
    }

    func testOptInOff() throws {
        let node = Node(displayName: "web-1", kind: .ssh, sshUser: "deploy", sshHost: "web-1")
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "/")
        let vm = ServerViewModel(id: node.id, hostname: "web-1", dnsName: "", osArch: "Ubuntu", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-optin-off", allowScan: false)
    }

    func testOptInSamplerOff() async throws {
        let node = Node(displayName: "web-1", kind: .ssh, sshUser: "deploy", sshHost: "web-1", allowDiskScan: true)
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "/")
        m.start()
        try await waitFor { fake.current != nil }
        fake.finish(throwing: DiskScanError.samplerScanOff)
        try await waitFor { m.scansOff }
        let vm = ServerViewModel(id: node.id, hostname: "web-1", dnsName: "", osArch: "Ubuntu", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-optin-sampler-off")
    }

    // MARK: Sampler switch (TOWERTAIL-436)

    private func linkedHost() -> Node {
        Node(displayName: "mini", kind: .ssh, sshUser: "fritz", sshHost: "mini", cloud: CloudLink(enrolledAt: Date()))
    }

    func testOptInSSHAllowing() async throws {
        let node = linkedHost()
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "/")
        let setter = FakeSwitchSetter()
        setter.delay = 30
        let action = access(node, allow: false, switches: setter).allowAction(daily: nil) {}
        let task = Task { await action.approve() }
        try await waitFor { !setter.calls.isEmpty }
        let vm = ServerViewModel(id: node.id, hostname: "mini", dnsName: "", osArch: "macOS", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-optin-ssh-allowing",
                   allowScan: false, scanAction: action)
        task.cancel()
    }

    func testOptInSSHError() async throws {
        let node = linkedHost()
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "/")
        let setter = FakeSwitchSetter()
        setter.error = LifecycleError.startFailed("open /home/fritz/.towertail/sampler.json: permission denied")
        let action = access(node, allow: false, switches: setter).allowAction(daily: nil) {}
        await action.approve()
        let vm = ServerViewModel(id: node.id, hostname: "mini", dnsName: "", osArch: "macOS", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-optin-ssh-error", scanAction: action)
    }

    func testOptInSSHScanOffFromServer() async throws {
        let node = linkedHost()
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "/")
        m.start()
        try await waitFor { fake.current != nil }
        fake.finish(throwing: DiskScanError.samplerScanOff)
        try await waitFor { m.scansOff }
        let vm = ServerViewModel(id: node.id, hostname: "mini", dnsName: "", osArch: "macOS", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-optin-ssh-scan-off")
    }

    func testOptInCloudOnlyAsksToConnect() async throws {
        let node = Node(displayName: "edge-1", kind: .cloud, cloud: CloudLink(enrolledAt: Date()))
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "/")
        let action = access(node, allow: false).allowAction(daily: nil) {}
        await action.approve()
        XCTAssertEqual(action.phase, .connect)
        let vm = ServerViewModel(id: node.id, hostname: "edge-1", dnsName: "", osArch: "Ubuntu", kind: .cloud)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-optin-cloud-only", scanAction: action)
    }

    // MARK: Daily scan

    private func dailyModel(_ state: DailyScanState) async -> DailyScanModel {
        let m = DailyScanModel(nodeID: UUID(), api: FakeDailyScanAPI(state: state))
        await m.load()
        return m
    }

    func testDailyScanCardInUsage() async throws {
        let node = Node(displayName: "mbp", kind: .ssh, sshUser: "fritz", sshHost: "mbp", allowDiskScan: true)
        store.save(nodeID: node.id, scope: "~", result: try ScanFixtures.result("darwin"), finishedAt: Date().addingTimeInterval(-3_600))
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "~")
        let daily = await dailyModel(FakeDailyScanAPI.lowDisk())
        let vm = ServerViewModel(id: node.id, hostname: "mbp", dnsName: "", osArch: "macOS", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-daily-card", daily: daily)
    }

    /// The card states, one under the other.
    func testDailyScanCardStates() async throws {
        let paid = await dailyModel(FakeDailyScanAPI.lowDisk())
        let free = await dailyModel(FakeDailyScanAPI.lowDisk(planOk: false))
        let off = await dailyModel(FakeDailyScanAPI.lowDisk(scansAllowed: false))
        let on = await dailyModel(FakeDailyScanAPI.lowDisk())
        await on.turnOn()
        let view = VStack(alignment: .leading, spacing: 14) {
            DailyScanCard(model: paid, hostLabel: "mbp", onAllowScans: {})
            DailyScanCard(model: free, hostLabel: "mbp", onAllowScans: {})
            DailyScanCard(model: off, hostLabel: "web-1", onAllowScans: {})
            DailyScanCard(model: on, hostLabel: "mbp", onAllowScans: {})
            HStack(spacing: 12) {
                DailyScanSwitch(model: paid)
                DailyScanSwitch(model: on)
                Spacer()
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        try write(view, name: "daily-card-states")
    }

    // MARK: Cleanup run sheet

    private func renderSheet(_ model: DiskUsageModel, plan: CleanupRunPlan, name: String) throws {
        try renderFitting(CleanupRunSheet(model: model, plan: plan, onClose: {}), name: name)
    }

    /// Renders a sheet at its own size.
    private func renderFitting(_ content: some View, name: String) throws {
        let view = content
            .background(UsagePalette.card)
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .darkAqua)
        let size = host.fittingSize
        let rect = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: dir.appendingPathComponent("\(name).png"))
        window.close()
    }

    /// Linux host on port 2222: three items and one admin item.
    private func runModel(_ process: FakeCleanupProcess) throws -> (DiskUsageModel, CleanupRunPlan) {
        let node = Node(displayName: "web-1", kind: .ssh, sshUser: "ops", sshHost: "web-1", sshPort: 2222)
        let r = try ScanFixtures.result("linux")
        store.save(nodeID: node.id, scope: "/", result: r, finishedAt: Date().addingTimeInterval(-7_200))
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "/",
                               cleanup: CleanupRunner(process: process))
        m.clearSelection()
        let plain = r.recs.filter { !$0.elevated && !$0.cmd.sh.contains { $0.hasPrefix("sudo ") } }.prefix(3)
        for rec in plain { m.toggle(rec.id) }
        if let sudo = r.recs.first(where: { $0.elevated }) { m.toggle(sudo.id) }
        return (m, try m.runPlan(via: .ssh(user: "ops"), hostLabel: "web-1"))
    }

    private func markers(_ plan: CleanupRunPlan, upTo n: Int) -> String {
        plan.script.chosen.prefix(n).enumerated()
            .map { "[\($0.offset + 1)/\(plan.script.count)] \($0.element.label)\n" }.joined()
    }

    func testCleanupRunSheetStates() async throws {
        let (confirm, confirmPlan) = try runModel(FakeCleanupProcess())
        XCTAssertTrue(confirmPlan.script.needsPassword)
        try renderSheet(confirm, plan: confirmPlan, name: "cleanup-run-confirm")

        let live = FakeCleanupProcess()
        let (running, runPlan) = try runModel(live)
        running.runCleanup(runPlan, password: "pw")
        try await waitFor { live.runCount == 1 }
        live.out(markers(runPlan, upTo: 2))
        live.err("rm: cannot remove '/home/ops/.cache/pip/http/7/a': Permission denied\n")
        try await waitFor { if case .running(_, 2, _) = running.cleanup.state { return true }; return false }
        try renderSheet(running, plan: runPlan, name: "cleanup-run-running")
        running.cleanup.cancel()

        let okProcess = FakeCleanupProcess()
        let (done, donePlan) = try runModel(okProcess)
        done.runCleanup(donePlan, password: "pw")
        try await waitFor { okProcess.runCount == 1 }
        okProcess.out(markers(donePlan, upTo: 3))
        okProcess.exit(0)
        try await waitFor { done.cleanup.outcome != nil }
        try renderSheet(done, plan: donePlan, name: "cleanup-run-done")

        let (failed, failedPlan) = try runModel(FakeCleanupProcess(preset: [
            .stderr(Data("ops@web-1: Permission denied (publickey).\n".utf8)), .exit(255),
        ]))
        failed.runCleanup(failedPlan, password: "pw")
        try await waitFor { failed.cleanup.outcome != nil }
        try renderSheet(failed, plan: failedPlan, name: "cleanup-run-ssh-failed")
    }

    func testCleanupPanelRunButton() throws {
        let (m, _) = try runModel(FakeCleanupProcess())
        let vm = ServerViewModel(id: m.node.id, hostname: "web-1", dnsName: "", osArch: "Ubuntu", kind: .ssh)
        try render(m, vm: vm, via: .ssh(user: "ops"), scopes: ["~", "/"], name: "usage-cleanup-run-button")
    }

    // MARK: Cleanup plans

    private func plansModel(_ api: FakeCleanupPlanAPI) async -> CleanupPlansModel {
        let m = CleanupPlansModel(nodeID: FakeCleanupPlanAPI.nodeID, api: api, webURL: URL(string: "https://app.towertail.com"))
        await m.load()
        return m
    }

    /// A host that the server keeps: the plan list takes the place of the picks and the script.
    func testCleanupPlansInUsage() async throws {
        let node = Node(displayName: "mbp", kind: .ssh, sshUser: "fritz", sshHost: "mbp", allowDiskScan: true)
        let m = try await cloudModel(node, scope: "~", result: try ScanFixtures.result("darwin"), ago: 3_600)
        var ai = FakeCleanupPlanAPI.samplePlan(state: .pending)
        ai.source = "ai"
        ai.items = Array(ai.items.prefix(3))
        ai.totalBytes = ai.items.reduce(0) { $0 + $1.bytes }
        let plans = await plansModel(FakeCleanupPlanAPI(plans: [
            ai, FakeCleanupPlanAPI.samplePlan(state: .dismissed), FakeCleanupPlanAPI.samplePlan(state: .expired),
            FakeCleanupPlanAPI.samplePlan(state: .expired),
        ]))
        let vm = ServerViewModel(id: node.id, hostname: "mbp", dnsName: "", osArch: "macOS", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "usage-cleanup-plans", plans: plans)
    }

    private let host = Node(displayName: "mbp", kind: .ssh)

    func testCleanupPlanListStates() async throws {
        let free = FakeCleanupPlanAPI()
        free.listError = CleanupPlanError.planLimit
        let none = await plansModel(FakeCleanupPlanAPI())
        let limit = await plansModel(free)
        let view = VStack(alignment: .leading, spacing: 18) {
            CleanupPlansList(model: none, hostLabel: "mbp", node: host, rescan: {}, recs: [])
            CleanupPlansList(model: limit, hostLabel: "mbp", node: host, rescan: {}, recs: [])
        }
        .frame(width: 388)
        .padding(16)
        try renderFitting(view, name: "cleanup-plans-list-states")
    }

    /// The design artifact "Approved disk cleanup": a draft, then the stored plan.
    func testCleanupPlanSheet() async throws {
        let api = FakeCleanupPlanAPI(draft: FakeCleanupPlanAPI.samplePlan())
        let draft = await plansModel(api)
        await draft.newDraft()
        draft.toggle("docker-images/1")
        try renderFitting(CleanupPlanSheet(model: draft, hostLabel: "mbp"), name: "cleanup-plan-sheet-draft")

        await draft.requestApproval()
        XCTAssertEqual(draft.review?.plan.state, .pending)
        try renderFitting(CleanupPlanSheet(model: draft, hostLabel: "mbp"), name: "cleanup-plan-sheet-pending")

        var bad = FakeCleanupPlanAPI.samplePlan()
        bad.digest = String(repeating: "0", count: 64)
        let mismatch = await plansModel(FakeCleanupPlanAPI(draft: bad))
        await mismatch.newDraft()
        try renderFitting(CleanupPlanSheet(model: mismatch, hostLabel: "mbp"), name: "cleanup-plan-sheet-mismatch")
    }

    // MARK: Signed orders

    /// A pending plan: "Approve in browser" opens the web page that signs.
    func testCleanupOrderSheets() async throws {
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let approve = await plansModel(FakeCleanupPlanAPI(plans: [pending]))
        approve.show(pending)
        try renderFitting(CleanupPlanSheet(model: approve, hostLabel: "mbp"), name: "cleanup-order-approve")

        var ordered = FakeCleanupPlanAPI.samplePlan(state: .done)
        let done = FakeCleanupPlanAPI.sampleOrder(ordered, state: .done)
        ordered.orderID = done.id
        let api = FakeCleanupPlanAPI(plans: [ordered])
        api.orders = [done]
        let doneModel = await plansModel(api)
        doneModel.show(ordered)
        await doneModel.refresh(for: ordered)
        try renderFitting(CleanupPlanSheet(model: doneModel, hostLabel: "mbp"), name: "cleanup-order-done")

        let refused = await plansModel(FakeCleanupPlanAPI(plans: [pending]))
        refused.apply(FakeCleanupPlanAPI.sampleOrder(pending, state: .refused))
        refused.show(pending)
        try renderFitting(CleanupPlanSheet(model: refused, hostLabel: "mbp"), name: "cleanup-order-refused")
    }

    /// Cleanup is off on the host: one line in the list and in the sheet.
    func testCleanupOff() async throws {
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let api = FakeCleanupPlanAPI(plans: [pending, FakeCleanupPlanAPI.samplePlan(state: .expired)])
        api.policy = CleanupPolicy(reported: false, allowCleanup: false)
        let off = await plansModel(api)
        let admin = FakeCleanupPlanAPI(plans: [pending])
        admin.policy = CleanupPolicy(reported: true, allowCleanup: false, policy: FakeCleanupPlanAPI.readyPolicy.policy)
        let adminOnly = await plansModel(admin)
        let view = VStack(alignment: .leading, spacing: 18) {
            CleanupPlansList(model: off, hostLabel: "mbp", node: host, rescan: {}, recs: [])
            CleanupPlansList(model: adminOnly, hostLabel: "mbp", node: host, rescan: {}, recs: [])
        }
        .frame(width: 388)
        .padding(16)
        try renderFitting(view, name: "cleanup-off-list")
        off.show(pending)
        try renderFitting(CleanupPlanSheet(model: off, hostLabel: "mbp"), name: "cleanup-off-sheet")
    }

    // MARK: Host actions (TOWERTAIL-445)

    /// The new sheets and cards. The hosts are fakes, and nothing connects.
    func testHostActionSheets() async throws {
        let mini = Node(displayName: "mini", kind: .ssh, sshUser: "fritz", sshHost: "mini",
                        cloud: CloudLink(enrolledAt: Date()))
        let build = Node(displayName: "build-7", kind: .cloud)
        let sizes = DockerBytes(volumes: 18_400_000_000, images: 22_100_000_000, containers: 300_000_000,
                                buildCache: 9_600_000_000, total: 50_400_000_000)
        func sheet(_ model: HostActionModel, _ name: String) throws {
            try renderFitting(HostActionSheet(model: model), name: "action-\(name)")
        }

        try sheet(.restartOrbStack(on: mini), "ask-restart")
        try sheet(.updateSampler(node: mini, update: { _ in }, then: {}), "ask-update-sampler")
        let connect = HostActionModel.restartOrbStack(on: build)
        await connect.approve()
        try sheet(connect, "needs-connection")

        let copy = DockerCleanup(reclaimable: sizes).action(for: mini).copy
        let running = HostActionModel(node: mini, copy: copy, needsSSH: false) { _ in
            try await Task.sleep(for: .seconds(60))
        }
        let task = Task { await running.approve() }
        try await waitFor { running.phase == .running }
        try sheet(running, "running")
        task.cancel()
        let ends: [(String, Error?)] = [
            ("done", nil),
            ("failed-key", SSHConnectionFactory.NoCredential(reason: "rejected")),
            ("failed-old-sampler", AgentClientError.samplerTooOld),
            ("failed-docker", RemoteCommandFailed(exitCode: 1, stderr: "Docker is not installed.")),
        ]
        for (name, error) in ends {
            let model = HostActionModel(node: mini, copy: copy, needsSSH: false) { _ in if let error { throw error } }
            await model.approve()
            try sheet(model, name)
        }

        let nodes = ConnectSSHModel(node: build, cloudMachineID: nil, save: { _, _ in })
        try renderFitting(ConnectSSHSheet(model: nodes, onConnected: { _ in }), name: "connect-ssh")
        try renderFitting(DockerCleanupSheet(node: mini, cleanup: DockerCleanup(reclaimable: sizes)), name: "docker-sheet")
        try renderFitting(SshKeySetupSheet(node: mini, onDone: { _ in }), name: "ssh-key")

        let docker = DockerInfo(volumes: 212, volumesUnused: 204, images: 64, imagesUnused: 41, containers: 19,
                                containersStopped: 12, buildCache: 310, reclaimable: sizes)
        let cards = VStack(spacing: 14) {
            DockerCard(info: docker, limits: ServerSettings(url: dbURL.appendingPathExtension("json")).thresholds.health,
                       node: mini)
            NFSAlertCard(alert: NFSAlertRow(source: "OrbStack", tint: .warn, mountsPerH: 140, resetsPerH: 32),
                         node: mini)
            Form { WebStopRow(node: mini) }.formStyle(.grouped)
        }
        .frame(width: 820)
        .padding(16)
        try renderFitting(cards, name: "host-cards")
    }

    func testCleanupSetupSheetSteps() async throws {
        let node = Node(displayName: "mini", kind: .ssh, sshUser: "fritz", sshHost: "mini",
                        cloud: CloudLink(enrolledAt: Date()))
        let url = dbURL.appendingPathExtension("json")
        let report = #"{"v":1,"enabled":true,"approvers":[]}"#
        let session = FakeSamplerSession()
        session.reply("cleanup set", report)
        session.reply("cleanup pair accept", report)
        session.reply("cleanup pair start", #"{"code":"ABC234","expires_ts":"2026-12-24T12:00:00Z"}"#)
        session.reply("cleanup pair wait", #"{"state":"ready","name":"mac","user":"f","fingerprint":"SHA256:Qm4xR0v9c2Yw1kT7pLh3"}"#)
        session.reply("cleanup pair drop", "{}")
        let installer = CloudInstaller(
            client: { nil }, nodes: NodeStore(nodes: [node], url: url), settings: ServerSettings(url: url),
            firstSample: { _, _ in nil }, connect: { _ in session })
        defer { try? FileManager.default.removeItem(at: url) }
        func setup() -> CleanupSetupModel {
            CleanupSetupModel(
                node: node, goal: .cleanup, recs: (try? ScanFixtures.result("darwin"))?.recs ?? [],
                policy: CleanupPolicyReport(enabled: false, allow: []), installer: installer,
                webURL: URL(string: "https://app.towertail.com")!, allowOnServer: {}, open: { _ in })
        }
        func render(_ model: CleanupSetupModel, _ name: String) throws {
            try renderFitting(CleanupSetupSheet(model: model), name: "setup-\(name)")
        }

        let trusted = setup()
        try render(trusted, "folders")
        await trusted.action.approve()
        await trusted.waitForKey()
        try render(trusted, "compare")
        await trusted.accept()
        try render(trusted, "done")

        let other = setup()
        await other.action.approve()
        await other.waitForKey()
        await other.reject()
        try render(other, "rejected")
    }

    // MARK: Cloud host in normal mode

    /// A model that got its result from the server, as `attach` gets it. The store stays empty.
    private func cloudModel(_ node: Node, scope: String, result: DiskScanResult, ago: TimeInterval) async throws -> DiskUsageModel {
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: scope, inCloud: true)
        m.start()
        try await waitFor { fake.current != nil }
        var j = serverJob(node, .done)
        j.root = scope == "~" ? "" : scope
        j.origin = "daily"
        let end = Date().addingTimeInterval(-ago)
        j.createdTs = end.addingTimeInterval(-15)
        j.startedTs = end.addingTimeInterval(-12)
        j.finishedTs = end
        fake.send(.job(j))
        fake.send(.result(result))
        try await waitFor { m.phase == .done }
        XCTAssertNil(store.latest(nodeID: node.id, scope: scope))
        return m
    }

    private static let linked = Node(displayName: "mbp", kind: .ssh, sshUser: "fritz", sshHost: "mbp",
                                     allowDiskScan: true, cloud: CloudLink(enrolledAt: Date()))

    /// The Disks tab of an SSH host with a Cloud link: the server keeps the
    /// scans, the daily scan card shows, and the plans replace the picks.
    func testCloudHostUsage() async throws {
        let node = Self.linked
        let m = try await cloudModel(node, scope: "~", result: try ScanFixtures.result("darwin"), ago: 5 * 3_600)
        let daily = await dailyModel(FakeDailyScanAPI.lowDisk())
        var ai = FakeCleanupPlanAPI.samplePlan(state: .pending)
        ai.source = "ai"
        ai.items = Array(ai.items.prefix(3))
        ai.totalBytes = ai.items.reduce(0) { $0 + $1.bytes }
        let plans = await plansModel(FakeCleanupPlanAPI(plans: [ai, FakeCleanupPlanAPI.samplePlan(state: .expired)]))
        let vm = ServerViewModel(id: node.id, hostname: "mbp", dnsName: "", osArch: "macOS", kind: .ssh)
        try render(m, vm: vm, via: .server, scopes: ["~", "/"], name: "cloud-host-usage", daily: daily, plans: plans)
    }

    /// "What changed" of a Cloud host: the server diff with 3 levels.
    func testCloudHostWhatChanged() async throws {
        let node = Self.linked
        let w = Self.whatChangedResults(now: Date())
        let from = DiskScanRecord(nodeID: node.id, scope: "/", finishedAt: w.t0, durationMs: 0, result: w.a)
        let to = DiskScanRecord(nodeID: node.id, scope: "/", finishedAt: w.t1, durationMs: 0, result: w.b)
        // All levels, so that each folder of the server can open.
        let d = try XCTUnwrap(DiskScanDelta.make(from: from, to: to, depth: 12))
        let jobA = DiskScanJob(id: "a", nodeId: node.id.uuidString, state: .done, root: "/", finishedTs: w.t0)
        let jobB = DiskScanJob(id: "b", nodeId: node.id.uuidString, state: .done, root: "/", finishedTs: w.t1)
        let api = FakeDiskScanDiffAPI()
        api.jobs = [jobB, jobA]
        api.diff = DiskScanDiff(
            from: jobA, to: jobB, root: "/", change: d.change,
            fs: w.a.fs.flatMap { a in w.b.fs.map { b in DiskScanDiff.FS(mount: "/", fromUsed: a.used, toUsed: b.used, change: b.used - a.used) } },
            unscanned: d.unscanned.map { DiskScanDiff.Pair(from: $0.from, to: $0.to, change: $0.change) },
            entries: Self.entries(d.rows), truncated: d.truncated)
        for (r, _) in DiskScanDeltaTests.flat(d.rows) {
            api.children[r.path] = DiskScanDiff(from: jobA, to: jobB, root: "/", path: r.path, change: r.change,
                                                entries: Self.entries(r.children))
        }
        let m = DiskChangesModel(node: node, store: store, scope: "/", cloud: api)
        await m.refresh()
        XCTAssertNotNil(m.delta)
        XCTAssertTrue(store.records(nodeID: node.id).isEmpty)
        m.showShrunk = true
        // The diff splits joined names, so Library is 3 levels down and
        // DerivedData 3 levels below it. Each opens with a diff of its path.
        let deep = ["/Users/dev/Library", "/Users/dev/Library/Developer/Xcode/DerivedData", "/Users/dev/Downloads"]
        m.expanded = Self.whatChangedOpen.subtracting(deep)
        for p in deep {
            m.toggle(p)
            try await waitFor { m.loaded[p] != nil }
        }
        try write(DiskChangesView(model: m, scopeChoices: ["~", "/"]) {
            WBSegments(items: DiskSubTab.allCases, selection: .constant(DiskSubTab.changes), label: \.displayName)
        }, name: "cloud-host-what-changed")
    }

    /// The entries of a server diff: 3 levels of the rows.
    private static func entries(_ rows: [DiskDeltaRow], level: Int = 1) -> [DiskScanDiff.Entry] {
        guard level <= DiskChangesModel.cloudDepth else { return [] }
        return rows.flatMap { r in
            [DiskScanDiff.Entry(path: r.path, name: r.name, depth: level, fromBytes: r.fromBytes, toBytes: r.toBytes,
                                change: r.change, status: r.status.rawValue, file: r.isFile ? true : nil,
                                estimate: r.estimate ? true : nil)]
                + entries(r.children, level: level + 1)
        }
    }
}
