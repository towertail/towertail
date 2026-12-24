import SwiftUI

/// The collectors of the sampler: tier, run time and result.
struct SamplerCard: View {
    let info: SamplerInfo
    /// The sample time pair, in seconds.
    let limit: ThresholdPair
    var now: Date = Date()

    var body: some View {
        let sec = Double(info.sampleMs) / 1000
        let tint = ThresholdTint(value: sec, warn: limit.warn, critical: limit.critical)
        VStack(alignment: .leading, spacing: 0) {
            HealthCardHead(title: "Sampler") {
                Text("last sample took").font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
                Text(String(format: "%.1f s", sec)).font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(tint.valueColor)
                Text(tint == .nominal ? "· sent on time" : "· slow")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
            }
            if let runs = info.collectors, !runs.isEmpty {
                HStack(spacing: 10) {
                    KLabel("Collector").frame(width: 170, alignment: .leading)
                    KLabel("Tier").frame(width: 90, alignment: .leading)
                    KLabel("Time").frame(width: 80, alignment: .leading)
                    KLabel("Result")
                    Spacer(minLength: 0)
                }
                .healthRow(fill: WB.bg)
                ForEach(runs, id: \.name) { run in
                    HStack(spacing: 10) {
                        Circle().fill(run.tint.color).frame(width: 8, height: 8)
                        Text(run.title).font(.system(size: 13)).frame(width: 152, alignment: .leading).lineLimit(1)
                        Text(run.tierText).font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.muted)
                            .frame(width: 90, alignment: .leading)
                        Text(run.timeText).font(.system(size: 12, design: .monospaced))
                            .frame(width: 80, alignment: .leading)
                        Text(run.note(now: now)).font(.system(size: 12))
                            .foregroundStyle(run.tint == .nominal ? WB.muted : run.tint.color)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .healthRow()
                }
                Text("Essential: always in the sample, no child processes. Secondary: 3 s limit each; a late one sends its last good value and its age.")
                    .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(WB.faint)
                    .healthRow()
            } else {
                // The Cloud health brief has no collector list.
                Text(timeoutText).font(.system(size: 13)).healthRow()
            }
        }
        .wbCard()
    }

    private var timeoutText: String {
        let names = info.timeoutCollectors ?? []
        return "\(HealthStatus.count(info.timeouts10m)) collector timeouts in 10 min"
            + (names.isEmpty ? "" : " (\(names.joined(separator: ", ")))")
    }
}

/// Docker items, the unused part and the space that a prune frees.
struct DockerCard: View {
    let info: DockerInfo
    let limits: HealthLimits
    /// The last good read. It shows the counts while the engine is down.
    var lastRead: DockerInfo? = nil
    /// The host that "Free up space" prunes. Nil shows no button.
    var node: Node? = nil

    @State private var freeing = false

    private var counts: DockerInfo? { info.isRead ? info : lastRead }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HealthCardHead(title: "Docker") {
                Text("from the Docker socket · 2 s limit")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
            }
            if let runtime = info.runtime { runtimeRows(runtime) }
            if let counts {
                table(counts)
                if !info.isRead { staleNote }
            } else if let error = info.error {
                Text("Docker read failed: \(error)").font(.system(size: 13))
                    .foregroundStyle(ThresholdTint.critical.color)
                    .healthRow()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .wbCard()
        .sheet(isPresented: $freeing) {
            if let node, let counts { DockerCleanupSheet(node: node, cleanup: DockerCleanup(reclaimable: counts.reclaimable)) }
        }
    }

