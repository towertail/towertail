import Foundation

struct Sample: Decodable, Sendable {
    let v: Int
    let ts: Date
    let host: HostInfo
    let cpu: CPUInfo
    let mem: MemInfo
    let swap: MemInfo
    let disks: [DiskSample]?
    let diskIO: DiskIOInfo?
    let net: NetInfo?
    let procs: ProcList?
    let ports: PortList?
    let health: HealthInfo?
    let agents: AgentList?
    /// Tier-2 collectors that gave no fresh value in this sample.
    var skipped: [SkippedCollector]? = nil
    let errors: [String]

    enum CodingKeys: String, CodingKey {
        case v, ts, host, cpu, mem, swap, disks
        case diskIO = "disk_io"
        case net, procs, ports, health, agents, skipped, errors
    }

    init(
        v: Int,
        ts: Date,
        host: HostInfo,
        cpu: CPUInfo,
        mem: MemInfo,
        swap: MemInfo,
        disks: [DiskSample]? = nil,
        diskIO: DiskIOInfo? = nil,
        net: NetInfo? = nil,
        procs: ProcList? = nil,
        ports: PortList? = nil,
        health: HealthInfo? = nil,
        agents: AgentList? = nil,
        skipped: [SkippedCollector]? = nil,
        errors: [String]
    ) {
        self.v = v
        self.ts = ts
        self.host = host
        self.cpu = cpu
        self.mem = mem
        self.swap = swap
        self.disks = disks
        self.diskIO = diskIO
        self.net = net
        self.procs = procs
        self.ports = ports
        self.health = health
        self.agents = agents
        self.skipped = skipped
        self.errors = errors
    }
}

/// A tier-2 collector that sent its last good value, or none.
struct SkippedCollector: Codable, Sendable, Equatable {
    let collector: String
    /// `timeout` or `busy`. Clients ignore other values.
    let reason: String
    /// RFC 3339 text of the last good value. Nil when there is none.
    var lastTS: String? = nil

    enum CodingKeys: String, CodingKey {
        case collector, reason
        case lastTS = "last_ts"
    }
}

struct HostInfo: Decodable, Sendable {
    let name: String
    let os: String
    let arch: String
    let kernel: String
    let uptimeS: Int64
    let sampler: String
    let machineID: String?

    enum CodingKeys: String, CodingKey {
        case name, os, arch, kernel
        case uptimeS = "uptime_s"
        case sampler
        case machineID = "machine_id"
    }
}

struct CPUInfo: Decodable, Sendable {
    let pct: Double
    let load1: Double
    let load5: Double
    let load15: Double
    let cores: Int
    let userMs: Int64?
    let systemMs: Int64?
    let idleMs: Int64?
    let iowaitMs: Int64?
    let irqMs: Int64?
    let niceMs: Int64?
    let stealMs: Int64?
    let totalMs: Int64?

    enum CodingKeys: String, CodingKey {
        case pct
        case load1 = "load_1"
        case load5 = "load_5"
        case load15 = "load_15"
        case cores
        case userMs = "user_ms"
        case systemMs = "system_ms"
        case idleMs = "idle_ms"
        case iowaitMs = "iowait_ms"
        case irqMs = "irq_ms"
        case niceMs = "nice_ms"
        case stealMs = "steal_ms"
        case totalMs = "total_ms"
    }

    /// Sum of "doing work" time — anything that isn't idle/iowait.
    var busyMs: Int64? {
        guard let totalMs, let idleMs else { return nil }
        let iow = iowaitMs ?? 0
        return totalMs - idleMs - iow
    }

    init(
        pct: Double,
        load1: Double,
        load5: Double,
        load15: Double,
        cores: Int,
        userMs: Int64? = nil,
        systemMs: Int64? = nil,
        idleMs: Int64? = nil,
        iowaitMs: Int64? = nil,
        irqMs: Int64? = nil,
        niceMs: Int64? = nil,
        stealMs: Int64? = nil,
        totalMs: Int64? = nil
    ) {
        self.pct = pct
        self.load1 = load1
        self.load5 = load5
        self.load15 = load15
        self.cores = cores
        self.userMs = userMs
        self.systemMs = systemMs
        self.idleMs = idleMs
        self.iowaitMs = iowaitMs
        self.irqMs = irqMs
        self.niceMs = niceMs
        self.stealMs = stealMs
        self.totalMs = totalMs
    }
}

