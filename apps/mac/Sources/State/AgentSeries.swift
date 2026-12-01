import Foundation

/// A time window of `agents` blocks, like `ProcSeries`. The sampler sends
/// the full context on each sample, so the series stores each block as sent.
struct AgentSeries: Sendable {
    struct Snapshot: Sendable, TimeStamped {
        let t: Date
        let list: AgentList
    }

    private var buffer: TimeSeriesBuffer<Snapshot>

    init(retention: TimeInterval = ProcSeries.defaultRetention) {
        buffer = TimeSeriesBuffer(
            trim: .timeWindow(retention, hardCap: ProcSeries.hardSlotCap),
            reserveCapacity: 256
        )
    }

    var latest: Snapshot? { buffer.latest }
    var count: Int { buffer.count }
    var isEmpty: Bool { buffer.isEmpty }

    mutating func append(_ s: Snapshot) {
        buffer.append(s)
    }

    /// Replaces the buffer in one step (oldest first).
    mutating func replace(with snapshots: [Snapshot]) {
        buffer.replace(with: snapshots)
    }

    func nearest(to date: Date) -> Snapshot? {
        buffer.nearest(to: date)
    }

    /// `agents.cpu_pct` of the snapshots inside `range`, oldest first.
    func cpuPoints(in range: ClosedRange<Date>) -> [MetricPoint] {
        buffer.snapshot()
            .filter { range.contains($0.t) }
            .map { MetricPoint(t: $0.t, v: $0.list.cpuPct) }
    }

    /// Agent pid to label, from the items and the idle items of the snapshot
    /// nearest to `date`, or of the latest snapshot.
    func labels(at date: Date? = nil) -> [Int32: AgentLabel] {
        guard let snap = date.flatMap({ buffer.nearest(to: $0) }) ?? buffer.latest else { return [:] }
        var out: [Int32: AgentLabel] = [:]
        for i in snap.list.items {
            out[i.pid] = AgentLabel(
                key: i.key, title: i.displayTitle, agent: i.agentName, driver: i.primaryDriver?.kind
            )
        }
        for i in snap.list.idle.items ?? [] {
            out[i.pid] = AgentLabel(
                key: i.key, title: Self.title(of: i), agent: AgentNames.agent(i.kind), driver: i.driver
            )
        }
        return out
    }

    private static func title(of i: AgentIdleItem) -> String {
        if let t = i.session?.title, !t.isEmpty { return t }
        return "\(i.kind) \(i.pid)"
    }
}
