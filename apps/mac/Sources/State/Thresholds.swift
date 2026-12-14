import Foundation

/// Warn and critical levels for one metric. Units depend on the metric.
struct ThresholdPair: Codable, Sendable, Equatable {
    var warn: Double
    var critical: Double

    init(warn: Double, critical: Double) {
        self.warn = warn
        self.critical = max(warn, critical)
    }
}

/// Host health limits other than process and zombie counts.
/// PID use, open files and inodes are fractions. Linux pressure is PSI avg10
/// percent. macOS pressure is the percent of memory in use. Docker volumes
/// and network mounts are counts. Docker space is in bytes. Collector
/// timeouts are a count in 10 minutes. Sample time is in seconds. NFS mounts
/// and resets are a count in 1 hour. Kernel panics are a count in 7 days.
struct HealthLimits: Codable, Sendable, Equatable {
    var pids: ThresholdPair
    var files: ThresholdPair
    var inodes: ThresholdPair
    /// Linux PSI avg10. Warns on some, goes critical on full.
    var memPressure: ThresholdPair
    var ioPressure: ThresholdPair
    /// macOS memory in use (`mem_pressure_pct`), in percent.
    var macMemPressure: ThresholdPair
    var dockerVolumes: ThresholdPair
    var dockerSpace: ThresholdPair
    var networkMounts: ThresholdPair
    var collectorTimeouts: ThresholdPair
    var sampleTime: ThresholdPair
    var nfsMounts: ThresholdPair
    var nfsResets: ThresholdPair
    var kernelPanics: ThresholdPair

    static let macMemPressureDefault = ThresholdPair(warn: 80, critical: 90)
    static let dockerVolumesDefault = ThresholdPair(warn: 50, critical: 200)
    static let dockerSpaceDefault = ThresholdPair(warn: 20e9, critical: 50e9)
    static let networkMountsDefault = ThresholdPair(warn: 100, critical: 250)
    static let collectorTimeoutsDefault = ThresholdPair(warn: 1, critical: 3)
    static let sampleTimeDefault = ThresholdPair(warn: 5, critical: 10)
    static let nfsMountsDefault = ThresholdPair(warn: 100, critical: 500)
    static let nfsResetsDefault = ThresholdPair(warn: 10, critical: 100)
    static let kernelPanicsDefault = ThresholdPair(warn: 1, critical: 2)

    static let defaults = HealthLimits(
        pids: ThresholdPair(warn: 0.70, critical: 0.90),
        files: ThresholdPair(warn: 0.80, critical: 0.95),
        inodes: ThresholdPair(warn: 0.85, critical: 0.95),
        memPressure: ThresholdPair(warn: 10, critical: 20),
        ioPressure: ThresholdPair(warn: 20, critical: 40)
    )

    init(pids: ThresholdPair, files: ThresholdPair, inodes: ThresholdPair,
         memPressure: ThresholdPair, ioPressure: ThresholdPair,
         macMemPressure: ThresholdPair = HealthLimits.macMemPressureDefault,
         dockerVolumes: ThresholdPair = HealthLimits.dockerVolumesDefault,
         dockerSpace: ThresholdPair = HealthLimits.dockerSpaceDefault,
         networkMounts: ThresholdPair = HealthLimits.networkMountsDefault,
         collectorTimeouts: ThresholdPair = HealthLimits.collectorTimeoutsDefault,
         sampleTime: ThresholdPair = HealthLimits.sampleTimeDefault,
         nfsMounts: ThresholdPair = HealthLimits.nfsMountsDefault,
         nfsResets: ThresholdPair = HealthLimits.nfsResetsDefault,
         kernelPanics: ThresholdPair = HealthLimits.kernelPanicsDefault) {
        self.pids = pids
        self.files = files
        self.inodes = inodes
        self.memPressure = memPressure
        self.ioPressure = ioPressure
        self.macMemPressure = macMemPressure
        self.dockerVolumes = dockerVolumes
        self.dockerSpace = dockerSpace
        self.networkMounts = networkMounts
        self.collectorTimeouts = collectorTimeouts
        self.sampleTime = sampleTime
        self.nfsMounts = nfsMounts
        self.nfsResets = nfsResets
        self.kernelPanics = kernelPanics
    }