    private func runtimeRows(_ r: DockerRuntime) -> some View {
        let tint: ThresholdTint = r.isRunning ? .nominal : .stale
        return VStack(spacing: 0) {
            HStack(spacing: 10) { KLabel("Runtime") }.healthRow(fill: WB.bg)
            HStack(spacing: 10) {
                Circle().fill(tint.color).frame(width: 8, height: 8)
                Text(r.title).font(.system(size: 13, weight: .semibold))
                Text(r.isRunning ? (r.answers ? "running · socket answers" : "running") : r.state)
                    .font(.system(size: 13)).foregroundStyle(r.isRunning ? Color.primary : WB.muted)
                Spacer(minLength: 8)
                if let socket = r.socket {
                    Text(verbatim: socket).font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint).lineLimit(1)
                }
            }
            .healthRow()
        }
    }

    private func table(_ d: DockerInfo) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                KLabel("Item").frame(maxWidth: .infinity, alignment: .leading)
                KLabel("Total").frame(width: 64, alignment: .trailing)
                KLabel("Unused").frame(width: 80, alignment: .trailing)
                KLabel("Prune frees").frame(width: 110, alignment: .trailing)
            }
            .healthRow(fill: WB.bg)
            let volumesTint = ThresholdTint(
                value: Double(d.volumesUnused), warn: limits.dockerVolumes.warn, critical: limits.dockerVolumes.critical
            )
            item("Volumes", d.volumes, HealthStatus.count(d.volumesUnused), volumesTint, d.reclaimable.volumes)
            item("Images", d.images, HealthStatus.count(d.imagesUnused), .nominal, d.reclaimable.images)
            item("Containers", d.containers, "\(HealthStatus.count(d.containersStopped)) stopped", .nominal,
                 d.reclaimable.containers)
            item("Build cache", d.buildCache, "—", .nominal, d.reclaimable.buildCache)
            HStack(spacing: 10) {
                Text("\(ByteFormat.gigabytes(d.reclaimable.total)) is not in use")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 8)
                if node != nil, info.isRead, d.reclaimable.total > 0 {
                    Button("Free up space") { freeing = true }
                        .buttonStyle(UsagePrimaryButtonStyle())
                }
            }
            .healthRow()
        }
    }

    /// Says why the table shows old counts.
    private var staleNote: some View {
        let age = lastRead?.collectedTS.flatMap(SampleCodec.parseRFC3339UTC)
            .map { " from " + $0.formatted(date: .omitted, time: .shortened) } ?? ""
        let why = info.runtime.flatMap { $0.state == "stopped" ? "\($0.title) is stopped." : nil }
            ?? "Docker read failed: \(info.error ?? "no answer")."
        return Text("\(why) The counts are the last values\(age).")
            .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(WB.faint)
            .fixedSize(horizontal: false, vertical: true)
            .healthRow()
    }

    private func item(_ label: String, _ total: Int, _ unused: String, _ tint: ThresholdTint, _ bytes: Int64) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
            Text(HealthStatus.count(total)).font(.system(size: 13).monospacedDigit()).frame(width: 64, alignment: .trailing)
            Text(unused).font(.system(size: 13, weight: .medium).monospacedDigit()).foregroundStyle(tint.valueColor)
                .frame(width: 80, alignment: .trailing)
            Text(ByteFormat.gigabytes(bytes)).font(.system(size: 13).monospacedDigit()).frame(width: 110, alignment: .trailing)
        }
        .healthRow()
    }
}

