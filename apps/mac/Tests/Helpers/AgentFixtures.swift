import XCTest
@testable import Towertail

/// Loads `Tests/Fixtures/agents-sample.json` (synthetic data).
enum AgentFixtures {
    private final class Anchor {}

    static func sample() throws -> Sample {
        let url = try XCTUnwrap(Bundle(for: Anchor.self).url(forResource: "agents-sample", withExtension: "json"))
        return try SampleCodec.decode(Data(contentsOf: url))
    }

    static func detail() throws -> AgentDetail {
        try SampleCodec.decoder().decode(AgentDetail.self, from: fixture("agents-detail"))
    }

    static func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Anchor.self).url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }

    static func item(
        _ pid: Int32, start: TimeInterval = 1_800_000_000, title: String? = nil, cpu: Double = 1,
        parent: Int32? = nil, driver: String? = nil
    ) -> AgentItem {
        AgentItem(
            pid: pid, startTS: Date(timeIntervalSince1970: start), kind: "claude", parentPid: parent,
            session: title.map { AgentSessionInfo(title: $0) },
            drivers: driver.map { [AgentDriver(kind: $0, primary: true)] },
            cpuPct: cpu, rss: 1
        )
    }

    static func list(items: [AgentItem] = [], idle: [AgentIdleItem] = [], cpu: Double = 0) -> AgentList {
        AgentList(
            total: items.count + idle.count, active: items.count, cpuPct: cpu, rss: 0, procs: 0,
            idle: AgentIdle(count: idle.count, cpuPct: 0, rss: 0, items: idle), items: items
        )
    }
}

/// An `AgentHostClient` with set answers. It records the stops.
final class FakeAgentHostClient: AgentHostClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _stops: [TreeStopTarget] = []
    private var _details = 0
    var detailResult: Result<AgentDetail, Error> = .failure(AgentClientError.unavailable)
    var stopResult: TreeStopOutcome = .stopped(1)

    var stops: [TreeStopTarget] { lock.withLock { _stops } }
    var detailCalls: Int { lock.withLock { _details } }

    func detail(of key: AgentKey) async throws -> AgentDetail {
        lock.withLock { _details += 1 }
        return try detailResult.get()
    }

    func stop(_ target: TreeStopTarget) async -> TreeStopOutcome {
        lock.withLock { _stops.append(target) }
        return stopResult
    }

    func stopPreview(_ target: TreeStopTarget) -> String {
        "ssh ops@dev-host '~/.towertail/bin/towertail-sampler kill --pid \(target.pid) --tree --grace 5'"
    }
}