    enum CodingKeys: String, CodingKey {
        case pids, files, inodes, memPressure, ioPressure, macMemPressure
        case dockerVolumes, dockerSpace, networkMounts, collectorTimeouts, sampleTime
        case nfsMounts, nfsResets, kernelPanics
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.defaults
        self.init(
            pids: try c.decodeIfPresent(ThresholdPair.self, forKey: .pids) ?? d.pids,
            files: try c.decodeIfPresent(ThresholdPair.self, forKey: .files) ?? d.files,
            inodes: try c.decodeIfPresent(ThresholdPair.self, forKey: .inodes) ?? d.inodes,
            memPressure: try c.decodeIfPresent(ThresholdPair.self, forKey: .memPressure) ?? d.memPressure,
            ioPressure: try c.decodeIfPresent(ThresholdPair.self, forKey: .ioPressure) ?? d.ioPressure,
            macMemPressure: try c.decodeIfPresent(ThresholdPair.self, forKey: .macMemPressure) ?? d.macMemPressure,
            dockerVolumes: try c.decodeIfPresent(ThresholdPair.self, forKey: .dockerVolumes) ?? d.dockerVolumes,
            dockerSpace: try c.decodeIfPresent(ThresholdPair.self, forKey: .dockerSpace) ?? d.dockerSpace,
            networkMounts: try c.decodeIfPresent(ThresholdPair.self, forKey: .networkMounts) ?? d.networkMounts,
            collectorTimeouts: try c.decodeIfPresent(ThresholdPair.self, forKey: .collectorTimeouts) ?? d.collectorTimeouts,
            sampleTime: try c.decodeIfPresent(ThresholdPair.self, forKey: .sampleTime) ?? d.sampleTime,
            nfsMounts: try c.decodeIfPresent(ThresholdPair.self, forKey: .nfsMounts) ?? Self.nfsMountsDefault,
            nfsResets: try c.decodeIfPresent(ThresholdPair.self, forKey: .nfsResets) ?? Self.nfsResetsDefault,
            kernelPanics: try c.decodeIfPresent(ThresholdPair.self, forKey: .kernelPanics) ?? Self.kernelPanicsDefault
        )
    }
}

/// Metrics that have a warn/critical pair a node can override.
enum ThresholdMetric: String, CaseIterable, Identifiable, Sendable {
    case cpu, mem, disk, procs, zombies
    case pids, files, inodes, memPressure, ioPressure
    case dockerVolumes, dockerSpace, networkMounts, collectorTimeouts, sampleTime
    case nfsMounts, nfsResets, kernelPanics

    static let usage: [ThresholdMetric] = [.cpu, .mem, .disk]
    static let health: [ThresholdMetric] = [
        .procs, .zombies, .pids, .files, .inodes, .memPressure, .ioPressure,
        .dockerVolumes, .dockerSpace, .networkMounts, .collectorTimeouts, .sampleTime,
        .nfsMounts, .nfsResets, .kernelPanics,
    ]
    /// Health checks behind "More checks" in the Alerts tab.
    static let moreHealth: [ThresholdMetric] = [
        .pids, .files, .inodes, .memPressure, .ioPressure,
        .dockerVolumes, .dockerSpace, .networkMounts, .collectorTimeouts, .sampleTime,
        .nfsMounts, .nfsResets, .kernelPanics,
    ]
    /// Checks that change the health score but never alert (server `ScoreOnlyMetrics`).
    static let scoreOnly: Set<ThresholdMetric> = [.dockerVolumes, .dockerSpace, .networkMounts, .collectorTimeouts, .sampleTime]

