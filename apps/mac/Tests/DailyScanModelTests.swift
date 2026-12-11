import XCTest
@testable import Towertail

@MainActor
final class DailyScanModelTests: XCTestCase {
    private let ny = TimeZone(identifier: "America/New_York")!

    private func date(_ s: String) -> Date { SampleCodec.parseRFC3339UTC(s)! }

    private func model(_ api: FakeDailyScanAPI, now: String = "2026-01-15T12:00:00Z") -> DailyScanModel {
        let t = date(now)
        return DailyScanModel(nodeID: UUID(), api: api, now: { t }, timeZone: ny)
    }

    func testUTCHourOfLocalThreeAM() {
        XCTAssertEqual(DailyScanModel.utcHour(ofLocal: 3, at: date("2026-01-15T12:00:00Z"), in: ny), 8)
        XCTAssertEqual(DailyScanModel.utcHour(ofLocal: 3, at: date("2026-07-15T12:00:00Z"), in: ny), 7)
        XCTAssertEqual(DailyScanModel.utcHour(ofLocal: 3, at: Date(), in: TimeZone(identifier: "UTC")!), 3)
        XCTAssertEqual(DailyScanModel.utcHour(ofLocal: 3, at: date("2026-01-15T12:00:00Z"),
                                              in: TimeZone(identifier: "Asia/Kolkata")!), 21)
    }