/// Mount counts by group, the NFS activity of each source and its chart.
/// The sampler measures only the local disks.
struct MountsCard: View {
    let info: MountInfo?
    let disks: [DiskSample]
    let limits: HealthLimits
    let nfs: NFSInfo?
    var buckets: [NFSBucket] = []
    var alertAt: Date? = nil
    var panicAt: Date? = nil
    var now: Date = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HealthCardHead(title: "Mounts") {
                Text("network mounts are counted, not measured")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
            }
            HStack(alignment: .top, spacing: 0) {
                if let info { groups(info).frame(maxWidth: .infinity, alignment: .top) }
                if let nfs {
                    nfsTable(nfs).frame(maxWidth: .infinity, alignment: .top)
                        .overlay(alignment: .leading) {
                            if info != nil { Rectangle().fill(WB.border).frame(width: 1) }
                        }
                }
            }
            if nfs != nil { chart }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .wbCard()
    }

    // MARK: Groups

    private func groups(_ info: MountInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                KLabel("Group").frame(maxWidth: .infinity, alignment: .leading)
                KLabel("Count").frame(width: 64, alignment: .trailing)
                KLabel("Space").frame(width: 170, alignment: .trailing)
            }
            .healthRow(fill: WB.bg)
            group("Local disks (measured)", info.local, diskSummary)
            ForEach(containers, id: \.mount) { d in
                group("APFS volumes in \(d.mount)", (d.volumes?.count ?? 0) + 1, "shown as 1 row")
            }
            if networkTypes(info).isEmpty {
                group("Network", info.network, info.network == 0 ? "none" : "not measured", tint(info.network))
            }
            ForEach(networkTypes(info), id: \.0) { type, n in
                group("Network: \(type.uppercased())", n, "not measured", tint(n))
            }
            group("Virtual", info.virtual, "not measured")
            if let d = containers.first {
                let n = (d.volumes?.count ?? 0) + 1
                Text("The \(n) APFS volumes of \(d.mount) share one container. Thus the page shows one disk row for them, not \(n) rows with the same numbers.")
                    .font(.system(size: 12)).foregroundStyle(WB.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .healthRow()
            }
        }
    }

    private func tint(_ n: Int) -> ThresholdTint {
        ThresholdTint(value: Double(n), warn: limits.networkMounts.warn, critical: limits.networkMounts.critical)
    }

    private var containers: [DiskSample] { disks.filter { !($0.volumes ?? []).isEmpty } }

    /// Most mounts first.
    private func networkTypes(_ info: MountInfo) -> [(String, Int)] {
        (info.networkByType ?? [:]).sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
    }

    /// "/ 40% · /data 88%" for the first three disks.
    private var diskSummary: String {
        disks.prefix(3).map { d in
            "\(d.mount) \(d.total > 0 ? Int((Double(d.used) / Double(d.total) * 100).rounded()) : 0)%"
        }.joined(separator: " · ")
    }

    private func group(_ label: String, _ count: Int, _ space: String, _ tint: ThresholdTint = .nominal) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 13)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text(HealthStatus.count(count)).font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(tint.valueColor)
                .frame(width: 64, alignment: .trailing)
            Text(space).font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.muted).lineLimit(1)
                .frame(width: 170, alignment: .trailing)
        }
        .healthRow()
    }

    // MARK: NFS

    private func nfsTable(_ n: NFSInfo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                KLabel("NFS activity").frame(maxWidth: .infinity, alignment: .leading)
                KLabel("Mounts / h").frame(width: 90, alignment: .trailing)
                KLabel("Resets / h").frame(width: 90, alignment: .trailing)
            }
            .healthRow(fill: WB.bg)
            if n.sources.isEmpty {
                Text("No NFS mount in the last 10 min.").font(.system(size: 13)).foregroundStyle(WB.muted).healthRow()
            }
            ForEach(n.sources, id: \.source) { s in
                HStack(spacing: 10) {
                    Text(s.source).font(.system(size: 13)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    rate(s.mountsPerH, limits.nfsMounts)
                    if n.log {
                        rate(s.resetsPerH, limits.nfsResets)
                    } else {
                        Text("—").font(.system(size: 13)).foregroundStyle(WB.faint).frame(width: 90, alignment: .trailing)
                    }
                }
                .healthRow()
            }
            Text("The source comes from the device name. OrbStack: means OrbStack. Other servers show as their host name."
                 + (n.log ? "" : " Resets are not counted: no kernel log reader runs."))
                .font(.system(size: 12)).foregroundStyle(WB.muted)
                .fixedSize(horizontal: false, vertical: true)
                .healthRow()
        }
    }

    private func rate(_ v: Int, _ pair: ThresholdPair) -> some View {
        let t = ThresholdTint(value: Double(v), warn: pair.warn, critical: pair.critical)
        return Text(HealthStatus.count(v)).font(.system(size: 13, weight: .medium).monospacedDigit())
            .foregroundStyle(t.valueColor).frame(width: 90, alignment: .trailing)
    }

    private var chart: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                KLabel("NFS mounts and resets · every 30 min")
                Spacer(minLength: 8)
                legend("mounts", NFSActivityChart.mountColor)
                legend("connection resets", NFSActivityChart.resetColor)
            }
            .healthRow()
            if buckets.contains(where: { $0.mounts > 0 || $0.resets > 0 }) {
                NFSActivityChart(buckets: buckets, alertAt: alertAt, panicAt: panicAt, now: now)
            } else {
                Text("No NFS mounts or resets in this window.").font(.system(size: 13)).foregroundStyle(WB.muted)
                    .healthRow()
            }
        }
    }

    private func legend(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(text).font(.system(size: 12)).foregroundStyle(WB.muted)
        }
    }
}