    /// Checks that have their own alert, not the combined health alert.
    static let ownAlert: Set<ThresholdMetric> = [.nfsMounts, .nfsResets, .kernelPanics]

    var isScoreOnly: Bool { Self.scoreOnly.contains(self) }
    var hasOwnAlert: Bool { Self.ownAlert.contains(self) }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cpu: return "CPU"
        case .mem: return "Memory"
        case .disk: return "Disk"
        case .procs: return "Processes"
        case .zombies: return "Zombies"
        case .pids: return "PID use"
        case .files: return "Open files"
        case .inodes: return "Inodes"
        case .memPressure: return "Memory pressure"
        case .ioPressure: return "I/O pressure"
        case .dockerVolumes: return "Unused Docker volumes"
        case .dockerSpace: return "Docker space to free"
        case .networkMounts: return "Network mounts"
        case .collectorTimeouts: return "Collector timeouts"
        case .sampleTime: return "Sample time"
        case .nfsMounts: return "NFS mount churn"
        case .nfsResets: return "NFS resets"
        case .kernelPanics: return "Kernel panics"
        }
    }

    /// An empty or unknown `hostOS` gives the help for all OSes.
    func help(hostOS: String?) -> String? {
        switch self {
        case .memPressure:
            let mac = "Memory in use from the macOS memory status (100 − free %)."
            let linux = "PSI avg10. Warns on some, goes critical on full."
            switch hostOS {
            case "darwin": return mac
            case "linux": return linux
            default: return "\(mac) \(linux)"
            }
        case .ioPressure: return "PSI avg10, full."
        case .dockerSpace: return "Space that a Docker prune frees."
        case .networkMounts: return "OrbStack makes one NFS mount for each Docker volume and image."
        case .collectorTimeouts: return "Collector timeouts in the last 10 minutes."
        case .sampleTime: return "Time that one sample takes on the host."
        case .nfsMounts: return "NFS mounts each hour, for each server. Alerts after 10 minutes."
        case .nfsResets: return "NFS connections that the server resets each hour. Alerts after 10 minutes."
        case .kernelPanics: return "Kernel panics in the last 7 days. Alerts at once."
        default: return nil
        }
    }

    /// Fraction metrics are stored as 0...1 and show as percent.
    var isFraction: Bool {
        switch self {
        case .cpu, .mem, .disk, .pids, .files, .inodes: return true
        case .procs, .zombies, .memPressure, .ioPressure: return false
        case .dockerVolumes, .dockerSpace, .networkMounts, .collectorTimeouts, .sampleTime: return false
        case .nfsMounts, .nfsResets, .kernelPanics: return false
        }
    }

    var isCount: Bool {
        switch self {
        case .procs, .zombies, .dockerVolumes, .networkMounts, .collectorTimeouts: return true
        case .nfsMounts, .nfsResets, .kernelPanics: return true
        default: return false
        }
    }

    /// Factor from the stored value to the value the user edits. Docker
    /// space edits in GB.
    var scale: Double {
        if self == .dockerSpace { return 1e-9 }
        return isFraction ? 100 : 1
    }

    var unit: String {
        switch self {
        case .dockerSpace: return "GB"
        case .sampleTime: return "s"
        case .nfsMounts, .nfsResets: return "/ h"
        default: return isCount ? "" : "%"
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .dockerSpace: return 1...100_000
        case .sampleTime: return 1...60
        default: return isCount ? 1...1_000_000 : 1...100
        }
    }

    /// The alert rule that times this metric.
    var alertMetric: Metric {
        switch self {
        case .cpu: return .cpu
        case .mem: return .mem
        case .disk: return .disk
        default: return .health
        }
    }

    init?(_ metric: Metric) {
        switch metric {
        case .cpu: self = .cpu
        case .mem: self = .mem
        case .disk: self = .disk
        default: return nil
        }
    }

    func format(_ v: Double) -> String {
        if isCount { return Int(v).formatted(.number.grouping(.automatic)) }
        switch self {
        case .dockerSpace, .sampleTime: return "\(Int((v * scale).rounded())) \(unit)"
        default: return "\(Int((v * scale).rounded()))%"
        }
    }
}

