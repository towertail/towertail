import Foundation
import SwiftUI

enum ServerConnState: Equatable, Sendable {
    case unknown
    case online
    case warn
    case critical
    case offline(reason: String)
    /// Polling is deliberately paused on the Mac side — we don't know if
    /// the host is up or down because we haven't tried. Distinct from
    /// `.offline` so the UI doesn't flag a server as DOWN when really
    /// our Mac is asleep or the local Wi‑Fi dropped.
    case suspended(reason: String)

    var isOffline: Bool {
        if case .offline = self { return true }
        return false
    }

    var isSuspended: Bool {
        if case .suspended = self { return true }
        return false
    }
}

/// Where the data of a host comes from.
enum LiveSource: Sendable {
    /// The app polls the host (or reads full samples).
    case poll
    /// Cloud sends data while a view lease is open, and reachability events.
    case cloud
}

@Observable
@MainActor
final class ServerViewModel: Identifiable {
    let id: UUID
    var hostname: String
    var dnsName: String
    var osArch: String
    var kind: NodeKind
    var state: ServerConnState
    /// `.cloud` turns the no-data watchdog off: no data comes while the
    /// popover is hidden.
    var liveSource: LiveSource = .poll
    var lastSeen: Date?
    /// True after the first successful sample has ever been ingested for
    /// this host. Drives the menu-bar escalation: a known-good host that
    /// is now offline is "critical" (red icon), whereas a brand-new host
    /// that has never connected stays just plain offline. Seeded from
    /// `Node.lastSuccessfulConnect` on startup so a relaunch keeps the
    /// memory.
    var everConnected: Bool = false
    /// Local clock at the last ingest. The host clock can be wrong, so the
    /// stale check does not use `sample.ts`.
    @ObservationIgnored private(set) var lastIngestAt: Date?
    /// Start of the stale check when there is no newer ingest: VM creation
    /// and each `clearSuspended()`, so a wake from sleep does not flag hosts.
    @ObservationIgnored private(set) var staleBaseline = Date()
    /// Set when the watchdog finds no sample for longer than the limit.
    private(set) var noDataSince: Date?
    /// Reason of the last `markOffline`, for the no-data notification.
    private(set) var lastError: String?

    var cpu: MetricSeries
    var mem: MetricSeries
    var disk: MetricSeries
    var net: MetricSeries
    /// Per-sample rx/tx in MB/s so hover can reconstruct the historical rate.
    var netRx: MetricSeries
    var netTx: MetricSeries
    /// Per-mount capacity history. `disk` (above) is the max across
    /// mounts — kept as a denormalized cache so existing call sites
    /// don't churn. `disksPerMount.max` is the same data.
    var disksPerMount: DiskSeries
    /// Per-device disk I/O rate (MB/s) history.
    var diskIO: DiskIOSeries

    var netRxMBps: Double = 0
    var netTxMBps: Double = 0

    /// Raw `host.os` of the last sample ("darwin", "linux", "windows").
    var hostOS: String = ""
    /// Mounts of the last sample that had disks.
    var latestDisks: [DiskSample] = []

    /// Sampler version+sha string reported in the most recent sample's
    /// `host.sampler` field. Empty until the first successful sample
    /// arrives. Surfaced in the Servers table so users can see which
    /// hosts are on the current binary and which still need an update.
    var samplerVersion: String = ""

    var procs: ProcSeries
    var agents: AgentSeries
    /// True when a sample or detail frame had an `agents` block.
    var agentsAvailable: Bool = false
    /// True when at least one ingested sample included a procs payload —
    /// lets the UI show a clear "process collection disabled" state for
    /// samplers invoked with `--no-proc` rather than a flicker of empty.
    var procsAvailable: Bool = false
    /// Latest-known root status of the sampler binary on the remote host.
    /// Drives the "root" vs "user scope" badge in the process table.
    var procsRoot: Bool = false
    /// Set to true the first time `ServerStore.ensureProcsHydrated` is
    /// asked to load this host's proc history from SQLite. Used to
    /// debounce repeated hydration kickoffs when the user opens and
    /// closes the full view multiple times in a session.
    @ObservationIgnored
    var procsHydrationStarted: Bool = false

    /// Latest-known per-process ports snapshot. Refreshed every
    /// `--ports-interval` (default 10s) on the sampler side and re-emitted
    /// unchanged in between, so the value here changes infrequently.
    /// Snapshot-only (not time-windowed) — the table just shows the
    /// freshest known state with `collected_ts` rendered as staleness.
    var ports: PortList?
    /// True when at least one sample carried a `ports` payload. Used to
    /// drive the "ports collection disabled" state separately from procs
    /// since `--no-ports` and `--no-proc` are independent flags.
    var portsAvailable: Bool = false

    var hoverDate: Date?

    /// Processes over the long-running rule, sorted by CPU.
    private(set) var longProcs: [LongProc] = []
    @ObservationIgnored private var longProcTracker = LongProcTracker()
    /// Effective rule for this host: `node.customLongProc ?? settings.longProc`.
    private(set) var longProcRule: LongProcRule = .defaults
    /// Lowercased `rule.ignore ∪ node.ignoredProcs`.
    private(set) var ignoredProcs: Set<String> = []