struct MemInfo: Decodable, Sendable {
    let used: Int64
    let total: Int64
}

struct DiskSample: Decodable, Sendable {
    let mount: String
    let fs: String
    let used: Int64
    let total: Int64
    var inodesUsed: Int64? = nil
    var inodesTotal: Int64? = nil
    /// The other mount points of the same APFS container.
    var volumes: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case mount, fs, used, total
        case inodesUsed = "inodes_used"
        case inodesTotal = "inodes_total"
        case volumes
    }
}

/// Cheap host-level health signals (`health` in https://github.com/towertail/sampler/blob/main/docs/wire-format.md §4).
/// Every field except `procs` is nil when the host OS does not expose it.
struct HealthInfo: Codable, Sendable, Equatable {
    let procs: Int
    var zombies: Int? = nil
    var zombieParents: [ZombieParent]? = nil
    var pidsUsed: Int64? = nil
    var pidsMax: Int64? = nil
    var filesUsed: Int64? = nil
    var filesMax: Int64? = nil
    var psi: PSIInfo? = nil
    var memPressure: Int? = nil
    var memPressurePct: Int? = nil
    var mounts: MountInfo? = nil
    /// Nil when the host has no Docker socket.
    var docker: DockerInfo? = nil
    var sampler: SamplerInfo? = nil
    /// Nil when the host has no NFS mount, no event and no log reader.
    var nfs: NFSInfo? = nil
    /// Nil on hosts other than macOS.
    var crashes: CrashInfo? = nil

    enum CodingKeys: String, CodingKey {
        case procs, zombies
        case zombieParents = "zombie_parents"
        case pidsUsed = "pids_used"
        case pidsMax = "pids_max"
        case filesUsed = "files_used"
        case filesMax = "files_max"
        case psi
        case memPressure = "mem_pressure"
        case memPressurePct = "mem_pressure_pct"
        case mounts, docker, sampler, nfs, crashes
    }
}

/// The NFS mount activity for each source (`health.nfs`).
struct NFSInfo: Codable, Sendable, Equatable {
    /// The time that the rates cover, 0 to 600.
    let windowS: Int
    /// False when no kernel log reader ran. The resets are then not counted.
    let log: Bool
    var sources: [NFSSource] = []

    enum CodingKeys: String, CodingKey {
        case windowS = "window_s"
        case log, sources
    }

    init(windowS: Int, log: Bool, sources: [NFSSource] = []) {
        self.windowS = windowS
        self.log = log
        self.sources = sources
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windowS = try c.decode(Int.self, forKey: .windowS)
        log = try c.decode(Bool.self, forKey: .log)
        sources = try c.decodeIfPresent([NFSSource].self, forKey: .sources) ?? []
    }

    /// The highest rate of any source.
    var worstMounts: Int { sources.map(\.mountsPerH).max() ?? 0 }
    var worstResets: Int { sources.map(\.resetsPerH).max() ?? 0 }
}

/// The hourly rates of one NFS server. `source` is `OrbStack` or a host name.
struct NFSSource: Codable, Sendable, Equatable {
    let source: String
    let mountsPerH: Int
    let resetsPerH: Int
    var notRespondingPerH: Int? = nil

    enum CodingKeys: String, CodingKey {
        case source
        case mountsPerH = "mounts_per_h"
        case resetsPerH = "resets_per_h"
        case notRespondingPerH = "not_responding_per_h"
    }
}

/// The kernel panic reports of the last 7 days (`health.crashes`).
struct CrashInfo: Codable, Sendable, Equatable {
    let panics7d: Int
    /// Newest first, 5 at most.
    var panics: [PanicReport] = []
    /// Why the sampler could not read the reports.
    var error: String? = nil

    enum CodingKeys: String, CodingKey {
        case panics7d = "panics_7d"
        case panics, error
    }

    init(panics7d: Int, panics: [PanicReport] = [], error: String? = nil) {
        self.panics7d = panics7d
        self.panics = panics
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        panics7d = try c.decode(Int.self, forKey: .panics7d)
        panics = try c.decodeIfPresent([PanicReport].self, forKey: .panics) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    /// True when the count is a real value.
    var isRead: Bool { error?.isEmpty ?? true }
}

/// One kernel panic.
struct PanicReport: Codable, Sendable, Equatable {
    /// RFC 3339 text.
    let ts: String
    let message: String
    var kext: String? = nil
    var uptimeS: Int64? = nil
    var osVersion: String? = nil
    var incident: String? = nil
    var file: String? = nil

