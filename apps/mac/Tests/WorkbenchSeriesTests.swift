import XCTest
@testable import Towertail

@MainActor
final class WorkbenchSeriesTests: XCTestCase {
    private let to = Date(timeIntervalSince1970: 1_800_000_000)
    private var window: ClosedRange<Date> { to.addingTimeInterval(-86_400)...to }

    func testOneRequestPerTabAndWindow() async {
        let fake = FakeCloudLoader()
        let sut = WorkbenchSeries()
        let host = FakeCloudLoader.node
        await sut.load(host: host, tab: .overview, window: window, step: .seconds(60), loader: fake)
        await sut.load(host: host, tab: .overview, window: window, step: .seconds(60), loader: fake)
        XCTAssertEqual(fake.windowCalls.count, 1)
        await sut.load(host: host, tab: .health, window: window, step: .seconds(60), loader: fake)
        XCTAssertEqual(fake.windowCalls.count, 2)
        await sut.load(host: host, tab: .alerts, window: window, step: .seconds(60), loader: fake)
        XCTAssertEqual(fake.windowCalls.count, 2)
        let later = window.lowerBound.addingTimeInterval(60)...window.upperBound.addingTimeInterval(60)
        await sut.load(host: host, tab: .overview, window: later, step: .seconds(60), loader: fake)
        XCTAssertEqual(fake.windowCalls.count, 3)
        XCTAssertLessThanOrEqual(fake.windowCalls.map(\.metrics.count).max() ?? 0, 16)
    }

    func testHealthTabMetricsAtMost16() {
        for linux in [true, false] {
            let names = WorkbenchSeries.metrics(for: .health, linux: linux)
            XCTAssertLessThanOrEqual(names.count, 16, "linux \(linux)")
            XCTAssertEqual(Set(names).count, names.count)
            for m in WorkbenchSeries.checkMetrics { XCTAssertTrue(names.contains(m), m) }
        }
        XCTAssertFalse(WorkbenchSeries.metrics(for: .overview, linux: true).contains("sample_time"))
    }

    func testHealthTabAsksForNFSNamesOnlyWithNFSBlock() async {
        for linux in [true, false] {
            let plain = WorkbenchSeries.metrics(for: .health, linux: linux)
            let nfs = WorkbenchSeries.metrics(for: .health, linux: linux, nfs: true)
            XCTAssertFalse(plain.contains("nfs_mounts"))
            XCTAssertTrue(nfs.contains("nfs_mounts") && nfs.contains("nfs_resets"))
            XCTAssertLessThanOrEqual(nfs.count, 24)
            XCTAssertEqual(Set(nfs).count, nfs.count)
        }
        XCTAssertFalse(WorkbenchSeries.metrics(for: .overview, linux: false, nfs: true).contains("nfs_mounts"))

        let fake = FakeCloudLoader()
        let sut = WorkbenchSeries()
        await sut.load(host: FakeCloudLoader.node, tab: .health, window: window, step: .seconds(60), loader: fake)
        XCTAssertFalse(fake.windowCalls[0].metrics.contains("nfs_mounts"))
        await sut.load(host: FakeCloudLoader.node, tab: .health, window: window, step: .seconds(60), nfs: true, loader: fake)
        XCTAssertEqual(fake.windowCalls.count, 2)
        XCTAssertTrue(fake.windowCalls[1].metrics.contains("nfs_mounts"))
        await sut.load(host: FakeCloudLoader.node, tab: .health, window: window, step: .seconds(60), nfs: true, loader: fake)
        XCTAssertEqual(fake.windowCalls.count, 2)
    }

    func testOlderServerLoadsHealthWithoutNFSNames() async {
        let fake = FakeCloudLoader()
        fake.rejectedMetrics = Set(WorkbenchSeries.nfsMetrics)
        fake.windowSeries["procs"] = [(to, 300)]
        let sut = WorkbenchSeries()
        await sut.load(host: FakeCloudLoader.node, tab: .health, window: window, step: .seconds(60), nfs: true, loader: fake)
        XCTAssertNil(sut.error)
        XCTAssertEqual(fake.windowCalls.count, 2)
        XCTAssertFalse(fake.windowCalls[1].metrics.contains("nfs_mounts"))
        XCTAssertEqual(sut.series["procs"]?.first?.v, 300)
    }

    func testScorePointsUseNFSSeries() async {
        let fake = FakeCloudLoader()
        fake.windowSeries["nfs_mounts"] = [(to, 1400)]
        fake.windowSeries["nfs_resets"] = [(to, 1400)]
        let sut = WorkbenchSeries()
        await sut.load(host: FakeCloudLoader.node, tab: .health, window: window, step: .seconds(60), nfs: true, loader: fake)
        let t = MetricThresholds.defaults
        let loud = sut.scorePoints(thresholds: t, muted: .empty, linux: false)
        XCTAssertEqual(loud.last?.v ?? 100, HealthScore.score(value: 1400, warn: 100, critical: 500), accuracy: 0.01)
        XCTAssertLessThan(loud.last?.v ?? 100, 40)
        let quiet = sut.scorePoints(thresholds: t, muted: MutedSignals([.nfsMounts, .nfsResets]), linux: false)
        XCTAssertTrue(quiet.isEmpty || (quiet.last?.v ?? 0) > 80)
    }

