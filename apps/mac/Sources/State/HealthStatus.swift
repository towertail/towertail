import Foundation

/// Host health evaluated from one sample's `health` block and disk inodes.
/// All limits come from `MetricThresholds`.
struct HealthStatus: Sendable, Equatable {
    enum Signal: Sendable, Hashable {
        case procs, zombies, pids, files, memPressure, ioPressure, inodes, longProc
        case dockerVolumes, dockerSpace, networkMounts, collectorTimeouts, sampleTime
        case nfsMounts, nfsResets, kernelPanics, dockerRuntime
    }

    struct Reason: Sendable, Equatable {
        let signal: Signal
        let tint: ThresholdTint
        let text: String
    }

    /// Critical reasons first, then warn.
    let reasons: [Reason]
    let info: HealthInfo?

    static let empty = HealthStatus(reasons: [], info: nil)

    /// Reasons that can alert. Score-only reasons are not in it.
    var alertReasons: [Reason] { reasons.filter { !$0.signal.isScoreOnly } }

    /// Tint of the alert reasons. The card and the host state use it.
    var tint: ThresholdTint {
        if alertReasons.contains(where: { $0.tint == .critical }) { return .critical }
        if alertReasons.contains(where: { $0.tint == .warn }) { return .warn }
        return .nominal
    }

    /// Tint for the health sustain window. Inodes alert at once like disk
    /// space, and long processes have their own sustain time. NFS and panic
    /// signals have their own alerts. Muted and score-only signals do not count.
    func alertTint(muted: MutedSignals) -> ThresholdTint {
        let rest = reasons(unmuted: muted).filter {
            $0.signal != .inodes && $0.signal != .longProc && !$0.signal.hasOwnAlert
        }
        if rest.contains(where: { $0.tint == .critical }) { return .critical }
        if rest.contains(where: { $0.tint == .warn }) { return .warn }
        return .nominal
    }

    init(reasons: [Reason], info: HealthInfo?) {
        self.reasons = reasons
        self.info = info
    }

    /// The alert reasons that are not muted.
    func reasons(unmuted muted: MutedSignals) -> [Reason] {
        alertReasons.filter { !muted.mutes($0.signal) }
    }

    func alertTint(of signal: Signal, muted: MutedSignals) -> ThresholdTint {
        muted.mutes(signal) || signal.isScoreOnly ? .nominal : tint(of: signal)
    }