    /// AI sessions over a limit of the rule. Local and SSH hosts only: a cloud host gets `over` from the server.
    private(set) var agentOffenders: [AgentOffender] = []
    @ObservationIgnored private var agentTracker = AgentOffenderTracker()
    @ObservationIgnored private var agentTraces: [String: AgentDetail] = [:]
    private(set) var aiRule: AISessionRule = .defaults

    /// Latest host health, re-evaluated on every ingest.
    var health: HealthStatus = .empty
    /// Last health data of a Cloud host. A summary has it only when it
    /// changed, so the app keeps the last value.
    @ObservationIgnored private var healthInfo: HealthInfo?
    @ObservationIgnored private var healthInodes: Double?
    /// Worst-check score of the latest data, re-evaluated on every ingest.
    private(set) var healthScore = HealthScore(parts: [])
    var healthScoreSeries: MetricSeries
    /// The highest NFS mounts and resets each hour of any source, per sample.
    /// The reset series has points only while the kernel log is read.
    var nfsMounts: MetricSeries
    var nfsResets: MetricSeries
    /// The open NFS alerts of a local or SSH host, worst first. A Cloud host
    /// gets its NFS alerts from `cloudAlerts`.
    private(set) var nfsAlerts: [NFSAlertTracker.Open] = []
    @ObservationIgnored private var nfsTracker = NFSAlertTracker()
    @ObservationIgnored private var nfsChanges: [NFSAlertTracker.Change] = []
    /// The last Docker counts that the sampler read. The counts are 0 while
    /// the engine is stopped, so the card shows these.
    private(set) var lastReadDocker: DockerInfo?
    /// Load average over 1 min, per sample.
    var load: MetricSeries
    /// Kernel and uptime of the host, from the last sample or the facts.
    private(set) var kernel: String?
    private(set) var uptimeS: Int64?
    @ObservationIgnored private var scoreInput = ScoreInput()
    /// Process count per sample, raw (not a fraction).
    var procCount: MetricSeries
    /// Process count when the latest sample skipped the per-process scan
    /// (`procs.skipped`); nil when the scan ran.
    var procsSkippedTotal: Int?
    /// Logical core count of the host. Nil when unknown.
    private(set) var cpuCores: Int?
    /// Used memory in bytes, from the latest sample or summary.
    private(set) var memUsedBytes: Int64?
    private(set) var memTotalBytes: Int64?

    var thresholds: MetricThresholds
    var alertRules: AlertRules
    /// True when the node overrides memory pressure. With an old sampler
    /// (no pressure number), only the kernel critical level then alerts.
    var memPressureOverridden = false
    /// Signals that do not notify or tint the menu-bar icon.
    private(set) var mutedSignals: MutedSignals = .empty
    /// Worst sustained alert level across metrics. Drives the menu-bar icon;
    /// the card uses the raw `state`.
    private(set) var alertLevel: ThresholdTint = .nominal
    /// True for a Cloud host that has no rules of the cloud yet. It then
    /// shows no tint from the local rules.
    var awaitsCloudRules = false {
        didSet {
            guard awaitsCloudRules != oldValue else { return }
            windows.removeAll()
            updateAlertLevel()
            switch state {
            case .online, .warn, .critical: state = computeState()
            case .unknown, .offline, .suspended: break
            }
        }
    }
    /// The open cloud alerts of a Cloud host. Nil: the app checks the live
    /// data itself (local and SSH-only hosts).
    private(set) var cloudAlerts: [CloudAlert]?
    /// The worst tint of the open cloud alerts that are not acked or snoozed.
    /// Nil while `cloudAlerts` is nil. The state and the icon follow it.
    private(set) var cloudTint: ThresholdTint?
    /// True when the host shows memory pressure (PSI, the macOS pressure
    /// number or level, or fast swap growth). Nil when the sample has no signal for it.
    private(set) var memPressured: Bool?

    private var prevCPUTotalMs: Int64?
    private var prevCPUBusyMs: Int64?
    private var prevNetRxCum: Int64?
    private var prevNetTxCum: Int64?
    private var prevNetTS: Date?

    @ObservationIgnored private var prevSwap: (used: Int64, t: Date)?

    /// Per-metric sustain history. In memory only, so a relaunch does not
    /// fire on old spikes.
    @ObservationIgnored private var windows: [Metric: SustainWindow] = [:]

    /// Swap growth (bytes/s) that counts as memory pressure when the host
    /// reports no PSI or macOS pressure level.
    static let swapGrowthPressureBps: Double = 1_048_576
    static let psiMemFullPressure = 5.0
    static let psiMemSomePressure = 20.0

    init(
        id: UUID = UUID(),
        hostname: String,
        dnsName: String,
        osArch: String,
        kind: NodeKind = .local,
        state: ServerConnState = .unknown,
        thresholds: MetricThresholds = .defaults,
        alertRules: AlertRules = .defaults
    ) {
        self.id = id
        self.hostname = hostname
        self.dnsName = dnsName
        self.osArch = osArch
        self.kind = kind
        self.state = state
        self.thresholds = thresholds
        self.alertRules = alertRules
        self.cpu = MetricSeries()
        self.mem = MetricSeries()
        self.disk = MetricSeries()
        self.net = MetricSeries()
        self.netRx = MetricSeries()
        self.netTx = MetricSeries()
        self.disksPerMount = DiskSeries()
        self.diskIO = DiskIOSeries()
        self.procs = ProcSeries()
        self.agents = AgentSeries()
        self.procCount = MetricSeries()
        self.healthScoreSeries = MetricSeries()
        self.nfsMounts = MetricSeries()
        self.nfsResets = MetricSeries()
        self.load = MetricSeries()
    }

