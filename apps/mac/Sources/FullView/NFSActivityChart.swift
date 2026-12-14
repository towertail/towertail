import SwiftUI

/// The NFS events of one time slot, as a count.
struct NFSBucket: Equatable, Identifiable {
    let start: Date
    var mounts: Double
    var resets: Double

    var id: Date { start }

    static let step: TimeInterval = 30 * 60
    static let limit = 24

    /// Turns the hourly rates into the events of each slot: the mean rate of
    /// the slot times its length. A slot with no point has 0. The newest
    /// `limit` slots of the window are the result, oldest first.
    static func buckets(
        mounts: [MetricPoint], resets: [MetricPoint], window: ClosedRange<Date>,
        step: TimeInterval = step, limit: Int = limit
    ) -> [NFSBucket] {
        func slot(_ t: Date) -> Int { Int((t.timeIntervalSince1970 / step).rounded(.down)) }
        let last = slot(window.upperBound)
        let first = max(slot(window.lowerBound), last - limit + 1)
        guard first <= last else { return [] }

        func means(_ points: [MetricPoint]) -> [Int: Double] {
            var sums: [Int: (total: Double, n: Int)] = [:]
            for p in points where window.contains(p.t) {
                let s = slot(p.t)
                guard s >= first, s <= last else { continue }
                sums[s, default: (0, 0)].total += p.v
                sums[s, default: (0, 0)].n += 1
            }
            return sums.mapValues { $0.total / Double($0.n) * step / 3600 }
        }
        let m = means(mounts)
        let r = means(resets)
        return (first...last).map { s in
            NFSBucket(start: Date(timeIntervalSince1970: Double(s) * step), mounts: m[s] ?? 0, resets: r[s] ?? 0)
        }
    }
}

/// Bars of the NFS mounts and resets for each slot. The alert and the panic
/// have a mark above their slot.
struct NFSActivityChart: View {
    let buckets: [NFSBucket]
    var alertAt: Date? = nil
    var panicAt: Date? = nil
    var now: Date = Date()

    static let mountColor = WB.info
    static let resetColor = Color(light: 0xff9500, dark: 0xff9f0a)
    private static let barHeight: CGFloat = 130

    var body: some View {
        let top = max(buckets.map { max($0.mounts, $0.resets) }.max() ?? 0, 10)
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(buckets) { b in
                column(b, top: top)
            }
        }
        .padding(.horizontal, 14).padding(.top, 26).padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }

    private func column(_ b: NFSBucket, top: Double) -> some View {
        let marks = marks(of: b)
        return VStack(spacing: 4) {
            Text(marks.joined(separator: " · "))
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(marks.isEmpty ? .clear : (marks.contains { $0 != "now" } ? ThresholdTint.critical.color : Color.primary))
                .fixedSize().frame(width: 0, height: 13)
            ZStack(alignment: .bottom) {
                HStack(alignment: .bottom, spacing: 2) {
                    bar(b.mounts, top: top, color: Self.mountColor)
                    bar(b.resets, top: top, color: Self.resetColor)
                }
                if contains(panicAt, b) {
                    Capsule().fill(Color(light: 0xff3b30, dark: 0xff453a)).frame(width: 3, height: Self.barHeight - 6)
                }
            }
            .frame(height: Self.barHeight, alignment: .bottom)
            Text(label(b)).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(WB.faint)
                .fixedSize().frame(width: 0, height: 13)
        }
        .frame(maxWidth: .infinity)
    }

    private func bar(_ v: Double, top: Double, color: Color) -> some View {
        UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2)
            .fill(v > 0 ? color : .clear)
            .frame(width: 9, height: v > 0 ? max(2, CGFloat(v / top) * Self.barHeight) : 0)
    }

    private func contains(_ t: Date?, _ b: NFSBucket) -> Bool {
        guard let t else { return false }
        return t >= b.start && t < b.start.addingTimeInterval(NFSBucket.step)
    }

    private func marks(of b: NFSBucket) -> [String] {
        var out: [String] = []
        if let a = alertAt, contains(a, b) { out.append("alert " + Self.time(a)) }
        if contains(panicAt, b) { out.append("panic " + Self.time(panicAt ?? b.start)) }
        if contains(now, b), out.isEmpty { out.append("now") }
        return out
    }

    /// The hour on the full hour only.
    private func label(_ b: NFSBucket) -> String {
        Calendar.current.component(.minute, from: b.start) == 0 ? Self.time(b.start) : ""
    }

    private static func time(_ d: Date) -> String { d.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute()) }
}