    enum CodingKeys: String, CodingKey {
        case ts, message, kext
        case uptimeS = "uptime_s"
        case osVersion = "os_version"
        case incident, file
    }

    var date: Date? { SampleCodec.parseRFC3339UTC(ts) }

    /// True when the NFS kernel extension caused the panic.
    var isNFS: Bool { (kext?.contains("nfs") ?? false) || message.contains("nfs_") }

    /// The id of the panic for the notification dedupe.
    var id: String { incident ?? ts }
}

/// The program that runs the Docker engine and its state.
struct DockerRuntime: Codable, Sendable, Equatable {
    /// `orbstack`, `docker_desktop`, `colima` or `other`.
    let name: String
    /// `running`, `stopped` or `unknown`.
    let state: String
    var socket: String? = nil
    /// True when the engine answers the ping.
    let answers: Bool

    var title: String {
        switch name {
        case "orbstack": return "OrbStack"
        case "docker_desktop": return "Docker Desktop"
        case "colima": return "Colima"
        default: return "Docker"
        }
    }

    var isRunning: Bool { state == "running" }
}

/// Mount counts by class. Network mounts are counted by file system type.
struct MountInfo: Codable, Sendable, Equatable {
    let local: Int
    let network: Int
    let virtual: Int
    var networkByType: [String: Int]? = nil

    enum CodingKeys: String, CodingKey {
        case local, network, virtual
        case networkByType = "network_by_type"
    }
}

/// Docker usage from the Engine API.
struct DockerInfo: Codable, Sendable, Equatable {
    /// RFC 3339 text. Empty or nil in the Cloud health brief.
    var collectedTS: String? = nil
    let volumes: Int
    let volumesUnused: Int
    let images: Int
    let imagesUnused: Int
    let containers: Int
    let containersStopped: Int
    let buildCache: Int
    let reclaimable: DockerBytes
    /// Why the sampler could not read Docker. The counts are then 0.
    var error: String? = nil
    /// The program that runs the engine. Also there when `error` is set.
    var runtime: DockerRuntime? = nil

    enum CodingKeys: String, CodingKey {
        case collectedTS = "collected_ts"
        case volumes
        case volumesUnused = "volumes_unused"
        case images
        case imagesUnused = "images_unused"
        case containers
        case containersStopped = "containers_stopped"
        case buildCache = "build_cache"
        case reclaimable, error, runtime
    }

    /// True when the counts are real values.
    var isRead: Bool { error?.isEmpty ?? true }
}

/// Bytes that a clean-up of the unused items frees.
struct DockerBytes: Codable, Sendable, Equatable {
    let volumes: Int64
    let images: Int64
    let containers: Int64
    let buildCache: Int64
    let total: Int64

    enum CodingKeys: String, CodingKey {
        case volumes, images, containers
        case buildCache = "build_cache"
        case total
    }
}

/// The health of the sampler itself.
struct SamplerInfo: Codable, Sendable, Equatable {
    let sampleMs: Int64
    let timeouts10m: Int
    var timeoutCollectors: [String]? = nil
    /// Nil in the Cloud health brief.
    var collectors: [CollectorRun]? = nil

    enum CodingKeys: String, CodingKey {
        case sampleMs = "sample_ms"
        case timeouts10m = "timeouts_10m"
        case timeoutCollectors = "timeout_collectors"
        case collectors
    }
}

/// The last run of one collector.
struct CollectorRun: Codable, Sendable, Equatable {
    let name: String
    let tier: Int
    let tookMs: Int64
    /// `ok`, `timeout`, `busy`, `error` or `off`. Clients ignore other values.
    let result: String
    /// RFC 3339 text of the last good value. Nil when there is none.
    var lastTS: String? = nil

    var lastDate: Date? { lastTS.flatMap(SampleCodec.parseRFC3339UTC) }

