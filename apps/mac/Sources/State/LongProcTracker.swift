import Foundation

/// Identity of one process across samples. A reused PID with a new
/// start time is a new key.
struct LongProcKey: Hashable, Sendable {
    let pid: Int32
    let start: Double?
    let name: String?

    init(_ p: ProcSample) {
        pid = p.pid
        start = p.startTS?.timeIntervalSince1970
        name = p.startTS == nil ? p.name : nil
    }
}

/// A process that stayed over the CPU limit for the sustain time.
struct LongProc: Sendable, Equatable, Identifiable {
    let key: LongProcKey
    let pid: Int32
    let name: String
    let cmd: String?
    var cwd: String? = nil
    var repo: String? = nil
    var parent: String? = nil
    var ppid: Int32? = nil
    var user: String? = nil
    /// Latest CPU, `top` convention.
    let cpuPct: Double
    let highSince: Date
    let startTS: Date?

    var id: LongProcKey { key }

    /// Name cut at 24 characters, the same as the notification labels.
    var shortName: String {
        let n = name.isEmpty ? "pid \(pid)" : name
        return n.count > 24 ? String(n.prefix(23)) + "…" : n
    }

    var culprit: ProcCulprit {
        ProcCulprit(
            name: name, pid: pid, cmd: cmd, cpuPct: cpuPct,
            cwd: cwd, repo: repo, parent: parent, ppid: ppid, user: user
        )
    }

    func highFor(at now: Date) -> TimeInterval { now.timeIntervalSince(highSince) }
}

/// Follows each process of one host over time. It stores only level
/// changes, so a 24 h window stays small.
struct LongProcTracker: Sendable {
    private struct Entry: Sendable {
        var proc: ProcSample
        var window: HighWindow
        /// False when the latest sample did not list the key. Such a key
        /// keeps its history but is not reported: it can be killed.
        var present = true
    }

    private var entries: [LongProcKey: Entry] = [:]

    var trackedCount: Int { entries.count }
    var changePointCount: Int { entries.values.reduce(0) { $0 + $1.window.changeCount } }

    mutating func reset() { entries.removeAll() }

    /// Feeds one sample. `items == nil` or `skipped` records nothing, so
    /// the last level holds.
    mutating func observe(
        _ items: [ProcSample]?, skipped: Bool, at t: Date,
        rule: LongProcRule, ignored: Set<String>
    ) -> [LongProc] {
        guard rule.enabled else {
            entries.removeAll()
            return []
        }
        guard let items, !skipped else { return flagged() }
        if let latest = entries.values.map(\.window.lastAt).max(), t < latest { entries.removeAll() }

        var seen = Set<LongProcKey>()
        for p in items where !ignored.contains(p.name.lowercased()) {
            let key = LongProcKey(p)
            guard seen.insert(key).inserted else { continue }
            let high = p.cpuPct >= rule.cpuPct
            if var e = entries[key] {
                e.proc = p
                e.present = true
                record(&e, high: high, at: t, rule: rule)
                entries[key] = e
            } else if high {
                var e = Entry(proc: p, window: HighWindow(lastAt: t))
                record(&e, high: true, at: t, rule: rule)
                entries[key] = e
            }
        }
        for key in entries.keys where !seen.contains(key) {
            guard var e = entries[key] else { continue }
            if ignored.contains(e.proc.name.lowercased()) {
                entries[key] = nil
                continue
            }
            e.present = false
            record(&e, high: false, at: t, rule: rule)
            entries[key] = e
        }
        entries = entries.filter { $0.value.window.hasHigh }
        return flagged()
    }

    func flagged() -> [LongProc] {
        entries.compactMap { key, e -> LongProc? in
            guard e.window.flagged, e.present, let since = e.window.highSince else { return nil }
            return LongProc(
                key: key, pid: e.proc.pid, name: e.proc.name, cmd: e.proc.cmd,
                cwd: e.proc.cwd, repo: e.proc.repo, parent: e.proc.parent, ppid: e.proc.ppid, user: e.proc.user,
                cpuPct: e.proc.cpuPct, highSince: since, startTS: e.proc.startTS
            )
        }
        .sorted { $0.cpuPct > $1.cpuPct }
    }

    private func record(_ e: inout Entry, high: Bool, at t: Date, rule: LongProcRule) {
        e.window.record(high: high, at: t, sustain: Double(rule.sustainSeconds))
    }
}
