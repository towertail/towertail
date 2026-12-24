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

    // MARK: Detail and stop

    private let host = UUID()

    func testFollowLoadsDetailIntoProcessRows() async throws {
        let client = FakeAgentHostClient()
        client.detailResult = .success(try AgentFixtures.detail())
        let m = model()
        m.attach(client, host: host)
        let task = Task { await m.follow(alpha) }
        for _ in 0..<100 where m.details[alpha] == nil { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        XCTAssertNotNil(m.details[alpha])
        let s = try AgentFixtures.sample()
        let withDetail = AgentTree(
            list: try XCTUnwrap(s.agents), procs: try XCTUnwrap(s.procs).items, grouping: .driver, details: m.details
        )
        let start = try XCTUnwrap(m.details[alpha]?.tree.first { $0.pid == 62098 }?.startTS)
        XCTAssertNotNil(withDetail.node(.process(pid: 62098, start: start)))
    }

    func testFollowFailureKeepsErrorAndNoDetail() async throws {
        let client = FakeAgentHostClient()
        client.detailResult = .failure(AgentClientError.failed("process is gone"))
        let m = model()
        m.attach(client, host: host)
        await m.follow(alpha)
        XCTAssertNil(m.details[alpha])
        XCTAssertEqual(m.detailErrors[alpha], "process is gone")
    }

    func testStopSelectsParent() async throws {
        let client = FakeAgentHostClient()
        client.stopResult = .stopped(3)
        let m = model()
        m.attach(client, host: host)
        let id = AgentRowID.session(alpha)
        m.select(id)
        try await m.stop(id, in: tree)
        XCTAssertEqual(client.stops.map(\.pid), [alpha.pid])
        XCTAssertEqual(client.stops.first?.start, alpha.start)
        XCTAssertEqual(m.selected, tree.parent(of: id))
        XCTAssertEqual(m.notice, "Stopped 3 processes.")
    }

    func testStopQuestionRunsAfterTheApprovalAndShowsTheFailure() async throws {
        let client = FakeAgentHostClient()
        let refused = HostActionError(reason: "process was reused", fix: .retry)
        client.stopResult = .failure(refused)
        let m = model()
        m.attach(client, host: host)
        let id = AgentRowID.session(alpha)
        m.select(id)
        let action = try XCTUnwrap(m.stopAction(id, in: tree, node: .localMac(), cloud: nil))
        XCTAssertTrue(client.stops.isEmpty)
        await action.approve()
        XCTAssertEqual(action.phase, .failed(refused))
        XCTAssertEqual(m.selected, id)
    }

    func testStopNeedsStartTimeAndClient() async throws {
        let m = model()
        XCTAssertFalse(m.canStop)
        do {
            try await m.stop(.session(alpha), in: tree)
            XCTFail("expected an error")
        } catch {}
        let driver = tree.roots[0].id
        XCTAssertNil(m.stopTarget(driver, in: tree))
        XCTAssertEqual(m.stopTarget(.session(alpha), in: tree)?.count, 1 + tree.node(.session(alpha))!.descendantCount)
    }

    func testNewHostOrNewSSHMakesANewClient() {
        let m = model()
        var made = 0
        func ensure(_ id: UUID, ssh: Bool) { m.ensureClient(host: id, ssh: ssh) { made += 1; return nil } }
        m.attach(FakeAgentHostClient(), host: host)
        ensure(host, ssh: false)
        XCTAssertEqual(made, 0)
        ensure(host, ssh: true)
        XCTAssertEqual(made, 1)
        ensure(UUID(), ssh: true)
        XCTAssertEqual(made, 2)
        XCTAssertFalse(m.canStop)
    }

    func testFocusSelectsSessionOnSync() {
        let m = AgentsModel()
        let key = tree.node(.session(alpha))!.item!.key
        m.focus(key)
        XCTAssertNil(m.selected)
        m.sync(with: tree)
        XCTAssertEqual(m.selected, .session(key))
        XCTAssertNil(m.pendingFocus)
        XCTAssertTrue(m.expanded.contains(tree.roots[0].id), "the ancestors are open")
    }

    func testFocusOfUnknownSessionFallsBackToFirstOver() {
        let m = AgentsModel()
        m.focus(AgentKey(pid: 1, start: Date(timeIntervalSince1970: 1)))
        m.sync(with: tree)
        XCTAssertNotNil(m.pendingFocus, "it waits for the row")
    }
}
