import XCTest
@testable import Towertail

final class AISessionRuleTests: XCTestCase {
    func testDefaultsAndPartialDecode() throws {
        let d = AISessionRule.defaults
        XCTAssertEqual(d.sessionCPU, AISessionLimit(enabled: true, pct: 100, sustainSeconds: 300, critical: false))
        XCTAssertEqual(d.sessionHostShare, AISessionLimit(enabled: true, pct: 50, sustainSeconds: 120, critical: true))
        XCTAssertEqual(d.sessionMemory, AISessionLimit(enabled: true, pct: 25, sustainSeconds: 120, critical: false))
        XCTAssertEqual(d.allAI, AISessionLimit(enabled: true, pct: 80, sustainSeconds: 300, critical: false))
        XCTAssertEqual(AISessionRule.tolerance, 0.8)

        let empty = try JSONDecoder().decode(AISessionRule.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, d)
        let partial = try JSONDecoder().decode(
            AISessionRule.self, from: Data(#"{"enabled":false,"sessionCPU":{"pct":250},"notify":"off"}"#.utf8)
        )
        XCTAssertFalse(partial.enabled)
        XCTAssertEqual(partial.sessionCPU.pct, 250)
        XCTAssertEqual(partial.sessionCPU.sustainSeconds, 300, "a missing key takes the default")
        XCTAssertEqual(partial.sessionHostShare, d.sessionHostShare)
        XCTAssertEqual(partial.notify, .off)
    }

    func testRuleTextAndWireNames() {
        let r = AISessionRule.defaults
        XCTAssertEqual(AISessionLimitKind.sessionHostShare.ruleText(r), "Session CPU ≥ 50% of host for 2 min")
        XCTAssertEqual(AISessionLimitKind.allAI.ruleText(r), "All AI sessions ≥ 80% of host CPU for 5 min")
        XCTAssertEqual(AISessionLimitKind(wireLimit: "sessionMem"), .sessionMemory)
        XCTAssertEqual(AISessionLimitKind(wireLimit: "totalCpu"), .allAI)
        XCTAssertNil(AISessionLimitKind(wireLimit: "other"))
        for k in AISessionLimitKind.allCases { XCTAssertEqual(AISessionLimitKind(wireLimit: k.wireLimit), k) }
    }
}

final class AgentOffenderTrackerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let rule = AISessionRule.defaults
    private let gb: Int64 = 1_073_741_824

    private func item(_ pid: Int32 = 100, cpu: Double, rss: Int64 = 1, start: TimeInterval = 1_799_000_000) -> AgentItem {
        AgentFixtures.item(pid, start: start, title: "Session \(pid)", cpu: cpu, driver: "orca").with(rss: rss)
    }

    /// One sample every 30 s from `from` through `through` seconds.
    @discardableResult
    private func feed(
        _ t: inout AgentOffenderTracker, seconds: ClosedRange<Int>, cores: Int? = 10, mem: Int64? = 64 * 1_073_741_824,
        rule: AISessionRule? = nil, list: (Int) -> AgentList
    ) -> [AgentOffender] {
        var out: [AgentOffender] = []
        for s in stride(from: seconds.lowerBound, through: seconds.upperBound, by: 30) {
            out = t.observe(list(s), at: t0.addingTimeInterval(Double(s)), cores: cores, memTotal: mem, rule: rule ?? self.rule)
        }
        return out
    }

    private func list(_ items: AgentItem...) -> AgentList {
        AgentFixtures.list(items: items, cpu: items.reduce(0) { $0 + $1.cpuPct })
    }

    func testSessionCPUFiresAfterSustain() {
        var t = AgentOffenderTracker()
        let four = feed(&t, seconds: 0...240) { _ in self.list(self.item(cpu: 100)) }
        XCTAssertTrue(four.isEmpty, "4 min is short of the 5 min window")
        let five = feed(&t, seconds: 270...300) { _ in self.list(self.item(cpu: 100)) }
        XCTAssertEqual(five.map(\.limit), [.sessionCPU])
        XCTAssertEqual(five.first?.since, t0)
        XCTAssertEqual(five.first?.critical, false)
        XCTAssertEqual(five.first?.title, "Session 100")
        XCTAssertEqual(five.first?.driver, "orca")
    }

