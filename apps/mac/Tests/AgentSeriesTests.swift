import XCTest
@testable import Towertail

final class AgentSeriesTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testAppendStoresItemsAsSent() throws {
        let sent = try XCTUnwrap(AgentFixtures.sample().agents)
        var s = AgentSeries()
        s.append(.init(t: t0, list: sent))
        // A later block with less context is stored as sent: no merge.
        let bare = AgentFixtures.list(items: [AgentFixtures.item(62092, start: 1_700_000_000)])
        s.append(.init(t: t0.addingTimeInterval(2), list: bare))
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s.nearest(to: t0)?.list, sent)
        XCTAssertEqual(s.latest?.list, bare)
        XCTAssertNil(s.latest?.list.items.first?.session)
    }

    func testLabelsIncludeIdleItems() throws {
        var s = AgentSeries()
        s.append(.init(t: t0, list: try XCTUnwrap(AgentFixtures.sample().agents)))
        let labels = s.labels()
        XCTAssertEqual(labels[62092]?.title, "Synthetic session alpha")
        XCTAssertEqual(labels[62092]?.agent, "Claude Code")
        XCTAssertEqual(labels[62092]?.driver, "orca")
        XCTAssertEqual(labels[40001]?.title, "Idle session one")
        XCTAssertEqual(labels[40001]?.driver, "orca")
        XCTAssertEqual(labels[40002]?.title, "codex 40002", "no title falls back to kind and pid")
        XCTAssertEqual(labels.count, 7)
    }

    func testLabelsAtSnapshotTime() {
        var s = AgentSeries()
        s.append(.init(t: t0, list: AgentFixtures.list(items: [AgentFixtures.item(1, title: "old")])))
        s.append(.init(t: t0.addingTimeInterval(60), list: AgentFixtures.list(items: [AgentFixtures.item(1, title: "new")])))
        XCTAssertEqual(s.labels(at: t0.addingTimeInterval(5))[1]?.title, "old")
        XCTAssertEqual(s.labels(at: t0.addingTimeInterval(55))[1]?.title, "new")
        XCTAssertEqual(s.labels()[1]?.title, "new")
    }

    func testReusedPidIsNewKey() {
        let a = AgentFixtures.item(7, start: 1_700_000_000)
        let b = AgentFixtures.item(7, start: 1_700_000_500)
        XCTAssertNotEqual(a.key, b.key)
        var s = AgentSeries()
        s.append(.init(t: t0, list: AgentFixtures.list(items: [a])))
        s.append(.init(t: t0.addingTimeInterval(2), list: AgentFixtures.list(items: [b])))
        XCTAssertEqual(s.labels()[7]?.key, b.key)
        XCTAssertEqual(s.labels(at: t0)[7]?.key, a.key)
    }

    func testCPUPointsInRange() {
        var s = AgentSeries()
        for i in 0..<5 {
            s.append(.init(t: t0.addingTimeInterval(Double(i * 10)), list: AgentFixtures.list(cpu: Double(i))))
        }
        let pts = s.cpuPoints(in: t0.addingTimeInterval(10)...t0.addingTimeInterval(30))
        XCTAssertEqual(pts.map(\.v), [1, 2, 3])
        XCTAssertEqual(pts.first?.t, t0.addingTimeInterval(10))
    }

    func testTrimsByRetention() {
        var s = AgentSeries(retention: 60)
        for i in 0..<10 {
            s.append(.init(t: t0.addingTimeInterval(Double(i * 20)), list: AgentFixtures.list()))
        }
        XCTAssertEqual(s.count, 4)
    }
}