    /// The last data that the health score uses.
    private struct ScoreInput {
        var info: HealthInfo?
        var disks: [DiskSample]?
        var inodeRatio: Double?
        var cpu: Double?
        var mem: Double?
        var disk: Double?
    }

    @discardableResult
    func ingest(_ s: Sample, now: Date = Date()) -> HistoryPoint {
        lastSeen = s.ts
        lastIngestAt = now
        noDataSince = nil
        lastError = nil
        everConnected = true
        // Pick up the OS/arch the sampler reported. Without this, remote
        // hosts stay stuck on their placeholder "—" because osArch is
        // only set at VM creation time.
        applyFacts(os: s.host.os, arch: s.host.arch, sampler: s.host.sampler)
        kernel = s.host.kernel.isEmpty ? nil : s.host.kernel
        uptimeS = s.host.uptimeS
        let cpuFrac = computeCPUFraction(from: s.cpu)
        let cpuV = min(max(cpuFrac, 0), 1)
        cpu.append(MetricPoint(t: s.ts, v: cpuV))
        load.append(MetricPoint(t: s.ts, v: s.cpu.load1))
        cpuCores = s.cpu.cores > 0 ? s.cpu.cores : nil
        memUsedBytes = s.mem.used
        if s.mem.total > 0 { memTotalBytes = s.mem.total }

        let memFrac = s.mem.total > 0 ? Double(s.mem.used) / Double(s.mem.total) : 0
        let memV = min(max(memFrac, 0), 1)
        mem.append(MetricPoint(t: s.ts, v: memV))

        if let disks = s.disks, !disks.isEmpty {
            latestDisks = disks
            disksPerMount.append(disks, at: s.ts)
        }
        // The scalar "worst mount" stream — fed by the DiskSeries.max
        // series so the denormalized `disk` matches the per-mount data
        // exactly (no rounding drift). Fall back to the previous reduce
        // when there are no mounts in this sample so the hydrate path
        // and samples without `disks` still produce a point.
        let diskV: Double = {
            if let latest = disksPerMount.max.latest, latest.t == s.ts {
                return latest.v
            }
            guard let disks = s.disks, !disks.isEmpty else { return 0 }
            return disks.reduce(0.0) { acc, d in
                let f = d.total > 0 ? Double(d.used) / Double(d.total) : 0
                return Swift.max(acc, f)
            }
        }()
        disk.append(MetricPoint(t: s.ts, v: min(max(diskV, 0), 1)))

        if let io = s.diskIO {
            diskIO.append(
                at: s.ts,
                totalReadBps: io.readBps,
                totalWriteBps: io.writeBps,
                devices: io.devices
            )
        }

        var netV: Double? = nil
        var rxV: Double? = nil
        var txV: Double? = nil
        if let n = s.net {
            let (rxBps, txBps) = computeNetRates(rxCum: n.rxCum, txCum: n.txCum, ts: s.ts, fallbackRx: n.rxBps, fallbackTx: n.txBps)
            netRxMBps = Double(rxBps) / 1_048_576.0
            netTxMBps = Double(txBps) / 1_048_576.0
            let normalized = min(1.0, (netRxMBps + netTxMBps) / 100.0)
            netV = normalized
            rxV = netRxMBps
            txV = netTxMBps
            net.append(MetricPoint(t: s.ts, v: normalized))
            netRx.append(MetricPoint(t: s.ts, v: netRxMBps))
            netTx.append(MetricPoint(t: s.ts, v: netTxMBps))
        }

        if let ps = s.procs { applyProcs(ps, at: s.ts) }
        if let a = s.agents { applyAgents(a, at: s.ts) }

        health = HealthStatus(
            info: s.health, disks: s.disks, thresholds: thresholds, longProcs: longProcs, now: s.ts,
            kernelCriticalOnly: memPressureOverridden
        )
        scoreInput = ScoreInput(
            info: s.health, disks: s.disks, inodeRatio: nil,
            cpu: cpuV, mem: memV, disk: min(max(diskV, 0), 1)
        )
        let score = refreshScore(at: s.ts)
        appendNFS(s.health?.nfs, at: s.ts)
        recordNFSAlerts(s.health?.nfs, at: s.ts)
        if let d = s.health?.docker, d.isRead { lastReadDocker = d }
        let procsV = (s.health?.procs ?? s.procs?.total).map(Double.init)
        if let procsV {
            procCount.append(MetricPoint(t: s.ts, v: procsV))
        }

        if let pl = s.ports {
            ports = pl
            portsAvailable = true
        }

        memPressured = memoryPressure(s)
        refreshState(at: s.ts, cpu: cpuV, mem: memV, disk: diskV)
        return HistoryPoint(
            t: s.ts,
            cpu: cpuV, mem: memV, disk: diskV, net: netV,
            rxMBps: rxV,
            txMBps: txV,
            procs: procsV,
            score: score,
            load: s.cpu.load1,
            nfsMounts: s.health?.nfs.map { Double($0.worstMounts) },
            nfsResets: s.health?.nfs.flatMap { $0.log ? Double($0.worstResets) : nil }
        )
    }

