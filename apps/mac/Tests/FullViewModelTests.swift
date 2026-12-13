import XCTest
@testable import Towertail

@MainActor
final class FullViewModelTests: XCTestCase {
    private func model(_ metric: Metric = .cpu, source: LiveSource = .poll) -> FullViewModel {
        FullViewModel(context: FullViewContext(hostId: UUID(), metric: metric), source: source)
    }

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    func testContextMetricMapsToTabAndRail() {
        let cases: [(Metric, HostTab, RailMetric)] = [
            (.cpu, .overview, .cpu), (.mem, .overview, .mem), (.net, .overview, .net),
            (.disk, .disks, .disk), (.health, .health, .health),
        ]
        for (metric, tab, rail) in cases {
            let m = model(metric)
            XCTAssertEqual(m.tab, tab, "\(metric)")
            XCTAssertEqual(m.rail, rail, "\(metric)")
        }
    }

    func testFocusOpensAgentsTab() {
        let key = AgentKey(pid: 62092, start: Date(timeIntervalSince1970: 1_799_000_000))
        let focused = FullViewModel(
            context: FullViewContext(hostId: UUID(), metric: .cpu, focus: AgentFocus(key: key)), source: .poll
        )
        XCTAssertEqual(focused.tab, .agents)
        XCTAssertEqual(focused.agents.pendingFocus, key)
        let tabOnly = FullViewModel(
            context: FullViewContext(hostId: UUID(), metric: .cpu, focus: AgentFocus(key: nil)), source: .poll
        )
        XCTAssertEqual(tabOnly.tab, .agents)
        XCTAssertNil(tabOnly.agents.pendingFocus)
        XCTAssertEqual(model().tab, .overview)
    }

    func testDetailTabMapping() {
        let cases: [(HostTab, ProcessesView, DiskSubTab, DetailTab?)] = [
            (.overview, .offenders, .capacity, .processes),
            (.processes, .offenders, .capacity, .processes),
            (.processes, .ports, .capacity, .ports),
            (.agents, .offenders, .capacity, .agents),
            (.health, .offenders, .capacity, .health),
            (.disks, .offenders, .capacity, .disks),
            (.disks, .offenders, .usage, nil),
            (.disks, .offenders, .changes, nil),
            (.alerts, .offenders, .capacity, .processes),
            (.settings, .offenders, .capacity, .processes),
        ]
        for (tab, view, disk, expected) in cases {
            let m = model()
            m.tab = tab
            m.processesView = view
            m.diskSubTab = disk
            XCTAssertEqual(m.detailTab, expected, "\(tab) \(view) \(disk)")
        }
    }

    func testDefaultRangeFollowsSource() {
        XCTAssertEqual(model(source: .poll).range, .h1)
        XCTAssertEqual(model(source: .cloud).range, .h24)
    }

    func testDragOf120sOrMoreZooms() {
        let m = model()
        m.beginSelection(at: t0)
        m.updateSelection(to: t0.addingTimeInterval(120))
        m.endSelection()
        XCTAssertEqual(m.zoomRange, t0...t0.addingTimeInterval(120))
        XCTAssertNil(m.pendingSelection)
    }

    func testShortDragDoesNotZoom() {
        let m = model()
        m.beginSelection(at: t0)
        m.updateSelection(to: t0.addingTimeInterval(119))
        m.endSelection()
        XCTAssertNil(m.zoomRange)
        XCTAssertNil(m.pendingSelection)
    }

    func testEscapeUnpinsAndReturnsFalseWhenLive() {
        let m = model()
        XCTAssertFalse(m.handleEscape())
        m.pin(at: t0)
        XCTAssertTrue(m.handleEscape())
        XCTAssertTrue(m.isLive)
    }

    func testEscapeClosesProcessBeforeUnpin() {
        let m = model()
        m.pin(at: t0)
        m.openProcess = ProcessRef(key: "k", pid: 1, name: "n", cmd: "")
        XCTAssertTrue(m.handleEscape())
        XCTAssertNil(m.openProcess)
        XCTAssertFalse(m.isLive)
        XCTAssertTrue(m.handleEscape())
        XCTAssertTrue(m.isLive)
    }