/// The alert that was open before a panic.
struct NFSPanicLink: Equatable {
    /// The NFS source. Nil when only the mount history is known.
    let source: String?
    /// The time between the start of the churn or the alert and the panic.
    let lead: TimeInterval

    /// Cloud hosts: an `nfs/*` alert that was open in the 10 min before the panic.
    static func cloud(alerts: [CloudAlert], panic: Date) -> NFSPanicLink? {
        let hits = alerts.compactMap { a -> (CloudAlert, Date)? in
            guard a.isNFS, let start = a.startDate, start <= panic, (a.end ?? .distantFuture) >= panic.addingTimeInterval(-600)
            else { return nil }
            return (a, start)
        }
        guard let first = hits.min(by: { $0.1 < $1.1 }) else { return nil }
        return NFSPanicLink(source: first.0.nfsSource, lead: panic.timeIntervalSince(first.1))
    }

    /// Local and SSH hosts: the span of `HistoryStore.nfsSpan`.
    static func local(span: DateInterval?, panic: Date) -> NFSPanicLink? {
        span.map { NFSPanicLink(source: nil, lead: panic.timeIntervalSince($0.start)) }
    }

    func text(isNFS: Bool) -> String {
        let time = ShortDuration.long(lead)
        var out = source.map { "The alert \"NFS server drops connections\" (\($0)) was open for \(time) before the crash." }
            ?? "The NFS mounts were over the warn limit for \(time) before the crash."
        if isNFS { out += " The panic is in the NFS kext, so Towertail links the two." }
        return out
    }
}

/// The kernel panics of the last 7 days.
struct CrashesCard: View {
    static let reportDir = "/Library/Logs/DiagnosticReports"