    func testOlderServerLoadsHealthWithoutCheckMetrics() async {
        let fake = FakeCloudLoader()
        fake.rejectedMetrics = Set(WorkbenchSeries.checkMetrics)
        fake.windowSeries["procs"] = [(to, 300)]
        let sut = WorkbenchSeries()
        await sut.load(host: FakeCloudLoader.node, tab: .health, window: window, step: .seconds(60), loader: fake)
        XCTAssertNil(sut.error)
        XCTAssertEqual(fake.windowCalls.count, 2)
        XCTAssertFalse(fake.windowCalls[1].metrics.contains("docker_volumes"))
        XCTAssertEqual(sut.series["procs"]?.first?.v, 300)
    }

    func testScorePointsUseCheckSeries() async {
        let fake = FakeCloudLoader()
        fake.windowSeries["docker_volumes"] = [(to, 250)]
        fake.windowSeries["sample_time"] = [(to, 1)]
        let sut = WorkbenchSeries()
        await sut.load(host: FakeCloudLoader.node, tab: .health, window: window, step: .seconds(60), loader: fake)
        let t = MetricThresholds.defaults
        let loud = sut.scorePoints(thresholds: t, muted: .empty, linux: false)
        XCTAssertEqual(loud.last?.v ?? 100, HealthScore.score(value: 250, warn: 50, critical: 200), accuracy: 0.01)
        let quiet = sut.scorePoints(thresholds: t, muted: MutedSignals([.dockerVolumes]), linux: false)
        XCTAssertGreaterThan(quiet.last?.v ?? 0, 81)
    }

    func testLivePointsAppendAfterLastRestPoint() async {
        let fake = FakeCloudLoader()
        fake.windowSeries["cpu"] = [(to.addingTimeInterval(-20), 50), (to.addingTimeInterval(-10), 100)]
        let sut = WorkbenchSeries()
        await sut.load(host: FakeCloudLoader.node, tab: .overview, window: window, step: .seconds(10), loader: fake)
        XCTAssertEqual(sut.series["cpu"]?.map(\.v), [0.5, 1.0])
        var live = MetricSeries()
        live.append(MetricPoint(t: to.addingTimeInterval(-15), v: 0.9))
        live.append(MetricPoint(t: to.addingTimeInterval(-5), v: 0.2))
        let points = sut.points("cpu", live: live)
        XCTAssertEqual(points.map(\.v), [0.5, 1.0, 0.2])
    }

    func testErrorKeepsOldSeriesAndSetsMessage() async {
        let fake = FakeCloudLoader()
        fake.windowSeries["cpu"] = [(to, 10)]
        let sut = WorkbenchSeries()
        await sut.load(host: FakeCloudLoader.node, tab: .overview, window: window, step: .seconds(10), loader: fake)
        fake.failWindow = FakeCloudError.missing
        let next = window.lowerBound.addingTimeInterval(60)...window.upperBound.addingTimeInterval(60)
        await sut.load(host: FakeCloudLoader.node, tab: .overview, window: next, step: .seconds(10), loader: fake)
        XCTAssertNotNil(sut.error)
        XCTAssertEqual(sut.series["cpu"]?.count, 1)
    }

    func testFactsMapDetail() {
        let d: RemoteProcessDetail = FakeCloudLoader.decode("""
        {"node_id":"\(FakeCloudLoader.node)","key":"k","name":"go","repo":"towertail","from":"2026-04-20T11:00:00Z","to":"2026-04-20T12:00:00Z",
         "resolution":"10s","points":[],"facts":{"seen_at":"2026-04-20T11:59:50Z","pid":7,"user":"root","listen_tcp":[8080],"listen_udp":[53]}}
        """)
        let f = CloudProcessSource.facts(d)
        XCTAssertEqual(f.ports, ["tcp 8080", "udp 53"])
        XCTAssertEqual(f.repo, "towertail")
        XCTAssertEqual(f.user, "root")
    }

    func testDetailWithNoFactsKeepsRepo() async throws {
        let fake = FakeCloudLoader()
        fake.detail = FakeCloudLoader.decode("""
        {"node_id":"\(FakeCloudLoader.node)","key":"k","name":"go","repo":"towertail","from":"2026-04-20T11:00:00Z","to":"2026-04-20T12:00:00Z",
         "resolution":"1m","points":[{"ts":"2026-04-20T11:59:00Z","cpu_pct":5,"rss":100}]}
        """)
        let src = CloudProcessSource(host: FakeCloudLoader.node, loader: fake)
        let ref = ProcessRef(key: "k", pid: nil, name: "go", cmd: "")
        let d = try await src.detail(of: ref, window: window)
        XCTAssertEqual(d.facts.repo, "towertail")
        XCTAssertEqual(d.cpu.count, 1)
        XCTAssertTrue(d.io.isEmpty)
        XCTAssertEqual(fake.processCalls, ["k"])
    }
}
