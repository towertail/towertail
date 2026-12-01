import XCTest
@testable import Towertail

@MainActor
final class AgentsModelTests: XCTestCase {
    private var tree: AgentTree!
    private var alpha: AgentKey!

    override func setUpWithError() throws {
        let s = try AgentFixtures.sample()
        let list = try XCTUnwrap(s.agents)
        alpha = list.items[0].key
        tree = AgentTree(list: list, procs: try XCTUnwrap(s.procs).items, grouping: .driver)
    }

    private func model() -> AgentsModel {
        let m = AgentsModel()
        m.sync(with: tree)
        return m
    }

    func testKeyboardMovesOpensClosesAndAscends() {
        let m = model()
        let orca = tree.roots[0].id
        m.select(orca)
        // Down: the first session. Right: opens it. Right: goes to the first child. Left: back to the parent.
        m.moveDown(m.rows(in: tree))
        XCTAssertEqual(m.selected, .session(alpha))
        m.openOrDescend(in: tree)
        XCTAssertTrue(m.expanded.contains(.session(alpha)))
        m.openOrDescend(in: tree)
        XCTAssertNotEqual(m.selected, .session(alpha))
        XCTAssertEqual(tree.parent(of: m.selected!), .session(alpha))
        m.closeOrAscend(in: tree)
        XCTAssertEqual(m.selected, .session(alpha))
        m.closeOrAscend(in: tree)
        XCTAssertFalse(m.expanded.contains(.session(alpha)))
        m.closeOrAscend(in: tree)
        XCTAssertEqual(m.selected, orca)
        m.moveUp(m.rows(in: tree))
        XCTAssertEqual(m.selected, orca)
    }

    func testExpandAllAndCollapseAll() {
        let m = model()
        m.expandAll(in: tree)
        XCTAssertTrue(m.expanded.contains(.session(alpha)))
        XCTAssertFalse(m.expanded.contains(.idle))
        m.collapseAll()
        XCTAssertTrue(m.expanded.isEmpty)
        // A closed driver does not open again on the next sample.
        m.sync(with: tree)
        XCTAssertTrue(m.expanded.isEmpty)
    }

    func testSelectRevealOpensAncestors() {
        let m = AgentsModel()
        let node = tree.node(.session(alpha))!.children.first { $0.pid == 69924 }!
        m.select(node.id, reveal: true, in: tree)
        XCTAssertEqual(m.selected, node.id)
        XCTAssertTrue(m.expanded.isSuperset(of: [tree.roots[0].id, .session(alpha)]))
    }

    func testSpaceTogglesRow() {
        let m = model()
        m.select(.session(alpha))
        m.toggleSelected(in: tree)
        XCTAssertTrue(m.expanded.contains(.session(alpha)))
        m.toggleSelected(in: tree)
        XCTAssertFalse(m.expanded.contains(.session(alpha)))
    }

    func testSyncSelectsFirstOverSessionOnce() {
        let list = try! XCTUnwrap(AgentFixtures.sample().agents)
        let key = list.items[2].key
        let over = AgentOver(pid: list.items[2].pid, startTS: nil, limit: "sessionCpu", level: "critical", since: nil)
        let t = AgentTree(list: list, procs: [], grouping: .driver, offenders: [key: over])
        let m = AgentsModel()
        m.sync(with: t)
        XCTAssertEqual(m.selected, .session(key))
        m.select(nil)
        m.sync(with: t)
        XCTAssertNil(m.selected)
    }

    func testOffendersMatchByPidAndStart() throws {
        let list = try XCTUnwrap(AgentFixtures.sample().agents)
        let item = list.items[0]
        let withOver = AgentList(
            total: list.total, active: list.active, cpuPct: list.cpuPct, rss: list.rss, procs: list.procs,
            idle: list.idle, items: list.items,
            over: [
                AgentOver(pid: item.pid, startTS: item.startTS, limit: "sessionCpu", level: "critical", since: nil),
                AgentOver(pid: 0, startTS: nil, limit: "totalCpu", level: "warn", since: nil),
                AgentOver(pid: item.pid, startTS: Date(timeIntervalSince1970: 1), limit: "sessionMem", level: "warn", since: nil),
            ]
        )
        XCTAssertEqual(Array(AgentsModel.offenders(in: withOver).keys), [item.key])
    }

    func testFilterShowsMatchesOnly() {
        let m = model()
        m.filter = "gamma"
        let shown = m.shown(tree)
        XCTAssertEqual(m.rows(in: shown).map(\.node.title), ["tmux", "Synthetic session gamma"])
    }
}