struct MetricThresholds: Sendable, Equatable, Codable {
    var cpuWarn: Double
    var cpuCritical: Double
    var memWarn: Double
    var memCritical: Double
    var diskWarn: Double
    var diskCritical: Double
    /// Host health counts. See `HealthStatus` for the other health rules.
    var procsWarn: Int
    var procsCritical: Int
    var zombiesWarn: Int
    var zombiesCritical: Int
    var health: HealthLimits

    static let defaultProcsWarn = 5000
    static let defaultProcsCritical = 20000
    static let defaultZombiesWarn = 200
    static let defaultZombiesCritical = 2000

    static let defaults = MetricThresholds(
        cpuWarn: 0.75, cpuCritical: 0.90,
        memWarn: 0.75, memCritical: 0.90,
        diskWarn: 0.85, diskCritical: 0.95
    )

    enum CodingKeys: String, CodingKey {
        case cpuWarn, cpuCritical, memWarn, memCritical, diskWarn, diskCritical
        case procsWarn, procsCritical, zombiesWarn, zombiesCritical
        case health
    }

    init(
        cpuWarn: Double, cpuCritical: Double,
        memWarn: Double, memCritical: Double,
        diskWarn: Double, diskCritical: Double,
        procsWarn: Int = defaultProcsWarn,
        procsCritical: Int = defaultProcsCritical,
        zombiesWarn: Int = defaultZombiesWarn,
        zombiesCritical: Int = defaultZombiesCritical,
        health: HealthLimits = .defaults
    ) {
        self.cpuWarn = cpuWarn
        self.cpuCritical = cpuCritical
        self.memWarn = memWarn
        self.memCritical = memCritical
        self.diskWarn = diskWarn
        self.diskCritical = diskCritical
        self.procsWarn = max(1, procsWarn)
        self.procsCritical = max(self.procsWarn, procsCritical)
        self.zombiesWarn = max(1, zombiesWarn)
        self.zombiesCritical = max(self.zombiesWarn, zombiesCritical)
        self.health = health
    }

    init(_ p: PersistedThresholds) {
        self.init(
            cpuWarn: p.cpuWarn, cpuCritical: p.cpuCritical,
            memWarn: p.memWarn, memCritical: p.memCritical,
            diskWarn: p.diskWarn, diskCritical: p.diskCritical,
            procsWarn: p.procsWarn, procsCritical: p.procsCritical,
            zombiesWarn: p.zombiesWarn, zombiesCritical: p.zombiesCritical,
            health: p.health
        )
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let cpuW = try c.decode(Double.self, forKey: .cpuWarn)
        let cpuC = try c.decode(Double.self, forKey: .cpuCritical)
        let memW = try c.decode(Double.self, forKey: .memWarn)
        let memC = try c.decode(Double.self, forKey: .memCritical)
        let diskW = try c.decode(Double.self, forKey: .diskWarn)
        let diskC = try c.decode(Double.self, forKey: .diskCritical)
        self.init(
            cpuWarn: cpuW, cpuCritical: cpuC,
            memWarn: memW, memCritical: memC,
            diskWarn: diskW, diskCritical: diskC,
            procsWarn: try c.decodeIfPresent(Int.self, forKey: .procsWarn) ?? Self.defaultProcsWarn,
            procsCritical: try c.decodeIfPresent(Int.self, forKey: .procsCritical) ?? Self.defaultProcsCritical,
            zombiesWarn: try c.decodeIfPresent(Int.self, forKey: .zombiesWarn) ?? Self.defaultZombiesWarn,
            zombiesCritical: try c.decodeIfPresent(Int.self, forKey: .zombiesCritical) ?? Self.defaultZombiesCritical,
            health: try c.decodeIfPresent(HealthLimits.self, forKey: .health) ?? .defaults
        )
    }