    /// Takes a summary of a leased host. It has no history rows: Cloud
    /// hosts keep no local history.
    func ingest(summary s: LiveSummary, now: Date = Date()) {
        lastSeen = s.ts
        lastIngestAt = now
        noDataSince = nil
        lastError = nil
        everConnected = true
        if let f = s.host { applyFacts(f) }
        let cpuV = min(max(s.cpu / 100, 0), 1)
        let memV = min(max(s.mem, 0), 1)
        let diskV = min(max(s.disk, 0), 1)
        cpu.append(MetricPoint(t: s.ts, v: cpuV))
        mem.append(MetricPoint(t: s.ts, v: memV))
        disk.append(MetricPoint(t: s.ts, v: diskV))
        load.append(MetricPoint(t: s.ts, v: s.load))
        scoreInput.cpu = cpuV
        scoreInput.mem = memV
        scoreInput.disk = diskV
        memUsedBytes = memTotalBytes.map { Int64((Double($0) * memV).rounded()) }

        netRxMBps = Double(max(s.rx, 0)) / 1_048_576.0
        netTxMBps = Double(max(s.tx, 0)) / 1_048_576.0
        net.append(MetricPoint(t: s.ts, v: min(1.0, (netRxMBps + netTxMBps) / 100.0)))
        netRx.append(MetricPoint(t: s.ts, v: netRxMBps))
        netTx.append(MetricPoint(t: s.ts, v: netTxMBps))

        if let n = s.procs {
            procCount.append(MetricPoint(t: s.ts, v: Double(n)))
        }
        if let h = s.health {
            healthInfo = h.info
            healthInodes = h.inodes
            appendNFS(h.info.nfs, at: s.ts)
            if let d = h.info.docker, d.isRead { lastReadDocker = d }
        }
        rebuildHealth(now: s.ts)
        refreshScore(at: s.ts)
        memPressured = healthPressure(healthInfo)
        liveSource = .cloud
        refreshState(at: s.ts, cpu: cpuV, mem: memV, disk: diskV)
    }

    func applyFacts(_ f: HostFacts) {
        applyFacts(os: f.os, arch: f.arch, sampler: f.sampler)
        cpuCores = f.cores > 0 ? f.cores : nil
        if f.memTotal > 0 { memTotalBytes = f.memTotal }
        if let k = f.kernel, !k.isEmpty { kernel = k }
        uptimeS = f.uptimeS
    }

    /// Takes the parts of one tab from a `detail` frame.
    func apply(detail d: LiveDetail, tab: DetailTab) {
        if let ps = d.procs { applyProcs(ps, at: d.ts) }
        if let a = d.agents { applyAgents(a, at: d.ts) }
        if let pl = d.ports {
            ports = pl
            portsAvailable = true
        }
        if let disks = d.disks, !disks.isEmpty {
            latestDisks = disks
            disksPerMount.append(disks, at: d.ts)
        }
        if let io = d.diskIO {
            diskIO.append(at: d.ts, totalReadBps: io.readBps, totalWriteBps: io.writeBps, devices: io.devices)
        }
        if let h = d.health {
            healthInfo = h
            if let docker = h.docker, docker.isRead { lastReadDocker = docker }
            memPressured = healthPressure(h)
        }
        if d.procs != nil || d.health != nil {
            rebuildHealth(now: d.ts)
            refreshScore(at: d.ts, append: false)
            updateAlertLevel()
        }
    }

    /// Leaves `.offline` when Cloud says that the host is back.
    func markReachable(at t: Date = Date()) {
        guard state.isOffline else { return }
        noDataSince = nil
        lastError = nil
        staleBaseline = t
        let previous = state
        state = everConnected ? computeState() : .unknown
        updateAlertLevel()
        Logger.shared.info(
            "state: \(Self.stateLabel(previous)) → \(Self.stateLabel(state))",
            category: "thresholds",
            hostID: id, host: hostname
        )
    }

    private func applyFacts(os raw: String, arch: String, sampler: String) {
        // Without this, remote hosts stay on their placeholder osArch.
        let os = Self.prettyOSName(raw)
        if !os.isEmpty {
            osArch = arch.isEmpty ? os : "\(os) · \(arch)"
        }
        if !sampler.isEmpty {
            samplerVersion = sampler
        }
        if !raw.isEmpty, hostOS != raw { hostOS = raw }
    }

    private func applyProcs(_ ps: ProcList, at t: Date) {
        longProcs = longProcTracker.observe(
            ps.items, skipped: ps.skipped == true, at: t,
            rule: longProcRule, ignored: ignoredProcs
        )
        procsSkippedTotal = ps.skipped == true ? ps.total : nil
        if procsSkippedTotal == nil {
            procs.append(ProcSeries.Snapshot(t: t, items: ps.items))
        }
        procsAvailable = true
        procsRoot = ps.root
    }

    private func applyAgents(_ list: AgentList, at t: Date) {
        agents.append(AgentSeries.Snapshot(t: t, list: list))
        agentsAvailable = true
        guard liveSource != .cloud else { return }
        let found = agentTracker.observe(list, at: t, cores: cpuCores, memTotal: memTotalBytes, rule: aiRule)
        publishOffenders(found)
    }