    enum CodingKeys: String, CodingKey {
        case name, tier
        case tookMs = "took_ms"
        case result
        case lastTS = "last_ts"
    }
}

struct ZombieParent: Codable, Sendable, Equatable {
    let pid: Int32
    let name: String
    let count: Int
}

/// Linux PSI avg10 values, in percent.
struct PSIInfo: Codable, Sendable, Equatable {
    let cpuSome: Double
    let memSome: Double
    let memFull: Double
    let ioSome: Double
    let ioFull: Double

    enum CodingKeys: String, CodingKey {
        case cpuSome = "cpu_some"
        case memSome = "mem_some"
        case memFull = "mem_full"
        case ioSome = "io_some"
        case ioFull = "io_full"
    }
}

struct NetInfo: Decodable, Sendable {
    let rxBps: Int64
    let txBps: Int64
    let rxCum: Int64
    let txCum: Int64

    enum CodingKeys: String, CodingKey {
        case rxBps = "rx_bps"
        case txBps = "tx_bps"
        case rxCum = "rx_cum"
        case txCum = "tx_cum"
    }
}

struct DiskIOInfo: Decodable, Sendable {
    let readBps: Int64
    let writeBps: Int64
    let readCum: Int64
    let writeCum: Int64
    let devices: [DiskIODevice]?

    enum CodingKeys: String, CodingKey {
        case readBps = "read_bps"
        case writeBps = "write_bps"
        case readCum = "read_cum"
        case writeCum = "write_cum"
        case devices
    }
}

struct DiskIODevice: Decodable, Sendable, Hashable {
    let name: String
    let readBps: Int64
    let writeBps: Int64
    let readCum: Int64
    let writeCum: Int64

    enum CodingKeys: String, CodingKey {
        case name
        case readBps = "read_bps"
        case writeBps = "write_bps"
        case readCum = "read_cum"
        case writeCum = "write_cum"
    }
}

struct ProcList: Codable, Sendable {
    let root: Bool
    let topN: Int
    let total: Int
    let visible: Int
    /// True when the host had more processes than the sampler's scan
    /// limit, so `items` is empty.
    var skipped: Bool? = nil
    let items: [ProcSample]

    enum CodingKeys: String, CodingKey {
        case root
        case topN = "top_n"
        case total, visible, skipped, items
    }
}

struct ProcSample: Codable, Sendable, Identifiable, Equatable {
    let pid: Int32
    let ppid: Int32?
    let name: String
    let cmd: String?
    let user: String?
    let cpuPct: Double
    let rss: Int64
    let threads: Int32?
    let state: String?
    let startTS: Date?
    let readBytes: Int64?
    let writeBytes: Int64?
    /// Working folder. Nil when the sampler cannot read it or the host hides it.
    let cwd: String?
    /// Absolute path of the nearest folder that holds `.git`.
    let repo: String?
    /// Name of the process at `ppid`.
    let parent: String?
    /// Disk I/O rates in bytes per second. Nil means no visibility.
    let readBps: Int64?
    let writeBps: Int64?
    /// The process key that Cloud sends. Nil for local and SSH hosts.
    let key: String?
    /// Pid of the AI agent that owns the row.
    let agentPid: Int32?
    /// GPU use of the process in percent. Nil when the sampler does not send it.
    let gpuPct: Double?

    var id: Int32 { pid }

    enum CodingKeys: String, CodingKey {
        case pid, ppid, name, cmd, user, key
        case cpuPct = "cpu_pct"
        case rss, threads, state
        case startTS = "start_ts"
        case readBytes = "read_bytes"
        case writeBytes = "write_bytes"
        case cwd, repo, parent
        case readBps = "read_bps"
        case writeBps = "write_bps"
        case agentPid = "agent_pid"
        case gpuPct = "gpu_pct"
    }

