import XCTest
@testable import Towertail

/// Loads `Tests/Fixtures/agents-sample.json` (synthetic data).
enum AgentFixtures {
    private final class Anchor {}

    static func sample() throws -> Sample {
        let url = try XCTUnwrap(Bundle(for: Anchor.self).url(forResource: "agents-sample", withExtension: "json"))
        return try SampleCodec.decode(Data(contentsOf: url))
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