    private func publishOffenders(_ found: [AgentOffender]) {
        agentTraces = agentTraces.filter { t in found.contains { $0.id == t.key } }
        agentOffenders = found.map { o in
            var o = o
            o.trace = agentTraces[o.id]
            return o
        }
    }

    /// Keeps the trace of an offender until the alert closes.
    func setTrace(_ detail: AgentDetail, for id: String) {
        guard let i = agentOffenders.firstIndex(where: { $0.id == id }) else { return }
        agentTraces[id] = detail
        agentOffenders[i].trace = detail
    }

    /// Pushes the global rule for AI sessions. Turning it off clears the offenders at once.
    func applyAISessionRule(_ rule: AISessionRule) {
        guard rule != aiRule else { return }
        aiRule = rule
        guard !rule.enabled else { return }
        agentTracker.reset()
        publishOffenders([])
    }

    private func appendNFS(_ n: NFSInfo?, at t: Date) {
        guard let n else { return }
        nfsMounts.append(MetricPoint(t: t, v: Double(n.worstMounts)))
        if n.log { nfsResets.append(MetricPoint(t: t, v: Double(n.worstResets))) }
    }

    /// Feeds the NFS block to the tracker. A Cloud host does not use it.
    private func recordNFSAlerts(_ n: NFSInfo?, at t: Date) {
        let changes = nfsTracker.record(n, limits: thresholds.health, muted: mutedSignals, tolerance: alertRules.tolerance, at: t)
        nfsChanges = Array((nfsChanges + changes).suffix(20))
        nfsAlerts = nfsTracker.open
    }

    /// The opens and escalations since the last call. The notifier reads them.
    func takeNFSChanges() -> [NFSAlertTracker.Change] {
        defer { nfsChanges = [] }
        return nfsChanges
    }

    /// Stops the tint and the notice of one source until `until`.
    func snoozeNFS(source: String, until: Date) {
        nfsTracker.snooze(source: source, until: until)
        nfsAlerts = nfsTracker.open
        updateAlertLevel()
    }

    private func rebuildHealth(now: Date) {
        health = HealthStatus(
            info: healthInfo, disks: nil, thresholds: thresholds, longProcs: longProcs, now: now,
            kernelCriticalOnly: memPressureOverridden, inodeRatio: healthInodes
        )
        scoreInput.info = healthInfo
        scoreInput.disks = nil
        scoreInput.inodeRatio = healthInodes
    }

    /// Sets `healthScore` from the last data. `append` adds a point to the
    /// score series. The new score is the return value.
    @discardableResult
    private func refreshScore(at t: Date, append: Bool = true) -> Double {
        let i = scoreInput
        healthScore = HealthScore(
            info: i.info, disks: i.disks, cpu: i.cpu, mem: i.mem, disk: i.disk,
            longProcs: longProcs, thresholds: thresholds, muted: mutedSignals,
            inodeRatio: i.inodeRatio, kernelCriticalOnly: memPressureOverridden
        )
        if append { healthScoreSeries.append(MetricPoint(t: t, v: healthScore.score)) }
        return healthScore.score
    }

    /// Records the tints and sets the connection state after an ingest.
    private func refreshState(at t: Date, cpu cpuV: Double, mem memV: Double, disk diskV: Double) {
        record(.cpu, tint(for: .cpu), at: t)
        record(.mem, tint(for: .mem), at: t)
        record(.disk, tint(for: .disk), at: t)
        record(.health, health.alertTint(muted: mutedSignals), at: t)
        updateAlertLevel()

        let previous = state
        state = computeState()
        guard previous != state else { return }
        var kv = [
            "cpu_pct": String(format: "%.0f", cpuV * 100),
            "mem_pct": String(format: "%.0f", memV * 100),
            "disk_pct": String(format: "%.0f", diskV * 100),
        ]
        if !health.reasons.isEmpty {
            kv["health"] = health.reasons.map(\.text).joined(separator: "; ")
        }
        Logger.shared.info(
            "state: \(Self.stateLabel(previous)) → \(Self.stateLabel(state))",
            category: "thresholds",
            hostID: id, host: hostname,
            kv: kv
        )
    }

    /// Replay persisted per-mount capacity rows. Driven by `ServerStore`
    /// at register time so the DISK tab's capacity chart shows a full
    /// 2h window on launch instead of starting empty.
    func hydrateDiskCapacity(from rows: [HistoryStore.DiskCapacityRow]) {
        disksPerMount.hydrate(rows: rows)
    }

    /// Replay persisted per-device I/O rows. Same rationale as
    /// `hydrateDiskCapacity` — the DISK tab's I/O chart needs 2h of
    /// history across an app restart, not a fresh-start 0.
    func hydrateDiskIO(from rows: [HistoryStore.DiskIORow]) {
        diskIO.hydrate(rows: rows)
    }

