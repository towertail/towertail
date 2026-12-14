import XCTest
@testable import Towertail

final class NFSAlertTrackerTests: XCTestCase {
    private let limits = HealthLimits.defaults
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func info(_ mounts: Int, resets: Int = 0, source: String = "OrbStack", log: Bool = true) -> NFSInfo {
        NFSInfo(windowS: 600, log: log, sources: [NFSSource(source: source, mountsPerH: mounts, resetsPerH: resets)])
    }

    /// Records one sample each 30 s from `from` for `seconds`.
    @discardableResult
    private func feed(
        _ tracker: inout NFSAlertTracker, _ nfs: NFSInfo?, from: Double, seconds: Double,
        muted: MutedSignals = .empty
    ) -> [NFSAlertTracker.Change] {
        var out: [NFSAlertTracker.Change] = []
        var t = from
        while t <= from + seconds {
            out += tracker.record(nfs, limits: limits, muted: muted, tolerance: 0.8, at: t0.addingTimeInterval(t))
            t += 30
        }
        return out
    }

    func testOpensAfter600Seconds() {
        var tracker = NFSAlertTracker()
        let early = feed(&tracker, info(1408, resets: 1402), from: 0, seconds: 540)
        XCTAssertTrue(early.isEmpty)
        XCTAssertTrue(tracker.open.isEmpty)
        XCTAssertEqual(tracker.tint(at: t0), .nominal)

        let opened = feed(&tracker, info(1408, resets: 1402), from: 570, seconds: 60)
        XCTAssertEqual(opened.map(\.kind), [.opened])
        XCTAssertEqual(opened.first?.alert.source, "OrbStack")
        XCTAssertEqual(opened.first?.alert.tint, .critical)
        XCTAssertEqual(tracker.open.count, 1)
        XCTAssertEqual(tracker.tint(at: t0), .critical)
    }

    func testShortBurstDoesNotOpen() {
        var tracker = NFSAlertTracker()
        feed(&tracker, info(0), from: 0, seconds: 300)
        feed(&tracker, info(1408, resets: 1402), from: 330, seconds: 120)
        let calm = feed(&tracker, info(0), from: 480, seconds: 600)
        XCTAssertTrue(calm.isEmpty)
        XCTAssertTrue(tracker.open.isEmpty)
    }

    func testEscalatesFromWarnToCritical() {
        var tracker = NFSAlertTracker()
        let warn = feed(&tracker, info(150), from: 0, seconds: 660)
        XCTAssertEqual(warn.map(\.kind), [.opened])
        XCTAssertEqual(tracker.open.first?.tint, .warn)
        let hot = feed(&tracker, info(600), from: 690, seconds: 600)
        XCTAssertEqual(hot.map(\.kind), [.escalated])
        XCTAssertEqual(tracker.open.first?.tint, .critical)
    }

    func testClosesWhenSourceGoes() {
        var tracker = NFSAlertTracker()
        feed(&tracker, info(1408, resets: 1402), from: 0, seconds: 660)
        XCTAssertEqual(tracker.open.count, 1)
        let closed = tracker.record(nil, limits: limits, tolerance: 0.8, at: t0.addingTimeInterval(700))
        XCTAssertEqual(closed.map(\.kind), [.closed])
        XCTAssertTrue(tracker.open.isEmpty)
        XCTAssertEqual(tracker.tint(at: t0), .nominal)
    }

    func testOneAlertForEachSource() {
        var tracker = NFSAlertTracker()
        let both = NFSInfo(windowS: 600, log: true, sources: [
            NFSSource(source: "OrbStack", mountsPerH: 1408, resetsPerH: 0),
            NFSSource(source: "nas01", mountsPerH: 150, resetsPerH: 0),
        ])
        feed(&tracker, both, from: 0, seconds: 660)
        XCTAssertEqual(tracker.open.map(\.source), ["OrbStack", "nas01"], "worst first")
    }

    func testResetsNeedTheLogAndMuteLeavesRateOut() {
        var noLog = NFSAlertTracker()
        feed(&noLog, info(0, resets: 1402, log: false), from: 0, seconds: 660)
        XCTAssertTrue(noLog.open.isEmpty)

        var muted = NFSAlertTracker()
        feed(&muted, info(1408, resets: 0), from: 0, seconds: 660, muted: MutedSignals([.nfsMounts]))
        XCTAssertTrue(muted.open.isEmpty)
    }

    func testSnoozeStopsTheTintUntilTheSetTime() {
        var tracker = NFSAlertTracker()
        feed(&tracker, info(1408, resets: 1402), from: 0, seconds: 660)
        let until = t0.addingTimeInterval(660 + 3600)
        tracker.snooze(source: "OrbStack", until: until)
        XCTAssertEqual(tracker.tint(at: t0.addingTimeInterval(700)), .nominal)
        XCTAssertEqual(tracker.open.count, 1, "the alert stays in the list")
        XCTAssertEqual(tracker.open.first?.isSnoozed(at: t0.addingTimeInterval(700)), true)
        XCTAssertEqual(tracker.nextExpiry(after: t0.addingTimeInterval(700)), until)
        XCTAssertEqual(tracker.tint(at: until.addingTimeInterval(1)), .critical)
    }
}