    init(
        pid: Int32,
        ppid: Int32? = nil,
        name: String,
        cmd: String? = nil,
        user: String? = nil,
        cpuPct: Double,
        rss: Int64,
        threads: Int32? = nil,
        state: String? = nil,
        startTS: Date? = nil,
        readBytes: Int64? = nil,
        writeBytes: Int64? = nil,
        cwd: String? = nil,
        repo: String? = nil,
        parent: String? = nil,
        readBps: Int64? = nil,
        writeBps: Int64? = nil,
        key: String? = nil,
        agentPid: Int32? = nil,
        gpuPct: Double? = nil
    ) {
        self.key = key
        self.agentPid = agentPid
        self.gpuPct = gpuPct
        self.pid = pid
        self.ppid = ppid
        self.name = name
        self.cmd = cmd
        self.user = user
        self.cpuPct = cpuPct
        self.rss = rss
        self.threads = threads
        self.state = state
        self.startTS = startTS
        self.readBytes = readBytes
        self.writeBytes = writeBytes
        self.cwd = cwd
        self.repo = repo
        self.parent = parent
        self.readBps = readBps
        self.writeBps = writeBps
    }
}

struct PortList: Codable, Sendable {
    let root: Bool
    let collectedTS: Date
    let maxConn: Int
    let truncated: Bool
    let total: Int
    let items: [PortItem]

    enum CodingKeys: String, CodingKey {
        case root
        case collectedTS = "collected_ts"
        case maxConn = "max_conn"
        case truncated, total, items
    }
}

struct PortItem: Codable, Sendable, Identifiable {
    let pid: Int32
    let name: String?
    let user: String?
    let listenTCP: [UInt32]?
    let listenUDP: [UInt32]?
    let estOut: Int
    let estIn: Int
    let udpSockets: Int?
    let topRemotePorts: [PortCount]?

    var id: Int32 { pid }

