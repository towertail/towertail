import XCTest
@testable import Towertail

final class AgentTreeTests: XCTestCase {
    private var list: AgentList!
    private var procs: [ProcSample]!
    private var alpha: AgentItem { list.items[0] }
    private var sub: AgentItem { list.items[1] }

    override func setUpWithError() throws {
        let s = try AgentFixtures.sample()
        list = try XCTUnwrap(s.agents)
        procs = try XCTUnwrap(s.procs).items
    }

    private func tree(
        _ g: AgentGrouping = .driver, offenders: [AgentKey: AgentOver] = [:], host: Double? = nil, cores: Int? = nil
    ) -> AgentTree {
        AgentTree(list: list, procs: procs, grouping: g, offenders: offenders, hostCPUPct: host, cores: cores)
    }

    /// The chain bash > swift-test > helper under the agent 62092.
    private func detail() -> AgentDetail {
        let t0 = alpha.startTS
        let rows = [
            ProcSample(pid: 62098, ppid: 62092, name: "bash", cpuPct: 0, rss: 4_000_000, startTS: t0, agentPid: 62092),
            ProcSample(pid: 62337, ppid: 62098, name: "swift-test", cpuPct: 0.2, rss: 96_000_000, startTS: t0, agentPid: 62092),
            ProcSample(pid: 69924, ppid: 62337, name: "swiftpm-testing-helper", cmd: "swiftpm-testing-helper --x",
                       cpuPct: 481, rss: 900_000_000, startTS: t0, agentPid: 62092),
        ]
        return AgentDetail(v: 1, ts: t0, pid: 62092, startTS: t0, agent: nil, chain: [], tree: rows, error: nil)
    }

    func testGroupByDriverBuildsDriverSessionProcess() {
        let t = tree()
        XCTAssertEqual(t.roots.map(\.title), ["Orca", "tmux", "Trebi", "31 idle sessions"])
        XCTAssertEqual(t.roots.map(\.kind), [.driver, .driver, .driver, .idle])
        let orca = t.roots[0]
        XCTAssertEqual(orca.children.map(\.pid), [62092, 62500])
        XCTAssertEqual(orca.subtitle, "demo-workspace · 3 sessions")
        XCTAssertEqual(t.node(.session(alpha.key))?.children.compactMap(\.proc).map(\.pid), [69924])
    }

    func testSubAgentNestsUnderParentSession() throws {
        let t = tree()
        let parent = try XCTUnwrap(t.node(.session(alpha.key)))
        let child = try XCTUnwrap(parent.children.first { $0.pid == 62300 })
        XCTAssertTrue(child.isSubAgent)
        XCTAssertEqual(child.subtitle, "sub-agent · Claude Code")
        XCTAssertFalse(t.roots[0].children.contains { $0.pid == 62300 })
    }

    func testGroupBySessionSortsByCPU() {
        let t = tree(.session)
        XCTAssertEqual(t.roots.first?.pid, 62092)
        XCTAssertEqual(t.roots.first?.subtitle, "Claude Code · Orca")
        XCTAssertEqual(t.roots.last?.kind, .idle)
        let cpus = t.roots.dropLast().map(\.cpu)
        XCTAssertEqual(cpus, cpus.sorted(by: >))
    }

    func testAggregatesIncludeChildren() throws {
        let t = tree()
        let session = try XCTUnwrap(t.node(.session(alpha.key)))
        XCTAssertEqual(session.cpu, alpha.cpuPct + sub.cpuPct, accuracy: 0.001)
        XCTAssertEqual(session.procs, alpha.procs + sub.procs)
        XCTAssertEqual(session.sessions, 2)
        let orca = t.roots[0]
        XCTAssertEqual(orca.cpu, orca.children.reduce(0) { $0 + $1.cpu }, accuracy: 0.001)
        XCTAssertEqual(orca.sessions, 3)
    }

    func testRowWithoutParentGoesUnderSession() throws {
        // The parent 69920 has no row in the sample.
        let session = try XCTUnwrap(tree().node(.session(alpha.key)))
        XCTAssertTrue(session.children.contains { $0.pid == 69924 })
    }

    func testReplacingWithDetailAddsFullChain() throws {
        let t = tree().replacing(processesOf: alpha.key, with: detail())
        XCTAssertNotNil(t.node(.process(pid: 62098, start: alpha.startTS)))
        let path = t.path(to: .process(pid: 69924, start: alpha.startTS))
        XCTAssertEqual(path.map(\.title), ["Orca", "Synthetic session alpha", "bash", "swift-test", "swiftpm-testing-helper"])
        XCTAssertEqual(t.node(.session(alpha.key))?.heaviest?.pid, 69924)
    }