    func testEscapeClearsStopConfirmFirst() {
        let m = model()
        m.pin(at: t0)
        m.openProcess = ProcessRef(key: "k", pid: 1, name: "n", cmd: "")
        m.agents.confirmStop = .idle
        XCTAssertTrue(m.handleEscape())
        XCTAssertNil(m.agents.confirmStop)
        XCTAssertNotNil(m.openProcess)
        XCTAssertFalse(m.isLive)
    }

    func testCompareOpensProcessesTab() {
        let m = model()
        let ref = ProcessRef(key: "k", pid: 1, name: "n", cmd: "")
        m.compare(ref)
        XCTAssertEqual(m.tab, .processes)
        XCTAssertEqual(m.offenderSelected, ref)
    }

    func testSpacePinsNewestThenReturnsToLive() {
        let m = model()
        m.pinLatest(t0)
        XCTAssertEqual(m.mode, .pinned(t0))
        m.pinLatest(t0)
        XCTAssertTrue(m.isLive)
    }

    func testStepPinClampsToWindowAndNow() {
        let m = model()
        let now = t0.addingTimeInterval(7_200)
        m.pin(at: now)
        XCTAssertTrue(m.stepPin(by: 1, span: 5, now: now))
        XCTAssertEqual(m.mode, .pinned(now))
        m.pin(at: now.addingTimeInterval(-3_598))
        XCTAssertTrue(m.stepPin(by: -1, span: 5, now: now))
        XCTAssertEqual(m.mode, .pinned(now.addingTimeInterval(-3_600)))
        XCTAssertTrue(m.stepPin(by: 1, span: 5, now: now))
        XCTAssertEqual(m.mode, .pinned(now.addingTimeInterval(-3_595)))
    }

    func testStepPinIgnoredWhenLive() {
        let m = model()
        XCTAssertFalse(m.stepPin(by: 1, span: 5, now: t0))
    }

    func testRangeChangeClearsZoomAndPin() {
        let m = model()
        m.zoomRange = t0...t0.addingTimeInterval(600)
        m.pin(at: t0)
        m.hoverAt = t0
        m.range = .h6
        XCTAssertNil(m.zoomRange)
        XCTAssertNil(m.hoverAt)
        XCTAssertTrue(m.isLive)
    }

    func testRailChangeClearsSortOverride() {
        let m = model()
        m.procSortOverride = .io
        XCTAssertEqual(m.procSort, .io)
        m.rail = .mem
        XCTAssertNil(m.procSortOverride)
        XCTAssertEqual(m.procSort, .rss)
    }

    func testRangeAvailabilityFollowsOldestData() {
        let m = model()
        let now = t0
        XCTAssertTrue(m.isAvailable(.h1, oldest: nil, now: now))
        XCTAssertFalse(m.isAvailable(.h6, oldest: nil, now: now))
        XCTAssertFalse(m.isAvailable(.h6, oldest: now.addingTimeInterval(-1_800), now: now))
        XCTAssertTrue(m.isAvailable(.h6, oldest: now.addingTimeInterval(-3_600), now: now))
        XCTAssertFalse(m.isAvailable(.h24, oldest: now.addingTimeInterval(-3_600), now: now))
    }

    /// A new sign-in gives a new client. The daily scan and plan models then use it.
    func testDiskModelsFollowANewClient() {
        let m = model()
        let node = Node(displayName: "mbp", kind: .ssh, sshUser: "fritz", sshHost: "mbp", cloud: CloudLink(enrolledAt: Date()))
        let dailyA = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk())
        let dailyB = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk())
        let daily = m.dailyScanModel(for: node, api: dailyA)
        XCTAssertTrue(m.dailyScanModel(for: node, api: dailyA) === daily)
        XCTAssertFalse(m.dailyScanModel(for: node, api: dailyB) === daily)

        let plansA = FakeCleanupPlanAPI(), plansB = FakeCleanupPlanAPI()
        let plans = m.cleanupPlansModel(for: node, api: plansA, feed: nil, webURL: nil)
        XCTAssertTrue(m.cleanupPlansModel(for: node, api: plansA, feed: nil, webURL: nil) === plans)
        XCTAssertFalse(m.cleanupPlansModel(for: node, api: plansB, feed: nil, webURL: nil) === plans)
    }
}