    func testHostShareIsCritical() {
        var t = AgentOffenderTracker()
        // 500% of 10 cores is 50% of the host.
        let out = feed(&t, seconds: 0...120) { _ in self.list(self.item(cpu: 500)) }
        let share = out.first { $0.limit == .sessionHostShare }
        XCTAssertEqual(share?.critical, true)
        XCTAssertEqual(share?.value ?? 0, 50, accuracy: 0.01)
        XCTAssertEqual(out.first?.limit, .sessionHostShare, "critical rows sort first")
        XCTAssertFalse(out.contains { $0.limit == .sessionCPU }, "the 5 min limit is not due")
    }

    func testHostLimitsNeedTheHostSize() {
        var t = AgentOffenderTracker()
        let out = feed(&t, seconds: 0...300, cores: nil, mem: nil) { _ in self.list(self.item(cpu: 500, rss: 40 * self.gb)) }
        XCTAssertEqual(out.map(\.limit), [.sessionCPU])
    }

    func testMemoryShare() {
        var t = AgentOffenderTracker()
        let mem = 64 * gb
        let low = feed(&t, seconds: 0...120, mem: mem) { _ in self.list(self.item(cpu: 1, rss: 15 * self.gb)) }
        XCTAssertTrue(low.isEmpty, "23% is under the limit")
        var t2 = AgentOffenderTracker()
        let out = feed(&t2, seconds: 0...120, mem: mem) { _ in self.list(self.item(cpu: 1, rss: 17 * self.gb)) }
        XCTAssertEqual(out.map(\.limit), [.sessionMemory])
        XCTAssertEqual(out.first?.value ?? 0, 26.5625, accuracy: 0.001)
    }

    func testAllAIShare() {
        var t = AgentOffenderTracker()
        // Many sessions, none over a session limit: 90% of 10 cores in total.
        let items = (1...12).map { item(Int32($0), cpu: 75) }
        let out = feed(&t, seconds: 0...300) { _ in AgentFixtures.list(items: items, cpu: 900) }
        let all = out.first { $0.limit == .allAI }
        XCTAssertNotNil(all)
        XCTAssertNil(all?.key)
        XCTAssertEqual(all?.value ?? 0, 90, accuracy: 0.01)
        XCTAssertEqual(out.filter { $0.key != nil }.count, 0)
    }

    func testShortDipDoesNotReset() {
        var t = AgentOffenderTracker()
        // One low sample of 30 s in 5 min is a 10% dip.
        let out = feed(&t, seconds: 0...600) { s in self.list(self.item(cpu: s % 300 == 270 ? 10 : 150)) }
        XCTAssertEqual(out.map(\.limit), [.sessionCPU])
        XCTAssertEqual(out.first?.since, t0)
    }

    func testLongDipDoesNotFlag() {
        var t = AgentOffenderTracker()
        let out = feed(&t, seconds: 0...900) { s in self.list(self.item(cpu: s % 300 >= 180 ? 10 : 150)) }
        XCTAssertTrue(out.isEmpty)
    }

    func testStoppedSessionClears() {
        var t = AgentOffenderTracker()
        feed(&t, seconds: 0...300) { _ in self.list(self.item(cpu: 150)) }
        XCTAssertEqual(t.flagged().count, 1)
        let out = feed(&t, seconds: 330...330) { _ in self.list() }
        XCTAssertTrue(out.isEmpty)
        XCTAssertTrue(t.flagged().isEmpty)
    }