    /// Warn/critical pair for one metric. Counts are stored as Int and
    /// round on set.
    subscript(metric: ThresholdMetric) -> ThresholdPair {
        get {
            switch metric {
            case .cpu: return ThresholdPair(warn: cpuWarn, critical: cpuCritical)
            case .mem: return ThresholdPair(warn: memWarn, critical: memCritical)
            case .disk: return ThresholdPair(warn: diskWarn, critical: diskCritical)
            case .procs: return ThresholdPair(warn: Double(procsWarn), critical: Double(procsCritical))
            case .zombies: return ThresholdPair(warn: Double(zombiesWarn), critical: Double(zombiesCritical))
            case .pids: return health.pids
            case .files: return health.files
            case .inodes: return health.inodes
            case .memPressure: return health.memPressure
            case .ioPressure: return health.ioPressure
            case .dockerVolumes: return health.dockerVolumes
            case .dockerSpace: return health.dockerSpace
            case .networkMounts: return health.networkMounts
            case .collectorTimeouts: return health.collectorTimeouts
            case .sampleTime: return health.sampleTime
            case .nfsMounts: return health.nfsMounts
            case .nfsResets: return health.nfsResets
            case .kernelPanics: return health.kernelPanics
            }
        }
        set {
            switch metric {
            case .cpu: cpuWarn = newValue.warn; cpuCritical = newValue.critical
            case .mem: memWarn = newValue.warn; memCritical = newValue.critical
            case .disk: diskWarn = newValue.warn; diskCritical = newValue.critical
            case .procs:
                procsWarn = max(1, Int(newValue.warn.rounded()))
                procsCritical = max(procsWarn, Int(newValue.critical.rounded()))
            case .zombies:
                zombiesWarn = max(1, Int(newValue.warn.rounded()))
                zombiesCritical = max(zombiesWarn, Int(newValue.critical.rounded()))
            case .pids: health.pids = newValue
            case .files: health.files = newValue
            case .inodes: health.inodes = newValue
            case .memPressure: health.memPressure = newValue
            case .ioPressure: health.ioPressure = newValue
            case .dockerVolumes: health.dockerVolumes = newValue
            case .dockerSpace: health.dockerSpace = newValue
            case .networkMounts: health.networkMounts = newValue
            case .collectorTimeouts: health.collectorTimeouts = newValue
            case .sampleTime: health.sampleTime = newValue
            case .nfsMounts: health.nfsMounts = newValue
            case .nfsResets: health.nfsResets = newValue
            case .kernelPanics: health.kernelPanics = newValue
            }
        }
    }

    /// The pair that applies to a host. On macOS, memory pressure uses the
    /// memory-in-use pair.
    func pair(for metric: ThresholdMetric, hostOS: String?) -> ThresholdPair {
        if metric == .memPressure && hostOS == "darwin" { return health.macMemPressure }
        return self[metric]
    }

    /// Effective thresholds for a host: each overridden metric replaces the
    /// global pair.
    static func effective(global: MetricThresholds, override: ThresholdOverrides?) -> MetricThresholds {
        override?.applied(to: global) ?? global
    }
}

/// Per-node threshold overrides. A nil metric uses the global value.
struct ThresholdOverrides: Codable, Sendable, Equatable {
    var cpu: ThresholdPair?
    var mem: ThresholdPair?
    var disk: ThresholdPair?
    var procs: ThresholdPair?
    var zombies: ThresholdPair?
    var pids: ThresholdPair?
    var files: ThresholdPair?
    var inodes: ThresholdPair?
    var memPressure: ThresholdPair?
    var ioPressure: ThresholdPair?
    var dockerVolumes: ThresholdPair?
    var dockerSpace: ThresholdPair?
    var networkMounts: ThresholdPair?
    var collectorTimeouts: ThresholdPair?
    var sampleTime: ThresholdPair?
    var nfsMounts: ThresholdPair?
    var nfsResets: ThresholdPair?
    var kernelPanics: ThresholdPair?

