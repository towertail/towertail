import XCTest
@testable import Towertail

@MainActor
final class DiskUsageModelTests: XCTestCase {
    private var url: URL!
    private var store: DiskScanStore!
    private let node = Node.localMac()

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("tt-usage-\(UUID().uuidString).sqlite")
        store = DiskScanStore(url: url)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: url)
    }

    func testIdleToRunningToDone() async throws {
        let r = try ScanFixtures.result("darwin")
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "~")
        XCTAssertEqual(m.phase, .idle)
        XCTAssertNil(m.record)

        m.start()
        XCTAssertTrue(m.isRunning)
        try await waitFor { fake.current != nil }
        XCTAssertEqual(fake.requestList, [DiskScanRequest()])
        fake.send(.progress(DiskScanProgress(files: 10, bytes: 500)))
        try await waitFor { m.progress?.files == 10 }

        fake.send(.result(r))
        try await waitFor { m.phase == .done }
        XCTAssertEqual(m.result, r)
        XCTAssertEqual(store.latest(nodeID: node.id, scope: "~")?.result, r)
        // Default selection: all safe recommendations.
        let safe = Set(r.recs.filter { $0.group == .safe }.map(\.id))
        XCTAssertEqual(m.selected, safe)
        XCTAssertEqual(m.selectedBytes, r.recs.filter { $0.group == .safe }.reduce(0) { $0 + $1.bytes })
    }

    /// A Cloud host: the result stays in the model, the store gets no result and no pick.
    func testCloudHostKeepsNoLocalResultOrPicks() async throws {
        let r = try ScanFixtures.result("darwin")
        let linked = Node(displayName: "mbp", kind: .ssh, sshUser: "dev", sshHost: "mbp",
                          cloud: CloudLink(enrolledAt: Date()))
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: linked, store: store, scanner: fake, scope: "~", inCloud: true)
        m.start()
        try await waitFor { fake.current != nil }
        let done = Date(timeIntervalSince1970: 1_790_000_000)
        fake.send(.job(DiskScanJob(id: "j1", nodeId: linked.id.uuidString, state: .done, finishedTs: done)))
        fake.send(.result(r))
        try await waitFor { m.phase == .done }

        XCTAssertEqual(m.result, r)
        XCTAssertEqual(m.record?.finishedAt, done)
        XCTAssertNil(store.latest(nodeID: linked.id, scope: "~"))
        XCTAssertTrue(m.selected.isEmpty)

        m.add(["Movies"])
        if let rec = r.recs.first {
            m.toggle(rec.id)
            m.hide(rec)
        }
        XCTAssertTrue(m.picks.isEmpty)
        XCTAssertTrue(m.selected.isEmpty)
        XCTAssertTrue(store.picks(nodeID: linked.id, scope: "~").isEmpty)

        // The shown result stays for the scope, also after a scope change.
        m.setScope("/")
        XCTAssertNil(m.record)
        m.setScope("~")
        XCTAssertEqual(m.result, r)
    }

    func testRealLocalScanEndToEnd() async throws {
        let bin = try ScanFixtures.samplerWithScan()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appendingPathComponent(".npm/_cacache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2_000_000).write(to: cache.appendingPathComponent("blob"))
        let m = DiskUsageModel(node: node, store: store, scanner: LocalDiskScanner(binary: bin), scope: dir.path)
        m.start()
        try await waitFor(timeout: 30) { m.phase != .running(nil) && !m.isRunning }
        XCTAssertEqual(m.phase, .done)
        XCTAssertGreaterThanOrEqual(m.result?.scannedBytes ?? 0, 2_000_000)
        XCTAssertEqual(store.latest(nodeID: node.id, scope: dir.path)?.result, m.result)
    }

    func testCancelReturnsToIdleAndCancelsStream() async throws {
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "/")
        m.start()
        try await waitFor { fake.current != nil }
        XCTAssertEqual(fake.requestList.first?.root, "/")
        m.cancel()
        XCTAssertEqual(m.phase, .idle)
        try await waitFor { fake.cancelCount == 1 }
        // A late event does not change the state.
        fake.send(.progress(DiskScanProgress(files: 1)))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(m.phase, .idle)
    }

    func testFailureFromErrorLineAndThrow() async throws {
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "~")
        m.start()
        try await waitFor { fake.current != nil }
        fake.send(.error("lstat /x: permission denied"))
        fake.finish()
        try await waitFor { m.phase == .failed("lstat /x: permission denied") }

        m.start()
        try await waitFor { fake.requestList.count == 2 }
        fake.finish(throwing: DiskScanError.noOutput(seconds: 60))
        try await waitFor { m.phase == .failed("The sampler sent no data for 60 s.") }

        m.start()
        try await waitFor { fake.requestList.count == 3 }
        fake.finish()
        try await waitFor { m.phase == .failed("The scan stopped without a result.") }
    }

    func testSelectionAndScript() throws {
        let r = try ScanFixtures.result("linux")
        store.save(nodeID: node.id, scope: "/", result: r)
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "/")
        XCTAssertEqual(m.result, r)
        m.clearSelection()
        XCTAssertEqual(m.selectedBytes, 0)
        let review = try XCTUnwrap(r.recs.first { $0.group == .review })
        m.toggle(review.id)
        XCTAssertEqual(m.selectedBytes, review.bytes)
        XCTAssertEqual(m.selectedNodeIDs, Set(review.nodeIDs))
        XCTAssertTrue(m.script(local: true)?.text.contains(review.cmd.sh[0]) ?? false)
        m.toggle(review.id)
        XCTAssertTrue(m.selected.isEmpty)
        m.selectSafe()
        XCTAssertEqual(m.selected, m.defaultSelection)
    }

    func testExplorerFocusAndNoAccessTile() throws {
        let r = try ScanFixtures.result("linux")
        store.save(nodeID: node.id, scope: "/", result: r)
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "/")
        let est = try XCTUnwrap(r.noAccess.bytesEst)
        XCTAssertEqual(m.mapNodes.last?.cat, DiskCategory.none)
        XCTAssertEqual(m.mapTotal, r.tree.bytes + est)
        let folder = try XCTUnwrap(r.tree.children.first { !$0.children.isEmpty })
        m.open(folder.name)
        XCTAssertEqual(m.focus, [folder.name])
        XCTAssertEqual(m.mapNodes.map(\.name), folder.children.map(\.name))
        m.goUp(to: 0)
        XCTAssertEqual(m.focus, [])
        m.open("does-not-exist")
        XCTAssertEqual(m.focus, [])
    }

    func testStaleAndScopeChange() throws {
        let r = try ScanFixtures.result("darwin")
        var now = Date()
        store.save(nodeID: node.id, scope: "~", result: r, finishedAt: now)
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "~", now: { now })
        XCTAssertFalse(m.isStale)
        now = now.addingTimeInterval(25 * 3600)
        XCTAssertTrue(m.isStale)
        m.setScope("/")
        XCTAssertNil(m.record)
        m.setScope("~")
        XCTAssertNotNil(m.record)
    }

    func testAddRemoveAndToggleTiles() throws {
        let r = try ScanFixtures.result("darwin")
        store.save(nodeID: node.id, scope: "~", result: r)
        let m = DiskUsageModel(node: node, store: store, scanner: FakeDiskScanner(), scope: "~")
        let base = m.selectedBytes

        XCTAssertEqual(m.mark(["Movies"]), .none)
        m.add(["Movies"])
        XCTAssertEqual(m.mark(["Movies"]), .mine(on: true))
        XCTAssertEqual(m.mineItems.map(\.label), ["Movies/"])
        XCTAssertEqual(m.mineItems.first?.displayPath, "~/Movies")
        XCTAssertEqual(m.selectedBytes, base + 5_000_000_000)
        XCTAssertTrue(m.script(local: true)?.text.contains(#"rm -rf -- "$HOME"/'Movies'"#) ?? false)
        XCTAssertTrue(m.holdsSelection(["Movies"]))

        m.toggleTile(["Movies"])
        XCTAssertEqual(m.mark(["Movies"]), .mine(on: false))
        XCTAssertEqual(m.selectedBytes, base)
        XCTAssertEqual(m.mineItems.count, 1)

        // A parent takes in the items below it, and covers its tiles.
        m.add(["Projects", "api"])
        m.add(["Projects"])
        XCTAssertEqual(m.mineItems.map(\.displayPath), ["~/Movies", "~/Projects"])
        XCTAssertEqual(m.mark(["Projects", "web"]), .covered(by: "Projects"))
        m.add(["Projects", "web"])
        XCTAssertEqual(m.mineItems.count, 2)
        m.remove(["Projects"])
        XCTAssertEqual(m.mineItems.map(\.displayPath), ["~/Movies"])

        // A tile with a recommendation uses the recommendation.
        let installers = try XCTUnwrap(r.recs.first { $0.id == "installers" })
        XCTAssertEqual(m.mark(["Downloads"]), .rule(installers, on: m.selected.contains("installers")))
        m.remove(["Downloads"])
        XCTAssertTrue(m.isHidden(installers))
        XCTAssertEqual(m.hiddenRecs, [installers])
        XCTAssertFalse(m.visibleRecs.contains(installers))
        XCTAssertEqual(m.mark(["Downloads"]), .none)
        m.add(["Downloads"])
        XCTAssertFalse(m.isHidden(installers))
        XCTAssertTrue(m.selected.contains("installers"))
        XCTAssertEqual(m.mark(["Downloads", "Docker.dmg"]), .covered(by: "Downloads"))

        m.add(["Movies"])
        m.clearSelection()
        XCTAssertEqual(m.selectedCount, 0)
        XCTAssertEqual(m.mineItems.map(\.on), [false])
    }

    func testPicksStayAcrossRescanAndGoneItemsLeave() async throws {
        let r = try ScanFixtures.result("darwin")
        store.save(nodeID: node.id, scope: "~", result: r)
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "~")
        let go = try XCTUnwrap(r.recs.first { $0.id == "go-build-cache" })
        m.hide(go)
        m.add(["Movies"])
        m.add([".Trash"])

        var next = r
        next.tree.c?.removeAll { $0.name == ".Trash" }
        m.start()
        try await waitFor { fake.current != nil }
        fake.send(.result(next))
        try await waitFor { m.phase == .done }
        XCTAssertEqual(m.notice, "~/.Trash is gone, so it left the cleanup list.")
        XCTAssertEqual(m.mineItems.map(\.displayPath), ["~/Movies"])
        XCTAssertTrue(m.isHidden(go))
        XCTAssertFalse(m.selected.contains(go.id))

        let again = DiskUsageModel(node: node, store: store, scanner: fake, scope: "~")
        XCTAssertEqual(again.mineItems.map(\.displayPath), ["~/Movies"])
        XCTAssertTrue(again.isHidden(go))
        XCTAssertNil(again.notice)
        XCTAssertTrue(DiskUsageModel(node: node, store: store, scanner: fake, scope: "/").picks.isEmpty)
    }

    func testRefreshMergesKeepsFocusAndDropsGoneItems() async throws {
        let r = try ScanFixtures.result("darwin")
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        store.save(nodeID: node.id, scope: "~", result: r, finishedAt: t0)
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "~")
        let slack = ["Library", "Application Support/Slack/Cache"]
        m.add(slack + ["data_1"])
        m.open("Library")

        m.refresh(slack)
        XCTAssertEqual(m.refreshing, slack)
        XCTAssertTrue(m.isBusy)
        XCTAssertFalse(m.isRunning)
        try await waitFor { fake.current != nil }
        let root = "/Users/dev/Library/Application Support/Slack/Cache"
        XCTAssertEqual(fake.requestList, [DiskScanRequest(root: root, maxDepth: 2, minBytes: 50_000_000, minFrac: 0, refreshOf: "~")])
        m.refresh(["Movies"])
        XCTAssertEqual(fake.requestList.count, 1)

        fake.send(.progress(DiskScanProgress(files: 1)))
        fake.send(.result(DiskScanResult(root: root, os: "darwin", hostname: "mac", home: "/Users/dev",
                                         startedTs: "", scannedBytes: 100_000_000,
                                         tree: DiskNode(n: root, b: 100_000_000))))
        try await waitFor { m.refreshing == nil }
        XCTAssertEqual(m.notice, "Cache refreshed. 600 MB less than before. "
            + "~/Library/Application Support/Slack/Cache/data_1 is gone, so it left the cleanup list.")
        XCTAssertEqual(m.focus, ["Library"])
        XCTAssertEqual(m.result?.tree.bytes, r.tree.bytes - 600_000_000)
        XCTAssertEqual(m.record?.finishedAt, t0)
        XCTAssertEqual(m.result?.refreshed.map(\.path), [root])
        XCTAssertTrue(m.mineItems.isEmpty)
        XCTAssertEqual(store.records(nodeID: node.id, scope: "~").count, 1)
        XCTAssertEqual(m.phase, .idle)
    }

    func testRefreshOfFileUsesFolderAndFailureKeepsResult() async throws {
        let r = try ScanFixtures.result("darwin")
        store.save(nodeID: node.id, scope: "~", result: r)
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "~")
        m.refresh(["Movies", "clip.mov"])
        try await waitFor { fake.current != nil }
        XCTAssertEqual(fake.requestList.first?.root, "/Users/dev/Movies")
        XCTAssertEqual(m.refreshing, ["Movies"])
        fake.send(.error("boom"))
        try await waitFor { m.refreshing == nil }
        XCTAssertEqual(m.notice, "The refresh failed: boom. The map shows the previous result.")
        XCTAssertEqual(m.result, r)

        m.refresh([])
        XCTAssertTrue(m.isRunning)
        XCTAssertNil(m.refreshing)
        try await waitFor { fake.requestList.count == 2 }
        XCTAssertEqual(fake.requestList.last, DiskScanRequest())
    }

    func testRefreshHandsOverToRunningFullScan() async throws {
        let r = try ScanFixtures.result("darwin")
        store.save(nodeID: node.id, scope: "~", result: r)
        let fake = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: fake, scope: "~")
        m.refresh(["Movies"])
        try await waitFor { fake.current != nil }
        fake.send(.job(DiskScanJob(id: "j", nodeId: node.id.uuidString, state: .running, progress: DiskScanProgress(files: 4))))
        try await waitFor { m.isRunning }
        XCTAssertNil(m.refreshing)
        XCTAssertEqual(m.progress?.files, 4)
        var next = r
        next.hostname = "next"
        fake.send(.result(next))
        try await waitFor { m.phase == .done }
        XCTAssertEqual(m.result?.hostname, "next")
        XCTAssertEqual(store.records(nodeID: node.id, scope: "~").count, 2)
    }

    // MARK: Cleanup run

    private func cleanupResult(top: Bool = false) -> DiskScanResult {
        func rec(_ id: String, _ node: String) -> DiskRec {
            DiskRec(id: id, group: .safe, label: id, path: "~/\(id)", bytes: 10, nodeIDs: [node],
                    cmd: DiskRecCmd(sh: ["rm -rf -- \"$HOME/\(id)\""]))
        }
        return DiskScanResult(
            root: "/Users/dev", os: "darwin", hostname: "mac", home: "/Users/dev",
            startedTs: "2026-10-16T09:00:00Z", scannedBytes: 40,
            tree: DiskNode(n: "/Users/dev", b: 40, c: [
                DiskNode(n: "Library/Caches", b: 20, c: [DiskNode(n: "a", b: 10, id: "n1"), DiskNode(n: "b", b: 10, id: "n2")]),
                DiskNode(n: "Projects", b: 10, c: [DiskNode(n: "node_modules", b: 10, id: "n3")]),
                DiskNode(n: "top", b: 10, id: "n4"),
            ]),
            recs: top ? [rec("top", "n4")] : [rec("a", "n1"), rec("b", "n2"), rec("nm", "n3")]
        )
    }

    private func cleanupModel(_ process: FakeCleanupProcess, top: Bool = false) -> (DiskUsageModel, FakeDiskScanner) {
        store.save(nodeID: node.id, scope: "~", result: cleanupResult(top: top))
        let scanner = FakeDiskScanner()
        let m = DiskUsageModel(node: node, store: store, scanner: scanner, scope: "~",
                               cleanup: CleanupRunner(process: process))
        return (m, scanner)
    }

    func testRunCleanupRefreshesFoldersAfterSuccess() async throws {
        let (m, scanner) = cleanupModel(FakeCleanupProcess(preset: [
            .stdout(Data("[1/3] a\n[2/3] b\n[3/3] nm\n".utf8)), .exit(0),
        ]))
        let plan = try m.runPlan(via: .local, hostLabel: "this Mac")
        XCTAssertEqual(plan.script.count, 3)
        XCTAssertEqual(m.cleanupFolders(for: plan), [["Library/Caches"], ["Projects"]])
        m.runCleanup(plan)
        try await waitFor { scanner.requestList.count == 1 }
        XCTAssertEqual(m.cleanup.outcome?.succeeded, true)
        XCTAssertEqual(scanner.requestList[0].root, "/Users/dev/Library/Caches")
        scanner.send(.error("boom"))
        try await waitFor { scanner.requestList.count == 2 }
        XCTAssertEqual(scanner.requestList[1].root, "/Users/dev/Projects")
        XCTAssertEqual(scanner.requestList[1].refreshOf, "~")
        scanner.send(.error("boom"))
        try await waitFor { m.refreshing == nil }
        XCTAssertEqual(scanner.requestList.count, 2)
        XCTAssertFalse(m.isBusy)
    }

    func testRunCleanupNoRefreshWhenNotRan() async throws {
        let (m, scanner) = cleanupModel(FakeCleanupProcess(preset: [
            .stderr(Data("Permission denied (publickey).\n".utf8)), .exit(255),
        ]))
        m.runCleanup(try m.runPlan(via: .local, hostLabel: "this Mac"))
        try await waitFor { m.cleanup.outcome != nil }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(scanner.requestList.isEmpty)
        XCTAssertEqual(m.notice, "The cleanup did not run on this Mac.")
    }

    func testRunCleanupFallsBackToFullScan() async throws {
        let (m, scanner) = cleanupModel(FakeCleanupProcess(preset: [.stdout(Data("[1/1] top\n".utf8)), .exit(0)]), top: true)
        let plan = try m.runPlan(via: .local, hostLabel: "this Mac")
        XCTAssertNil(m.cleanupFolders(for: plan))
        m.runCleanup(plan)
        try await waitFor { scanner.requestList.count == 1 }
        XCTAssertEqual(scanner.requestList, [DiskScanRequest()])
        XCTAssertTrue(m.isRunning)
        m.cancel()
    }

    func testBusyWhileCleanupRuns() async throws {
        let process = FakeCleanupProcess()
        let (m, scanner) = cleanupModel(process)
        m.runCleanup(try m.runPlan(via: .local, hostLabel: "this Mac"))
        XCTAssertTrue(m.cleanup.isRunning)
        XCTAssertTrue(m.isBusy)
        XCTAssertThrowsError(try m.runPlan(via: .local, hostLabel: "this Mac")) {
            XCTAssertEqual($0 as? CleanupRunError, .busy)
        }
        m.start()
        m.refresh(["Projects"])
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(scanner.requestList.isEmpty)
        m.cleanup.cancel()
        XCTAssertFalse(m.isBusy)
    }
}