    func testTurnOnSendsLocalThreeAMInUTC() async {
        let api = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk())
        let m = model(api)
        await m.load()
        await m.turnOn()
        XCTAssertEqual(api.puts.count, 1)
        XCTAssertEqual(api.puts.first?.on, true)
        XCTAssertEqual(api.puts.first?.hourUtc, 8)
        XCTAssertEqual(m.state?.effective, true)
        XCTAssertTrue(m.turnedOn, "a turn-on from the card shows the confirmation")
        XCTAssertTrue(m.showsCard)
        m.closeConfirmation()
        XCTAssertFalse(m.showsCard)
    }

    func testTurnOnFromSwitchShowsNoConfirmation() async {
        var s = FakeDailyScanAPI.lowDisk()
        s.hint = nil
        let api = FakeDailyScanAPI(state: s)
        let m = model(api, now: "2026-07-15T12:00:00Z")
        await m.load()
        await m.turnOn()
        XCTAssertEqual(api.puts.first?.hourUtc, 7)
        XCTAssertFalse(m.turnedOn)
        XCTAssertFalse(m.showsCard)
    }

    func testTurnOnAllowsScansFirst() async {
        let api = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk(scansAllowed: false))
        let m = model(api)
        await m.load()
        var allowed = false
        await m.turnOn(allowScans: {
            allowed = true
            api.state.scansAllowed = true
        })
        XCTAssertTrue(allowed)
        XCTAssertEqual(m.state?.effective, true)
    }

    func testSetOffAndFollowOrg() async {
        let api = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk())
        let m = model(api)
        await m.load()
        await m.setOn(false)
        await m.setOn(nil)
        XCTAssertEqual(api.puts.map(\.on), [false, nil])
        XCTAssertEqual(api.puts.map(\.hourUtc), [nil, nil])
        XCTAssertNil(m.state?.setting)
    }

    func testNotNowHidesCard() async {
        let api = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk())
        let m = model(api)
        await m.load()
        XCTAssertTrue(m.showsCard)
        await m.notNow()
        XCTAssertEqual(api.hints, [false])
        XCTAssertFalse(m.showsCard)
        await m.load()
        XCTAssertNil(m.state?.hint)
        XCTAssertFalse(m.showsCard)
    }

    func testNeverHidesCard() async {
        let api = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk())
        let m = model(api)
        await m.load()
        await m.never()
        XCTAssertEqual(api.hints, [true])
        XCTAssertFalse(m.showsCard)
    }

    func testPlanLimitMessage() async {
        let api = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk())
        api.putError = DailyScanError.planLimit
        let m = model(api)
        await m.load()
        await m.turnOn()
        XCTAssertEqual(m.error, "Daily scans need a paid plan.")
        XCTAssertFalse(m.turnedOn)
        XCTAssertFalse(m.busy)
    }

    func testUnavailableHidesAll() async {
        let api = FakeDailyScanAPI(state: FakeDailyScanAPI.lowDisk())
        let m = model(api)
        await m.load()
        api.getError = DailyScanError.unavailable
        await m.load()
        XCTAssertNil(m.state)
        XCTAssertFalse(m.showsCard)
    }

    // MARK: Card states

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = ny
        return c
    }

    private func content(_ s: DailyScanState?, turnedOn: Bool = false, canAllow: Bool = true,
                         now: String = "2026-01-15T12:00:00Z") -> DailyScanCardContent? {
        DailyScanCardContent.make(state: s, turnedOn: turnedOn, host: "mbp", canAllowScans: canAllow,
                                  now: date(now), calendar: cal)
    }

    func testCardSuggest() throws {
        let c = try XCTUnwrap(content(FakeDailyScanAPI.lowDisk()))
        XCTAssertEqual(c.title, "Daily scan is off on mbp.")
        XCTAssertEqual(c.body, "The disk is 92% full and grew 20.4 GB since yesterday. A daily scan takes a few seconds with the change journal.")
        XCTAssertTrue(c.turnOn)
        XCTAssertTrue(c.dismiss)
        XCTAssertNil(c.note)
    }

    func testCardFillsSoonOnOtherMount() throws {
        var s = FakeDailyScanAPI.lowDisk()
        s.incremental = false
        s.hint = DailyScanHint(reasons: [DailyScanHint.fillsSoon], mount: "/data", usedRatio: 0.61,
                               growth24h: 300_000_000, daysToFull: 4.6)
        let c = try XCTUnwrap(content(s))
        XCTAssertEqual(c.body, "The disk /data is 61% full. At this rate, it is full in about 5 days. A daily scan keeps one result each day, so you can see what changed.")
    }

    func testCardFreePlan() throws {
        let c = try XCTUnwrap(content(FakeDailyScanAPI.lowDisk(planOk: false)))
        XCTAssertFalse(c.turnOn)
        XCTAssertTrue(c.dismiss)
        XCTAssertEqual(c.note, "Daily scans need a paid plan.")
    }

    func testCardScansOff() throws {
        let s = FakeDailyScanAPI.lowDisk(scansAllowed: false)
        let c = try XCTUnwrap(content(s))
        XCTAssertTrue(c.turnOn)
        XCTAssertEqual(c.note, "This also allows disk scans on this host.")
        let noAllow = try XCTUnwrap(content(s, canAllow: false))
        XCTAssertFalse(noAllow.turnOn)
        XCTAssertEqual(noAllow.note, "Disk scans are off for this host.")
    }

    func testCardConfirmedAndHidden() throws {
        var s = FakeDailyScanAPI.lowDisk()
        s.hint = nil
        XCTAssertNil(content(s))
        XCTAssertNil(content(nil))
        s.effective = true
        s.next = date("2026-01-16T08:00:00Z")
        let c = try XCTUnwrap(content(s, turnedOn: true))
        XCTAssertEqual(c.title, "Daily scan is on for mbp.")
        XCTAssertEqual(c.body, "The next scan starts tomorrow at 03:00.")
        XCTAssertTrue(c.confirmed)
        XCTAssertFalse(c.turnOn)
        XCTAssertFalse(c.dismiss)
    }

    func testNextText() {
        let now = date("2026-01-15T12:00:00Z")
        XCTAssertNil(DailyScanText.next(nil, now: now, calendar: cal))
        XCTAssertEqual(DailyScanText.next(now, now: now, calendar: cal), "soon")
        XCTAssertEqual(DailyScanText.next(date("2026-01-15T20:00:00Z"), now: now, calendar: cal), "today at 15:00")
        XCTAssertEqual(DailyScanText.next(date("2026-01-16T08:00:00Z"), now: now, calendar: cal), "tomorrow at 03:00")
        XCTAssertEqual(DailyScanText.next(date("2026-01-18T08:00:00Z"), now: now, calendar: cal), "on Jan 18 at 03:00")
    }
}