    init(cpu: ThresholdPair? = nil, mem: ThresholdPair? = nil, disk: ThresholdPair? = nil,
         procs: ThresholdPair? = nil, zombies: ThresholdPair? = nil,
         pids: ThresholdPair? = nil, files: ThresholdPair? = nil, inodes: ThresholdPair? = nil,
         memPressure: ThresholdPair? = nil, ioPressure: ThresholdPair? = nil,
         dockerVolumes: ThresholdPair? = nil, dockerSpace: ThresholdPair? = nil,
         networkMounts: ThresholdPair? = nil, collectorTimeouts: ThresholdPair? = nil,
         sampleTime: ThresholdPair? = nil,
         nfsMounts: ThresholdPair? = nil, nfsResets: ThresholdPair? = nil, kernelPanics: ThresholdPair? = nil) {
        self.cpu = cpu
        self.mem = mem
        self.disk = disk
        self.procs = procs
        self.zombies = zombies
        self.pids = pids
        self.files = files
        self.inodes = inodes
        self.memPressure = memPressure
        self.ioPressure = ioPressure
        self.dockerVolumes = dockerVolumes
        self.dockerSpace = dockerSpace
        self.networkMounts = networkMounts
        self.collectorTimeouts = collectorTimeouts
        self.sampleTime = sampleTime
        self.nfsMounts = nfsMounts
        self.nfsResets = nfsResets
        self.kernelPanics = kernelPanics
    }

    /// The old all-or-nothing override set CPU, memory and disk only.
    init(legacy t: MetricThresholds) {
        self.init(cpu: t[.cpu], mem: t[.mem], disk: t[.disk])
    }

    var isEmpty: Bool { ThresholdMetric.allCases.allSatisfy { self[$0] == nil } }

    var overridden: [ThresholdMetric] { ThresholdMetric.allCases.filter { self[$0] != nil } }

    subscript(metric: ThresholdMetric) -> ThresholdPair? {
        get {
            switch metric {
            case .cpu: return cpu
            case .mem: return mem
            case .disk: return disk
            case .procs: return procs
            case .zombies: return zombies
            case .pids: return pids
            case .files: return files
            case .inodes: return inodes
            case .memPressure: return memPressure
            case .ioPressure: return ioPressure
            case .dockerVolumes: return dockerVolumes
            case .dockerSpace: return dockerSpace
            case .networkMounts: return networkMounts
            case .collectorTimeouts: return collectorTimeouts
            case .sampleTime: return sampleTime
            case .nfsMounts: return nfsMounts
            case .nfsResets: return nfsResets
            case .kernelPanics: return kernelPanics
            }
        }
        set {
            switch metric {
            case .cpu: cpu = newValue
            case .mem: mem = newValue
            case .disk: disk = newValue
            case .procs: procs = newValue
            case .zombies: zombies = newValue
            case .pids: pids = newValue
            case .files: files = newValue
            case .inodes: inodes = newValue
            case .memPressure: memPressure = newValue
            case .ioPressure: ioPressure = newValue
            case .dockerVolumes: dockerVolumes = newValue
            case .dockerSpace: dockerSpace = newValue
            case .networkMounts: networkMounts = newValue
            case .collectorTimeouts: collectorTimeouts = newValue
            case .sampleTime: sampleTime = newValue
            case .nfsMounts: nfsMounts = newValue
            case .nfsResets: nfsResets = newValue
            case .kernelPanics: kernelPanics = newValue
            }
        }
    }

    func applied(to global: MetricThresholds) -> MetricThresholds {
        var t = global
        for m in ThresholdMetric.allCases {
            if let pair = self[m] { t[m] = pair }
        }
        // One host has one OS, so the one key sets both pressure pairs.
        if let p = memPressure { t.health.macMemPressure = p }
        return t
    }
}