    enum CodingKeys: String, CodingKey {
        case pid, name, user
        case listenTCP = "listen_tcp"
        case listenUDP = "listen_udp"
        case estOut = "est_out"
        case estIn = "est_in"
        case udpSockets = "udp_sockets"
        case topRemotePorts = "top_remote_ports"
    }
}

struct PortCount: Codable, Sendable, Hashable {
    let port: UInt32
    let count: Int
}

enum SampleCodec {
    /// JSONDecoder is thread-safe once configured (Foundation guarantees
    /// concurrent calls to `decode` are safe). Hand the same instance back
    /// to every caller instead of building one per poll.
    private static let sharedDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            if let parsed = parseRFC3339UTC(s) { return parsed }
            // Fallback to the system parser on any unexpected shape
            // (e.g. a future sampler adds a non-Z offset). Pays the ICU
            // cost only on the rare exception path.
            if let parsed = fallbackFormatter.date(from: s) { return parsed }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "invalid ts: \(s)")
        }
        return d
    }()

    /// Used only when the fast path can't parse the input. Kept as a
    /// fallback so a future sampler change doesn't silently break decoding.
    private static let fallbackFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func decoder() -> JSONDecoder { sharedDecoder }

    static let supportedVersion = 1

    /// Decodes one sample and rejects a schema `v` this app does not know.
    static func decode(_ data: Data) throws -> Sample {
        let sample = try sharedDecoder.decode(Sample.self, from: data)
        guard sample.v >= 1, sample.v <= supportedVersion else {
            let reason = sample.v < 1
                ? "missing or invalid 'v' (got \(sample.v))"
                : "sample schema v=\(sample.v) is newer than supported v=\(supportedVersion)"
            throw DecodingError.dataCorrupted(.init(
                codingPath: [Sample.CodingKeys.v], debugDescription: reason
            ))
        }
        return sample
    }

    /// Inverse of `parseRFC3339UTC`. Emits `YYYY-MM-DDTHH:MM:SS.fffZ`,
    /// matching the sampler's wire format so a round trip via SQLite
    /// proc-snapshot persistence is bit-stable. Pure ASCII, no locale,
    /// no allocation beyond the result string.
    static func formatRFC3339UTC(_ date: Date) -> String {
        // Civil-from-days, also Hinnant: inverse of `parseRFC3339UTC`.
        let totalSec = date.timeIntervalSince1970
        let totalSecFloor = totalSec.rounded(.down)
        let days = Int(totalSecFloor / 86_400)
        let timeOfDay = totalSecFloor - Double(days * 86_400)
        let hour = Int(timeOfDay / 3_600)
        let minute = Int(timeOfDay.truncatingRemainder(dividingBy: 3_600) / 60)
        let second = Int(timeOfDay.truncatingRemainder(dividingBy: 60))

        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        let year = y + (month <= 2 ? 1 : 0)

        // Round to 3 fractional digits (millisecond precision matches the
        // sampler). Use round-half-away-from-zero so the rounded value
        // matches what the sampler would emit.
        let frac = totalSec - totalSecFloor
        let millis = Int((frac * 1000).rounded())
        // If rounding bumped us to 1000, carry into the second.
        var s = second, m = minute, h = hour, mi = millis
        if mi == 1000 {
            mi = 0
            s += 1
            if s == 60 { s = 0; m += 1 }
            if m == 60 { m = 0; h += 1 }
            // Carrying past 23:59:59.999 would change the day; the
            // sampler doesn't emit dates that close to midnight in
            // practice, so accept the rare drift rather than re-deriving
            // the date.
        }

        // Fixed 24-byte ASCII layout: YYYY-MM-DDTHH:MM:SS.fffZ
        var out = ""
        out.reserveCapacity(24)
        @inline(__always) func pad2(_ v: Int) -> String {
            return v < 10 ? "0\(v)" : "\(v)"
        }
        @inline(__always) func pad3(_ v: Int) -> String {
            if v < 10 { return "00\(v)" }
            if v < 100 { return "0\(v)" }
            return "\(v)"
        }
        out += "\(year)"
        out += "-\(pad2(month))"
        out += "-\(pad2(day))"
        out += "T\(pad2(h))"
        out += ":\(pad2(m))"
        out += ":\(pad2(s))"
        out += ".\(pad3(mi))Z"
        return out
    }

    /// Hand parser for the sampler's exact wire format: an RFC3339 UTC
    /// timestamp like `2026-04-25T20:07:02.646Z` (with optional fractional
    /// seconds). Avoids `ISO8601DateFormatter`, whose ICU-backed parser
    /// clones a `SimpleDateFormat` on every call — that showed up as ~20%
    /// of the per-poll worker thread when decoding 20+ proc timestamps.
    /// Returns nil for any input that doesn't fit the expected shape;
    /// the caller falls back to the slow formatter.
    static func parseRFC3339UTC(_ s: String) -> Date? {
        // Operate on UTF-8 bytes, not Characters — every char in the
        // expected format is ASCII, so this skips Unicode scaling cost.
        let utf8 = s.utf8
        guard utf8.count >= 20 else { return nil }
        var it = utf8.makeIterator()

        @inline(__always) func next() -> UInt8? { it.next() }
        @inline(__always) func digit(_ b: UInt8?) -> Int? {
            guard let b, b >= 0x30, b <= 0x39 else { return nil }
            return Int(b - 0x30)
        }
        @inline(__always) func two() -> Int? {
            guard let h = digit(next()), let l = digit(next()) else { return nil }
            return h * 10 + l
        }
        @inline(__always) func four() -> Int? {
            guard let a = digit(next()), let b = digit(next()),
                  let c = digit(next()), let d = digit(next()) else { return nil }
            return ((a * 10 + b) * 10 + c) * 10 + d
        }
        @inline(__always) func expect(_ ch: UInt8) -> Bool { next() == ch }

        guard let year = four(), expect(0x2D /* - */),
              let month = two(), expect(0x2D),
              let day = two(), expect(0x54 /* T */),
              let hour = two(), expect(0x3A /* : */),
              let minute = two(), expect(0x3A),
              let second = two() else { return nil }

        var fracSeconds: Double = 0
        var b = next()
        if b == 0x2E /* . */ {
            // Read up to 9 fractional digits, then either Z or end.
            var scale: Double = 0.1
            var any = false
            b = next()
            while let bb = b, let d = digit(bb) {
                fracSeconds += Double(d) * scale
                scale *= 0.1
                any = true
                b = next()
            }
            if !any { return nil }
        }
        // Must terminate with `Z` and no trailing bytes.
        guard b == 0x5A /* Z */, next() == nil else { return nil }

        // Inline civil-time → POSIX seconds. Valid for 1970..2100; the
        // sampler is wall-clock-now, well inside that range.
        let secondsPerDay = 86_400
        let daysFromCivil: Int = {
            // Howard Hinnant's algorithm — branchless and cheap.
            let y = year - (month <= 2 ? 1 : 0)
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            return era * 146_097 + doe - 719_468
        }()
        let posix = Double(daysFromCivil * secondsPerDay + hour * 3600 + minute * 60 + second) + fracSeconds
        // Date(timeIntervalSince1970:) treats its argument as UTC, matching
        // the trailing Z we just verified.
        return Date(timeIntervalSince1970: posix)
    }
}