    let info: CrashInfo
    var link: NFSPanicLink? = nil
    /// True when the host is this Mac. Only then the report file is here.
    var canOpenReport = false
    var now: Date = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HealthCardHead(title: "Crashes") {
                Text("from \(Self.reportDir)").font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
            }
            if !info.isRead {
                Text("The sampler cannot read the panic reports: \(info.error ?? "")")
                    .font(.system(size: 13)).foregroundStyle(WB.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .healthRow()
            } else if let panic = info.panics.first {
                latest(panic)
                ForEach(Array(info.panics.dropFirst().enumerated()), id: \.offset) { _, p in earlier(p) }
            } else {
                HStack(spacing: 10) {
                    Circle().fill(ThresholdTint.nominal.color).frame(width: 8, height: 8)
                    Text("No kernel panics in the last 7 days.").font(.system(size: 13))
                }
                .healthRow()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .wbCard()
    }

    private func latest(_ p: PanicReport) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Kernel panic \(when(p))").font(.system(size: 17, weight: .semibold))
                    if p.isNFS {
                        Text("NFS client").font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(ThresholdTint.critical.color, in: Capsule())
                    }
                    Spacer(minLength: 0)
                }
                if let link {
                    Text(link.text(isNFS: p.isNFS)).font(.system(size: 13)).foregroundStyle(WB.muted)
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .overlay(alignment: .top) { Divider().overlay(WB.border) }
            fact("Message", p.message)
            if let kext = p.kext { fact("Kext", kext) }
            if let up = upText(p) { fact("Up before", up) }
            HStack(spacing: 8) {
                if canOpenReport, let file = p.file {
                    Button("Open panic report") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: Self.reportDir).appendingPathComponent(file))
                    }
                }
                Button("Copy summary") { Pasteboard.copy(summary(p)) }
                Spacer(minLength: 0)
            }
            .healthRow()
        }
    }

    private func earlier(_ p: PanicReport) -> some View {
        HStack(spacing: 10) {
            KLabel("Earlier").frame(width: 110, alignment: .leading)
            Text(when(p)).font(.system(size: 12, design: .monospaced)).frame(width: 130, alignment: .leading)
            Text(p.message).font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.muted).lineLimit(1)
            Spacer(minLength: 0)
        }
        .healthRow()
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            KLabel(label).frame(width: 110, alignment: .leading)
            Text(value).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .healthRow()
    }

    /// "at 03:28 today" or "at 13 Dec 03:28".
    private func when(_ p: PanicReport) -> String {
        guard let d = p.date else { return p.ts }
        let time = d.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDate(d, inSameDayAs: now) { return "at \(time) today" }
        return "at \(d.formatted(.dateTime.day().month(.abbreviated))) \(time)"
    }

    private func upText(_ p: PanicReport) -> String? {
        let parts = [p.uptimeS.map { ShortDuration.long(TimeInterval($0)) }, p.osVersion].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func summary(_ p: PanicReport) -> String {
        var lines = ["Kernel panic \(when(p))", "Message: \(p.message)"]
        if let k = p.kext { lines.append("Kext: \(k)") }
        if let u = upText(p) { lines.append("Up before: \(u)") }
        if let i = p.incident { lines.append("Incident: \(i)") }
        if let link { lines.append(link.text(isNFS: p.isNFS)) }
        return lines.joined(separator: "\n")
    }
}

/// The title line of a health card: label left, detail right.
struct HealthCardHead<Detail: View>: View {
    let title: String
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        HStack(spacing: 10) {
            KLabel(title)
            Spacer(minLength: 8)
            detail()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

extension View {
    /// One table row of a health card, with the divider above it.
    func healthRow(fill: Color = .clear) -> some View {
        VStack(spacing: 0) {
            Divider().overlay(WB.border)
            frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(fill)
        }
    }
}

private extension CollectorRun {
    private static let titles = [
        "cpu": "CPU and load", "mem": "Memory and swap", "disks": "Disks", "disk_io": "Disk I/O",
        "net": "Network totals", "host": "Host", "procs": "Processes", "ports": "Ports",
        "health": "Health signals", "mounts": "Mounts", "docker": "Docker",
        "nfs_mounts": "NFS mounts", "nfs_log": "NFS kernel log", "panics": "Panic reports",
    ]

    var title: String { Self.titles[name] ?? name }

    var tierText: String {
        switch tier {
        case 1: return "essential"
        case 2: return "secondary"
        default: return "tier \(tier)"
        }
    }

    var timeText: String { tookMs < 1000 ? "\(tookMs) ms" : String(format: "%.1f s", Double(tookMs) / 1000) }

    var tint: ThresholdTint {
        switch result {
        case "ok": return .nominal
        case "timeout", "busy": return .warn
        case "error": return .critical
        default: return .stale
        }
    }

    func note(now: Date) -> String {
        switch result {
        case "ok": return name == "mounts" ? "counted only" : "sent"
        case "timeout", "busy":
            guard let last = lastDate else { return "\(result): no good value yet" }
            return "\(result): skipped, last good value is \(ShortDuration.text(now.timeIntervalSince(last))) old"
        default: return result
        }
    }
}