    func testReusedPidIsNewSession() {
        var t = AgentOffenderTracker()
        feed(&t, seconds: 0...240) { _ in self.list(self.item(cpu: 150)) }
        let out = feed(&t, seconds: 270...300) { _ in self.list(self.item(cpu: 150, start: 1_799_000_500)) }
        XCTAssertTrue(out.isEmpty, "the new process has only 30 s")
    }

    func testIdleSessionsCount() {
        var t = AgentOffenderTracker()
        let idle = AgentIdleItem(
            pid: 7, startTS: Date(timeIntervalSince1970: 1_799_000_000), kind: "claude",
            session: AgentSessionInfo(title: "Stuck idle"), driver: "ssh", cpuPct: 200, rss: 1
        )
        let out = feed(&t, seconds: 0...300) { _ in AgentFixtures.list(idle: [idle]) }
        XCTAssertEqual(out.first?.title, "Stuck idle")
        XCTAssertEqual(out.first?.driver, "ssh")
    }

    func testDisabledRuleAndLimit() {
        var t = AgentOffenderTracker()
        var off = rule
        off.enabled = false
        XCTAssertTrue(feed(&t, seconds: 0...300, rule: off) { _ in self.list(self.item(cpu: 150)) }.isEmpty)
        var noCPU = rule
        noCPU.sessionCPU.enabled = false
        XCTAssertTrue(feed(&t, seconds: 0...300, rule: noCPU) { _ in self.list(self.item(cpu: 150)) }.isEmpty)
    }

    @MainActor
    func testOverRowsFeedTheTreeAndBadge() {
        let key = item(cpu: 1).key
        let o = AgentOffender(
            key: key, limit: .sessionHostShare, critical: true, since: t0, value: 55, title: "x", agent: "Claude Code",
            driver: nil, cpuPct: 550, rss: 1, top: nil
        )
        let warn = AgentOffender(
            key: key, limit: .sessionCPU, critical: false, since: t0, value: 550, title: "x", agent: "Claude Code",
            driver: nil, cpuPct: 550, rss: 1, top: nil
        )
        let all = AgentOffender(
            key: nil, limit: .allAI, critical: false, since: t0, value: 90, title: "All", agent: "",
            driver: nil, cpuPct: 900, rss: 1, top: nil
        )
        let l = list(item(cpu: 550))
        let rows = AgentsModel.offenders(in: l, local: [warn, o, all])
        XCTAssertEqual(rows.count, 1, "the all-AI limit has no session row")
        XCTAssertEqual(rows[key]?.limit, "sessionHost")
        XCTAssertEqual(rows[key]?.level, "critical")
        let tree = AgentTree(list: l, procs: [], grouping: .session, offenders: rows)
        XCTAssertEqual(tree.summary.overCount, 1)
    }
}

/// The fixture session 62092 uses 48% of 10 cores. With a 40% limit and 60 s, it is over after 60 s.
private var fixtureRule: AISessionRule {
    var r = AISessionRule.defaults
    r.sessionHostShare.pct = 40
    r.sessionHostShare.sustainSeconds = 60
    return r
}

@MainActor
private func feedFixture(_ vm: ServerViewModel, seconds: ClosedRange<Int>, from t0: Date) throws {
    let base = try AgentFixtures.sample()
    for s in stride(from: seconds.lowerBound, through: seconds.upperBound, by: 10) {
        vm.ingest(Sample(
            v: base.v, ts: t0.addingTimeInterval(Double(s)), host: base.host, cpu: base.cpu, mem: base.mem,
            swap: base.swap, procs: base.procs, agents: base.agents, errors: []
        ))
    }
}