    /// Replay persisted process snapshots from the prior session. Called
    /// on VM creation; the caller loads from SQLite and passes them in
    /// oldest-first, matching the append order `ProcSeries` expects.
    /// Also restores the "root sampler" / "procs available" flags from
    /// the most recent row so the UI doesn't flicker through the
    /// "disabled" state on cold start.
    func hydrateProcs(from rows: [HistoryStore.ProcHistoryRow]) {
        let snapshots = rows.map { ProcSeries.Snapshot(t: $0.t, items: $0.items) }
        procs.replace(with: snapshots)
        longProcTracker.reset()
        for r in rows where !r.items.isEmpty {
            longProcs = longProcTracker.observe(r.items, skipped: false, at: r.t, rule: longProcRule, ignored: ignoredProcs)
        }
        updateAlertLevel()
        if let last = rows.last {
            procsAvailable = true
            procsRoot = last.root
        }
    }

    /// Replays persisted agent snapshots (oldest first) from the prior session.
    func hydrateAgents(from rows: [HistoryStore.AgentHistoryRow]) {
        agents.replace(with: rows.map { AgentSeries.Snapshot(t: $0.t, list: $0.list) })
        if !rows.isEmpty { agentsAvailable = true }
    }

    /// Replay persisted history from a prior session. Called on VM creation;
    /// safe to call before any live samples arrive.
    func hydrate(from points: [HistoryPoint]) {
        for p in points {
            if let v = p.cpu { cpu.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.mem { mem.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.disk { disk.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.net { net.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.rxMBps { netRx.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.txMBps { netTx.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.procs { procCount.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.score { healthScoreSeries.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.load { load.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.nfsMounts { nfsMounts.append(MetricPoint(t: p.t, v: v)) }
            if let v = p.nfsResets { nfsResets.append(MetricPoint(t: p.t, v: v)) }
        }
        if let last = points.last {
            lastSeen = last.t
            if let rx = last.rxMBps { netRxMBps = rx }
            if let tx = last.txMBps { netTxMBps = tx }
        }
    }

    /// Takes REST history of a Cloud host. REST points replace the live
    /// points up to the last REST point. Newer live points stay.
    func merge(history points: [HistoryPoint]) {
        func series(_ value: (HistoryPoint) -> Double?) -> [MetricPoint] {
            points.compactMap { p in value(p).map { MetricPoint(t: p.t, v: $0) } }
        }
        cpu.merge(history: series(\.cpu))
        mem.merge(history: series(\.mem))
        net.merge(history: series(\.net))
        netRx.merge(history: series(\.rxMBps))
        netTx.merge(history: series(\.txMBps))
        procCount.merge(history: series(\.procs))
        healthScoreSeries.merge(history: series(\.score))
        load.merge(history: series(\.load))
        nfsMounts.merge(history: series(\.nfsMounts))
        nfsResets.merge(history: series(\.nfsResets))
    }

    func mergeDisk(capacity: [HistoryStore.DiskCapacityRow], io: [HistoryStore.DiskIORow]) {
        disksPerMount.merge(rows: capacity)
        diskIO.merge(rows: io)
    }

    func markOffline(reason: String, at t: Date) {
        resetAlerts()
        lastSeen = t
        lastError = reason
        // The watchdog owns the reason text while no data arrives.
        if noDataSince != nil { return }
        let previous = state
        state = .offline(reason: reason)
        if case .offline = previous { return }
        Logger.shared.warn(
            "state: \(Self.stateLabel(previous)) → offline",
            category: "thresholds",
            hostID: id, host: hostname,
            kv: ["reason": reason]
        )
    }

    /// Park this VM in a "we can't reach this host because *our* Mac can't
    /// try right now" state — sleep, no internet, etc. Does not touch
    /// `lastSeen` so the stopwatch in the header continues from the last
    /// real sample, which is the truthful thing to show.
    func markSuspended(reason: String) {
        let previous = state
        // Don't overwrite an existing suspended state with a re-entry
        // (e.g. network flap during sleep); only log real transitions.
        if case .suspended(let r) = previous, r == reason { return }
        resetAlerts()
        state = .suspended(reason: reason)
        if case .suspended = previous { return }
        Logger.shared.info(
            "state: \(Self.stateLabel(previous)) → suspended",
            category: "thresholds",
            hostID: id, host: hostname,
            kv: ["reason": reason]
        )
    }

    /// Clear a suspended state back to `unknown`. The next successful
    /// ingest will push it into `online`/`warn`/`critical`; a failure
    /// will push it into `offline`. Leaves `lastSeen` alone.
    func clearSuspended(now: Date = Date()) {
        guard case .suspended = state else { return }
        let previous = state
        state = .unknown
        staleBaseline = now
        Logger.shared.info(
            "state: \(Self.stateLabel(previous)) → unknown",
            category: "thresholds",
            hostID: id, host: hostname
        )
    }

    /// Watchdog step: mark the host offline when no sample arrived for
    /// longer than `limit`. Suspended and never-connected hosts are skipped.
    func checkStale(now: Date, limit: TimeInterval) {
        if liveSource == .cloud || state.isSuspended || !everConnected { return }
        let reference = max(lastIngestAt ?? staleBaseline, staleBaseline)
        let age = now.timeIntervalSince(reference)
        guard age > limit else { return }
        var reason = "no data for \(ShortDuration.text(age))"
        if let lastError { reason += " (\(lastError))" }
        let previous = state
        state = .offline(reason: reason)
        guard noDataSince == nil else { return }
        noDataSince = now
        resetAlerts()
        Logger.shared.warn(
            "state: \(Self.stateLabel(previous)) → offline",
            category: "thresholds",
            hostID: id, host: hostname,
            kv: ["reason": "no data", "age_s": String(Int(age))]
        )
    }

    private static func stateLabel(_ s: ServerConnState) -> String {
        switch s {
        case .unknown: return "unknown"
        case .online: return "online"
        case .warn: return "warn"
        case .critical: return "critical"
        case .offline(let reason): return "offline(\(reason))"
        case .suspended(let reason): return "suspended(\(reason))"
        }
    }

    /// Map the raw `runtime.GOOS`-style strings the sampler emits onto names
    /// a human would expect to see in the UI (darwin → macOS).
    private static func prettyOSName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "": return ""
        case "darwin": return "macOS"
        case "linux": return "Linux"
        case "windows": return "Windows"
        case "freebsd": return "FreeBSD"
        default: return raw
        }
    }

    /// Prefer counter-delta math when the sampler supplies cumulative totals;
    /// fall back to the sampler's short-window `pct` when counters are absent
    /// (first tick after launch, or samplers that don't emit them).
    private func computeCPUFraction(from info: CPUInfo) -> Double {
        if let total = info.totalMs, let busy = info.busyMs, total > 0 {
            defer {
                prevCPUTotalMs = total
                prevCPUBusyMs = busy
            }
            if let prevTotal = prevCPUTotalMs, let prevBusy = prevCPUBusyMs {
                let dt = total - prevTotal
                let db = busy - prevBusy
                // Reboot / counter reset: dt < 0, or busy went backwards.
                if dt > 0 && db >= 0 {
                    return Double(db) / Double(dt)
                }
            }
        }
        return info.pct / 100.0
    }

    /// Prefer counter-delta math for network rates. The sampler's in-process
    /// `rx_bps`/`tx_bps` are sampled over a short window and massively
    /// undersample bursty traffic; cumulative counters delta'd against the
    /// previous tick give a true rate over the full poll interval.
    private func computeNetRates(
        rxCum: Int64, txCum: Int64, ts: Date,
        fallbackRx: Int64, fallbackTx: Int64
    ) -> (rxBps: Int64, txBps: Int64) {
        defer {
            prevNetRxCum = rxCum
            prevNetTxCum = txCum
            prevNetTS = ts
        }
        if let pRx = prevNetRxCum, let pTx = prevNetTxCum, let pTS = prevNetTS {
            let dt = ts.timeIntervalSince(pTS)
            let dRx = rxCum - pRx
            let dTx = txCum - pTx
            // Reboot / iface change / counter reset: fall back.
            if dt > 0 && dRx >= 0 && dTx >= 0 {
                return (Int64(Double(dRx) / dt), Int64(Double(dTx) / dt))
            }
        }
        return (max(fallbackRx, 0), max(fallbackTx, 0))
    }

    /// Takes the open cloud alerts of the host. Acked and snoozed alerts
    /// do not tint. A reachability alert sets the offline state, not the tint.
    func applyCloudAlerts(_ alerts: [CloudAlert]?, now: Date = Date()) {
        cloudAlerts = alerts
        cloudTint = alerts.map { list in
            list.filter { $0.metric != "reachability" && $0.state(at: now) == .open }
                .map(\.worst).max { $0.rank < $1.rank } ?? .nominal
        }
        updateAlertLevel()
        switch state {
        case .online, .warn, .critical: state = computeState()
        case .unknown, .offline, .suspended: break
        }
    }

    /// The open cloud alerts that tint the card, worst first.
    func activeCloudAlerts(now: Date = Date()) -> [CloudAlert] {
        (cloudAlerts ?? [])
            .filter { $0.metric != "reachability" && $0.state(at: now) == .open }
            .sorted { $0.worst.rank > $1.worst.rank }
    }

    private func computeState() -> ServerConnState {
        if let cloudTint {
            switch cloudTint {
            case .critical: return .critical
            case .warn: return .warn
            case .nominal, .stale: return .online
            }
        }
        let tints = [Metric.cpu, .mem, .disk, .health].map(tint(for:))
        if tints.contains(.critical) { return .critical }
        if tints.contains(.warn) { return .warn }
        return .online
    }

    private func record(_ metric: Metric, _ level: ThresholdTint, at t: Date) {
        windows[metric, default: SustainWindow()].record(level, at: t, keep: alertRules[metric].sustainSeconds)
    }

    /// Push the effective long-running rule. The global ignore list applies
    /// also under a custom rule. Ignored names leave the list at once.
    func applyLongProc(node: Node, global: LongProcRule) {
        let rule = node.customLongProc ?? global
        applyLongProc(rule: rule, ignored: rule.ignoreSet(adding: global.ignore, node.ignoredProcs))
    }

    func applyLongProc(rule: LongProcRule, ignored: Set<String>) {
        guard rule != longProcRule || ignored != ignoredProcs else { return }
        longProcRule = rule
        ignoredProcs = ignored
        if !rule.enabled { longProcTracker.reset() }
        longProcs = rule.enabled ? longProcs.filter { !ignored.contains($0.name.lowercased()) } : []
        refreshScore(at: Date(), append: false)
        updateAlertLevel()
    }

    /// Takes all rules from the cloud: thresholds, timing, mutes and the
    /// long-running rule. A muted long-running alert stops the tint only.
    func applyCloudRules(_ r: RemoteEffectiveRules) {
        thresholds = r.thresholds
        alertRules = r.alerts
        memPressureOverridden = r.sources.thresholds[ThresholdMetric.memPressure.rawValue] == "host"
        applyMuted(r.muted)
        var rule = r.longProc
        if r.muted.long { rule.notify = .off }
        applyLongProc(rule: rule, ignored: rule.ignoreSet(adding: r.ignore))
    }

    /// The health window holds levels of the old set, so it starts again.
    func applyMuted(_ muted: MutedSignals) {
        guard muted != mutedSignals else { return }
        let nfsChanged = muted.contains(.nfsMounts) != mutedSignals.contains(.nfsMounts)
            || muted.contains(.nfsResets) != mutedSignals.contains(.nfsResets)
        mutedSignals = muted
        windows[.health] = nil
        if nfsChanged { resetNFS() }
        refreshScore(at: Date(), append: false)
        updateAlertLevel()
    }

    private func updateAlertLevel() {
        if let cloudTint {
            alertLevel = cloudTint
            return
        }
        guard !awaitsCloudRules else {
            alertLevel = .nominal
            return
        }
        let metrics = [Metric.cpu, .mem, .disk, .health].map(alertTint(for:))
        let long: ThresholdTint = !longProcs.isEmpty && longProcRule.notifies ? .warn : .nominal
        let nfs = nfsTracker.tint(at: Date())
        let panics = health.alertTint(of: .kernelPanics, muted: mutedSignals)
        alertLevel = (metrics + [long, nfs, panics]).max { $0.rank < $1.rank } ?? .nominal
    }

    private func resetNFS() {
        nfsTracker.reset()
        nfsAlerts = []
        nfsChanges = []
    }

    private func resetAlerts() {
        resetNFS()
        longProcTracker.reset()
        longProcs = []
        windows.removeAll()
        prevSwap = nil
        memPressured = nil
        alertLevel = cloudTint ?? .nominal
    }

    /// PSI first, then the macOS pressure number, then the macOS pressure
    /// level, then swap growth.
    private func memoryPressure(_ s: Sample) -> Bool? {
        defer { prevSwap = (s.swap.used, s.ts) }
        if let pressured = healthPressure(s.health) { return pressured }
        guard s.swap.total > 0, let prev = prevSwap else { return nil }
        let dt = s.ts.timeIntervalSince(prev.t)
        guard dt > 0 else { return nil }
        return Double(s.swap.used - prev.used) / dt >= Self.swapGrowthPressureBps
    }

    /// The pressure that the health block tells, or nil when it has none.
    private func healthPressure(_ h: HealthInfo?) -> Bool? {
        if let psi = h?.psi {
            return psi.memFull >= Self.psiMemFullPressure || psi.memSome >= Self.psiMemSomePressure
        }
        if let pct = h?.memPressurePct {
            return Double(pct) >= thresholds.health.macMemPressure.critical
        }
        if let level = h?.memPressure {
            return level == 4
        }
        return nil
    }

    var worstTint: ThresholdTint {
        switch state {
        case .offline:
            // A previously-good host that's now offline is a real
            // incident — surface it red on the card too, matching the
            // menu-bar escalation. Brand-new hosts that have never
            // connected stay neutral to avoid screaming about a setup
            // the user is still working on.
            return everConnected ? .critical : .stale
        case .suspended: return .stale
        case .critical: return .critical
        case .warn: return .warn
        case .online: return .nominal
        case .unknown: return .stale
        }
    }

    /// Raw per-metric tint of the latest sample. The card uses it.
    func tint(for metric: Metric) -> ThresholdTint {
        if awaitsCloudRules { return .nominal }
        switch metric {
        case .cpu: return cpu.tint(warn: thresholds.cpuWarn, critical: thresholds.cpuCritical)
        case .mem: return mem.tint(warn: thresholds.memWarn, critical: thresholds.memCritical)
        case .disk: return disk.tint(warn: thresholds.diskWarn, critical: thresholds.diskCritical)
        case .net: return .nominal
        case .health: return health.tint
        }
    }

    /// Sustained per-metric level after `alertRules`. Notifications and the
    /// menu-bar icon use it.
    func alertTint(for metric: Metric) -> ThresholdTint {
        if mutedSignals.mutes(metric) { return .nominal }
        let rule = alertRules[metric]
        let sustained = windows[metric]?.level(sustain: rule.sustainSeconds, tolerance: alertRules.tolerance) ?? .nominal
        switch metric {
        case .mem:
            // Pressure means real stalls: alert at once. Without it, high
            // memory is mostly reclaimable and only warns.
            let raw = windows[.mem]?.latest ?? .nominal
            switch memPressured {
            case true?: return raw.rank >= ThresholdTint.warn.rank ? .critical : sustained
            case false?: return sustained == .critical ? .warn : sustained
            case nil: return sustained
            }
        case .health:
            let inodes = health.alertTint(of: .inodes, muted: mutedSignals)
            return inodes.rank > sustained.rank ? inodes : sustained
        case .cpu, .disk, .net:
            return sustained
        }
    }

    var statusDotColor: Color {
        worstTint.color
    }
}
