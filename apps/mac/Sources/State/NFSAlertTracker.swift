import Foundation

/// Opens one NFS alert for each source after the rates stay over a limit for
/// 10 minutes. Local and SSH hosts use it. A Cloud host gets its alerts from
/// the cloud.
struct NFSAlertTracker: Sendable {
    /// The fixed sustain time of the NFS alert, in seconds.
    static let sustainSeconds = 600

    struct Open: Sendable, Equatable, Identifiable {
        let source: String
        var tint: ThresholdTint
        let since: Date
        var mountsPerH: Int
        var resetsPerH: Int
        var snoozedUntil: Date?

        var id: String { source }

        func isSnoozed(at now: Date) -> Bool {
            snoozedUntil.map { $0 > now } ?? false
        }
    }

    struct Change: Sendable, Equatable {
        enum Kind: Sendable, Equatable { case opened, escalated, closed }
        let kind: Kind
        let alert: Open
    }

    private var windows: [String: SustainWindow] = [:]
    private var opens: [String: Open] = [:]
    private var snoozes: [String: Date] = [:]

    /// The open alerts, worst first.
    var open: [Open] {
        opens.values.sorted {
            $0.tint.rank != $1.tint.rank ? $0.tint.rank > $1.tint.rank : $0.source < $1.source
        }
    }

    /// Takes the NFS block of one sample. A muted signal leaves its rate out.
    /// The reset rate counts only when the kernel log was read. A source that
    /// leaves the block closes its alert.
    mutating func record(
        _ info: NFSInfo?, limits: HealthLimits, muted: MutedSignals = .empty, tolerance: Double, at t: Date
    ) -> [Change] {
        let sources = info?.sources ?? []
        let useMounts = !muted.contains(.nfsMounts)
        let useResets = (info?.log ?? false) && !muted.contains(.nfsResets)
        var changes: [Change] = []

        for gone in Set(windows.keys).subtracting(sources.map(\.source)) {
            windows[gone] = nil
            if let o = opens.removeValue(forKey: gone) { changes.append(Change(kind: .closed, alert: o)) }
        }

        for s in sources {
            var level = ThresholdTint.nominal
            if useMounts { level = Self.worse(level, Self.tint(s.mountsPerH, limits.nfsMounts)) }
            if useResets { level = Self.worse(level, Self.tint(s.resetsPerH, limits.nfsResets)) }
            windows[s.source, default: SustainWindow()].record(level, at: t, keep: Self.sustainSeconds)
            let sustained = windows[s.source]?.level(sustain: Self.sustainSeconds, tolerance: tolerance) ?? .nominal

            guard var o = opens[s.source] else {
                guard sustained != .nominal else { continue }
                let o = Open(source: s.source, tint: sustained, since: t, mountsPerH: s.mountsPerH,
                             resetsPerH: s.resetsPerH, snoozedUntil: snoozes[s.source])
                opens[s.source] = o
                changes.append(Change(kind: .opened, alert: o))
                continue
            }
            o.mountsPerH = s.mountsPerH
            o.resetsPerH = s.resetsPerH
            if sustained == .nominal {
                opens[s.source] = nil
                changes.append(Change(kind: .closed, alert: o))
            } else if sustained.rank > o.tint.rank {
                o.tint = sustained
                opens[s.source] = o
                changes.append(Change(kind: .escalated, alert: o))
            } else {
                o.tint = sustained
                opens[s.source] = o
            }
        }
        return changes
    }

    /// Stops the tint of a source until `until`. The alert stays in the list.
    mutating func snooze(source: String, until: Date) {
        snoozes[source] = until
        opens[source]?.snoozedUntil = until
    }

    /// The worst tint of the open alerts that are not snoozed.
    func tint(at now: Date) -> ThresholdTint {
        opens.values.filter { !$0.isSnoozed(at: now) }.map(\.tint).max { $0.rank < $1.rank } ?? .nominal
    }

    /// The first snooze end after `now`. The tint changes then.
    func nextExpiry(after now: Date) -> Date? {
        opens.values.compactMap { $0.snoozedUntil.flatMap { $0 > now ? $0 : nil } }.min()
    }

    mutating func reset() {
        windows.removeAll()
        opens.removeAll()
    }

    private static func tint(_ v: Int, _ p: ThresholdPair) -> ThresholdTint {
        ThresholdTint(value: Double(v), warn: p.warn, critical: p.critical)
    }

    private static func worse(_ a: ThresholdTint, _ b: ThresholdTint) -> ThresholdTint {
        a.rank >= b.rank ? a : b
    }
}