@MainActor
final class AgentOffenderViewModelTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func feed(_ vm: ServerViewModel, seconds: ClosedRange<Int>) throws {
        try feedFixture(vm, seconds: seconds, from: t0)
    }

    func testIngestFlagsAndTraceStays() throws {
        let vm = ServerViewModel(hostname: "h", dnsName: "h", osArch: "x")
        vm.applyAISessionRule(fixtureRule)
        try feed(vm, seconds: 0...50)
        XCTAssertTrue(vm.agentOffenders.isEmpty)
        try feed(vm, seconds: 60...60)
        let o = try XCTUnwrap(vm.agentOffenders.first)
        XCTAssertEqual(o.limit, .sessionHostShare)
        XCTAssertEqual(o.key?.pid, 62092)
        XCTAssertNil(o.trace)
        vm.setTrace(try AgentFixtures.detail(), for: o.id)
        try feed(vm, seconds: 70...70)
        XCTAssertNotNil(vm.agentOffenders.first?.trace, "the trace stays while the alert is open")
        var off = fixtureRule
        off.enabled = false
        vm.applyAISessionRule(off)
        XCTAssertTrue(vm.agentOffenders.isEmpty)
    }

    func testCloudHostKeepsNoLocalOffenders() throws {
        let vm = ServerViewModel(hostname: "h", dnsName: "h", osArch: "x")
        vm.liveSource = .cloud
        vm.applyAISessionRule(fixtureRule)
        try feed(vm, seconds: 0...120)
        XCTAssertTrue(vm.agentOffenders.isEmpty, "the server owns the over-limit state of a cloud host")
    }
}

@MainActor
final class AgentTraceRecorderTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testCaptureStoresTraceOnce() async throws {
        let client = FakeAgentHostClient()
        client.detailResult = .success(try AgentFixtures.detail())
        let recorder = AgentTraceRecorder { _ in client }
        let vm = ServerViewModel(hostname: "h", dnsName: "h", osArch: "x")
        vm.applyAISessionRule(fixtureRule)
        try feedFixture(vm, seconds: 0...60, from: t0)
        let o = try XCTUnwrap(vm.agentOffenders.first)
        let host = UUID()
        await recorder.capture(host: host, offender: o, into: vm)
        await recorder.capture(host: host, offender: o, into: vm)
        XCTAssertEqual(client.detailCalls, 1, "capture reads one time for each offender")
        XCTAssertEqual(vm.agentOffenders.first?.trace?.pid, 62092)
    }

    func testFailedReadKeepsNoTrace() async throws {
        let client = FakeAgentHostClient()
        let recorder = AgentTraceRecorder { _ in client }
        let vm = ServerViewModel(hostname: "h", dnsName: "h", osArch: "x")
        vm.applyAISessionRule(fixtureRule)
        try feedFixture(vm, seconds: 0...60, from: t0)
        await recorder.capture(host: UUID(), offender: try XCTUnwrap(vm.agentOffenders.first), into: vm)
        XCTAssertEqual(client.detailCalls, 1)
        XCTAssertNil(vm.agentOffenders.first?.trace)
    }

    func testTraceTextAndPathUseTheTrace() throws {
        var o = AgentOffender(
            key: try AgentFixtures.detail().key, limit: .sessionCPU, critical: false, since: t0, value: 482,
            title: "Synthetic session alpha", agent: "Claude Code", driver: "orca", cpuPct: 482, rss: 1, top: nil
        )
        XCTAssertNil(o.traceText)
        o.trace = try AgentFixtures.detail()
        let text = try XCTUnwrap(o.traceText)
        XCTAssertTrue(text.hasPrefix("Orca (demo-workspace) > Claude Code 62092"), text)
        XCTAssertTrue(text.hasSuffix("swiftpm-testing-helper 69924 481%"), text)
        XCTAssertEqual(o.heaviestPath, "swift-test › swiftpm-testing-helper")
        XCTAssertEqual(o.heaviestCPU, 481)
    }
}


private extension AgentItem {
    func with(rss: Int64) -> AgentItem {
        AgentItem(
            pid: pid, startTS: startTS, kind: kind, headless: headless, parentPid: parentPid, session: session,
            drivers: drivers, cwd: cwd, repo: repo, cpuPct: cpuPct, rss: rss, procs: procs, top: top
        )
    }
}