    func testFilterKeepsAncestors() {
        let t = tree().replacing(processesOf: alpha.key, with: detail()).filtered("swiftpm")
        let rows = t.visibleRows(expanded: [], filterActive: true)
        XCTAssertEqual(rows.map(\.node.title), ["Orca", "Synthetic session alpha", "bash", "swift-test", "swiftpm-testing-helper"])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2, 3, 4])
    }

    func testVisibleRowsFollowExpanded() {
        let t = tree()
        XCTAssertEqual(t.visibleRows(expanded: [], filterActive: false).count, 4)
        let open = t.visibleRows(expanded: t.defaultExpanded().union([.session(alpha.key)]), filterActive: false)
        // 4 roots + 4 sessions + sub-agent + helper
        XCTAssertEqual(open.count, 10)
        XCTAssertTrue(open.first { $0.node.pid == 62092 }?.isOpen ?? false)
    }

    func testDefaultExpandedOpensDrivers() {
        let t = tree()
        XCTAssertEqual(t.defaultExpanded(), Set(t.roots.filter { $0.kind == .driver }.map(\.id)))
        XCTAssertFalse(t.expandableIDs().contains(.idle))
        XCTAssertTrue(t.expandableIDs().contains(.session(alpha.key)))
    }

    func testTraceText() {
        let t = tree().replacing(processesOf: alpha.key, with: detail())
        XCTAssertEqual(
            t.traceText(to: .process(pid: 69924, start: alpha.startTS)),
            #"Orca (demo-workspace) > Claude Code 62092 "Synthetic session alpha" 484% > bash 62098 0.0% > swift-test 62337 0.2% > swiftpm-testing-helper 69924 481%"#
        )
    }

    func testIdRowsStableAcrossSamples() {
        let first = tree()
        let moved = AgentItem(
            pid: alpha.pid, startTS: alpha.startTS, kind: "claude", session: alpha.session, drivers: alpha.drivers,
            cpuPct: 5, rss: 1, procs: 1
        )
        list = AgentList(
            total: list.total, active: list.active, cpuPct: 9, rss: 1, procs: 1, idle: list.idle,
            items: [moved] + list.items.dropFirst()
        )
        let second = tree()
        XCTAssertEqual(first.node(.session(alpha.key))?.id, second.node(.session(alpha.key))?.id)
        XCTAssertEqual(first.roots.map(\.id), second.roots.map(\.id))
        XCTAssertEqual(AgentRowID.session(alpha.key).raw, "s:62092:\(Int(alpha.startTS.timeIntervalSince1970))")
    }

    func testIdleRowOpensToIdleItems() throws {
        let idle = try XCTUnwrap(tree().node(.idle))
        XCTAssertEqual(idle.children.count, 2)
        XCTAssertEqual(idle.children.map(\.title), ["Idle session one", "codex 40002"])
        XCTAssertEqual(idle.cpu, 2.5)
        XCTAssertEqual(idle.procs, 31)
    }

    func testOverRowsMarkSessions() {
        let over = AgentOver(pid: alpha.pid, startTS: alpha.startTS, limit: "sessionCpu", level: "critical", since: nil)
        let t = tree(offenders: [alpha.key: over])
        XCTAssertEqual(t.node(.session(alpha.key))?.over, over)
        XCTAssertNil(t.node(.session(list.items[2].key))?.over)
        XCTAssertEqual(t.summary.overCount, 1)
    }

    func testSummaryHasOtherCPU() {
        let s = tree(host: 62.5, cores: 10).summary
        XCTAssertEqual(s.cpu, 500.5, accuracy: 0.001)
        XCTAssertEqual(s.otherCPU, 124.5, accuracy: 0.001)
        XCTAssertEqual(s.sessions, 36)
        XCTAssertEqual(s.active, 5)
    }

    func testParentLoopDoesNotHideSessions() {
        let a = AgentFixtures.item(1, title: "a", parent: 2)
        let b = AgentFixtures.item(2, title: "b", parent: 1)
        let t = AgentTree(list: AgentFixtures.list(items: [a, b]), procs: [], grouping: .session)
        XCTAssertEqual(Set(t.roots.compactMap(\.pid)), [1, 2])
    }
}
