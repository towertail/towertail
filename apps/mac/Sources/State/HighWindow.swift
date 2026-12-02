import Foundation

/// Level changes of one signal over time. It flags when the high part of the
/// sustain window is at least `LongProcRule.tolerance`. It stores only level
/// changes, so a 24 h window stays small.
struct HighWindow: Sendable {
    private struct Point: Sendable {
        let t: Date
        let high: Bool
    }

    private var points: [Point] = []
    private(set) var lastAt: Date
    private(set) var highSince: Date?
    private(set) var flagged = false

    init(lastAt: Date) { self.lastAt = lastAt }

    var changeCount: Int { points.count }
    var hasHigh: Bool { points.contains(where: \.high) }

    mutating func record(high: Bool, at t: Date, sustain: TimeInterval) {
        if points.last?.high != high { points.append(Point(t: t, high: high)) }
        lastAt = t
        if high, highSince == nil { highSince = t }
        let start = t.addingTimeInterval(-sustain)
        while points.count > 1, points[1].t <= start { points.removeFirst() }
        let full = points.first.map { $0.t <= start } ?? false
        flagged = full && Self.highFraction(points, from: start, to: t) >= LongProcRule.tolerance
        // The run ends when its own high fraction falls below the tolerance.
        if !flagged, let since = highSince {
            let from = max(since, start)
            if t > from, Self.highFraction(points, from: from, to: t) < LongProcRule.tolerance {
                highSince = high ? t : nil
            }
        }
    }

    /// Time-weighted high fraction over `start...now`. Each point holds
    /// its level until the next point.
    private static func highFraction(_ points: [Point], from start: Date, to now: Date) -> Double {
        let span = now.timeIntervalSince(start)
        guard span > 0 else { return 0 }
        var high = 0.0
        for (i, p) in points.enumerated() where p.high {
            let end = i + 1 < points.count ? points[i + 1].t : now
            let d = end.timeIntervalSince(max(p.t, start))
            if d > 0 { high += d }
        }
        return high / span
    }
}