    /// `kernelCriticalOnly`: with no pressure number, only the kernel
    /// critical level alerts. Use it when the host overrides memory pressure.
    /// `inodeRatio` is the worst inode ratio of a summary. It counts only
    /// when `disks` is nil.
    init(
        info: HealthInfo?, disks: [DiskSample]?, thresholds t: MetricThresholds,
        longProcs: [LongProc] = [], now: Date = Date(), kernelCriticalOnly: Bool = false,
        inodeRatio: Double? = nil
    ) {
        var out: [Reason] = []
        func add(_ signal: Signal, _ tint: ThresholdTint, _ text: String) {
            if tint != .nominal { out.append(Reason(signal: signal, tint: tint, text: text)) }
        }

        if let h = info {
            add(.procs, ThresholdTint(value: Double(h.procs), warn: Double(t.procsWarn), critical: Double(t.procsCritical)),
                "\(Self.count(h.procs)) processes")
            if let z = h.zombies {
                let top = h.zombieParents?.first.map { " (\($0.name))" } ?? ""
                add(.zombies, ThresholdTint(value: Double(z), warn: Double(t.zombiesWarn), critical: Double(t.zombiesCritical)),
                    "\(Self.count(z)) zombies\(top)")
            }
            if let f = Self.fraction(h.pidsUsed, h.pidsMax) {
                add(.pids, ThresholdTint(value: f, warn: t.health.pids.warn, critical: t.health.pids.critical),
                    "PIDs \(Self.pct(f)) of limit")
            }
            if let f = Self.fraction(h.filesUsed, h.filesMax) {
                add(.files, ThresholdTint(value: f, warn: t.health.files.warn, critical: t.health.files.critical),
                    "Open files \(Self.pct(f)) of limit")
            }
            if let pct = h.memPressurePct {
                let mac = t.health.macMemPressure
                add(.memPressure, ThresholdTint(value: Double(pct), warn: mac.warn, critical: mac.critical),
                    "Memory pressure \(pct)%")
            } else if let p = h.psi {
                if p.memFull >= t.health.memPressure.critical {
                    add(.memPressure, .critical, "Memory pressure \(Int(p.memFull.rounded()))%")
                } else if p.memSome >= t.health.memPressure.warn {
                    add(.memPressure, .warn, "Memory pressure \(Int(p.memSome.rounded()))%")
                }
            } else {
                // A sampler older than 1.3.0 sends only the kernel level.
                switch h.memPressure {
                case 4: add(.memPressure, .critical, "Memory pressure critical")
                case 2 where !kernelCriticalOnly: add(.memPressure, .warn, "Memory pressure high")
                default: break
                }
            }
            if let p = h.psi {
                add(.ioPressure, ThresholdTint(value: p.ioFull, warn: t.health.ioPressure.warn, critical: t.health.ioPressure.critical),
                    "I/O pressure \(Int(p.ioFull.rounded()))%")
            }
            // The texts are the same as the server texts.
            if let d = h.docker, d.isRead {
                add(.dockerVolumes, Self.level(Double(d.volumesUnused), t.health.dockerVolumes),
                    "\(Self.count(d.volumesUnused)) unused Docker volumes")
                add(.dockerSpace, Self.level(Double(d.reclaimable.total), t.health.dockerSpace),
                    "Docker space to free \(ByteFormat.gigabytes(d.reclaimable.total))")
            }
            if let m = h.mounts {
                add(.networkMounts, Self.level(Double(m.network), t.health.networkMounts),
                    "\(Self.count(m.network)) network mounts")
            }
            if let n = h.nfs {
                if let worst = n.sources.max(by: { $0.mountsPerH < $1.mountsPerH }) {
                    add(.nfsMounts, Self.level(Double(worst.mountsPerH), t.health.nfsMounts),
                        "\(Self.count(worst.mountsPerH)) NFS mounts/h from \(worst.source)")
                }
                if n.log, let worst = n.sources.max(by: { $0.resetsPerH < $1.resetsPerH }) {
                    add(.nfsResets, Self.level(Double(worst.resetsPerH), t.health.nfsResets),
                        "\(Self.count(worst.resetsPerH)) NFS resets/h from \(worst.source)")
                }
            }
            if let c = h.crashes, c.isRead {
                add(.kernelPanics, Self.level(Double(c.panics7d), t.health.kernelPanics),
                    c.panics7d == 1 ? "1 kernel panic in 7 days" : "\(Self.count(c.panics7d)) kernel panics in 7 days")
            }
            if let s = h.sampler {
                var text = "\(Self.count(s.timeouts10m)) collector timeouts in 10 min"
                if let names = s.timeoutCollectors, !names.isEmpty { text += " (\(names.joined(separator: ", ")))" }
                add(.collectorTimeouts, Self.level(Double(s.timeouts10m), t.health.collectorTimeouts), text)
                let sec = Double(s.sampleMs) / 1000
                add(.sampleTime, Self.level(sec, t.health.sampleTime), "Sample took \(String(format: "%.1f", sec)) s")
            }
        }
        if disks == nil, let f = inodeRatio {
            add(.inodes, ThresholdTint(value: f, warn: t.health.inodes.warn, critical: t.health.inodes.critical),
                "Inodes \(Self.pct(f))")
        }
        for d in disks ?? [] {
            if let f = Self.fraction(d.inodesUsed, d.inodesTotal) {
                add(.inodes, ThresholdTint(value: f, warn: t.health.inodes.warn, critical: t.health.inodes.critical),
                    "Inodes \(Self.pct(f)) on \(d.mount)")
            }
        }

        for p in longProcs {
            add(.longProc, .warn, Self.longProcText(p, now: now))
        }

        self.reasons = out.filter { $0.tint == .critical } + out.filter { $0.tint == .warn }
        self.info = info
    }

    /// Worst tint among reasons for one signal.
    func tint(of signal: Signal) -> ThresholdTint {
        reasons.first(where: { $0.signal == signal })?.tint ?? .nominal
    }

    /// First alert reason plus "+N more", for the compact card line.
    var summary: String? {
        let list = alertReasons
        guard let first = list.first else { return nil }
        return list.count > 1 ? "\(first.text) +\(list.count - 1) more" : first.text
    }

    /// "OrbStack Helper 85% for 3h".
    static func longProcText(_ p: LongProc, now: Date) -> String {
        "\(p.shortName) \(Int(p.cpuPct.rounded()))% for \(ShortDuration.text(p.highFor(at: now)))"
    }

    static func fraction(_ used: Int64?, _ max: Int64?) -> Double? {
        guard let used, let max, max > 0 else { return nil }
        return Double(used) / Double(max)
    }

    private static func level(_ v: Double, _ p: ThresholdPair) -> ThresholdTint {
        ThresholdTint(value: v, warn: p.warn, critical: p.critical)
    }

    static func count(_ n: Int) -> String {
        n.formatted(.number.grouping(.automatic))
    }

    private static func pct(_ f: Double) -> String {
        "\(Int((f * 100).rounded()))%"
    }
}

extension HealthStatus.Signal {
    /// The threshold metric of the signal. `.longProc` and `.dockerRuntime` have none.
    var metric: ThresholdMetric? {
        switch self {
        case .procs: return .procs
        case .zombies: return .zombies
        case .pids: return .pids
        case .files: return .files
        case .memPressure: return .memPressure
        case .ioPressure: return .ioPressure
        case .inodes: return .inodes
        case .dockerVolumes: return .dockerVolumes
        case .dockerSpace: return .dockerSpace
        case .networkMounts: return .networkMounts
        case .collectorTimeouts: return .collectorTimeouts
        case .sampleTime: return .sampleTime
        case .nfsMounts: return .nfsMounts
        case .nfsResets: return .nfsResets
        case .kernelPanics: return .kernelPanics
        case .longProc, .dockerRuntime: return nil
        }
    }

    /// The signal has its own alert, not the combined health alert.
    var hasOwnAlert: Bool { metric?.hasOwnAlert ?? false }

    /// The signal changes the score but never alerts.
    var isScoreOnly: Bool { metric?.isScoreOnly ?? false }
}
