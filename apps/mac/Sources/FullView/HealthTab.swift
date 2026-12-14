import SwiftUI

/// The score, its history and the checks behind it.
struct HealthTab: View {
    let vm: ServerViewModel
    @Bindable var model: FullViewModel
    let frame: WorkbenchFrame
    let score: HealthScore
    var node: Node? = nil
    var onIgnore: ((String, LongProcIgnore.Scope) -> Void)? = nil
    /// The alert list of a Cloud host. Nil for a local or SSH host.
    var cloud: CloudAlertsModel? = nil
    /// False for a viewer role: no snooze of a cloud alert.
    var canAct = true
    /// The span of NFS mount churn before a time, for the panic link of a local or SSH host.
    var nfsSpan: ((_ before: Date, _ warn: Double) -> DateInterval?)? = nil
    var orb = OrbStackControl()

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(nfsRows) { row in
                    NFSAlertCard(
                        alert: row, canRestart: node?.kind == .local, canSnooze: !isCloudHost || (cloud != nil && canAct),
                        control: orb, onSnooze: { snooze(row) }
                    )
                }
                HStack(alignment: .top, spacing: 12) {
                    ring.frame(width: 300)
                    scoreChart.frame(minHeight: 200)
                }
                .fixedSize(horizontal: false, vertical: true)
                checks
                if let sampler = info?.sampler {
                    SamplerCard(info: sampler, limit: vm.thresholds.health.sampleTime)
                }
                if info?.mounts != nil || info?.nfs != nil {
                    MountsCard(
                        info: info?.mounts, disks: vm.latestDisks, limits: vm.thresholds.health, nfs: info?.nfs,
                        buckets: NFSBucket.buckets(
                            mounts: frame.named["nfs_mounts"] ?? [], resets: frame.named["nfs_resets"] ?? [],
                            window: frame.window),
                        alertAt: nfsRows.compactMap(\.since).min(), panicAt: panic?.date
                    )
                }
                if info?.docker != nil || info?.crashes != nil {
                    HStack(alignment: .top, spacing: 12) {
                        if let docker = info?.docker {
                            DockerCard(info: docker, limits: vm.thresholds.health, lastRead: vm.lastReadDocker)
                        }
                        if let crashes = info?.crashes {
                            CrashesCard(
                                info: crashes, link: panic.flatMap(panicLink), canOpenReport: node?.kind == .local
                            )
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if !vm.longProcs.isEmpty { longRunning }
            }
            .padding(.horizontal, 14).padding(.bottom, 12)
        }
    }

    private var info: HealthInfo? { vm.health.info }

    private var isCloudHost: Bool { node?.isCloud == true || vm.liveSource == .cloud }

    // MARK: NFS alerts and panics

    /// The open NFS alerts. A Cloud host reads them from the cloud list.
    private var nfsRows: [NFSAlertRow] {
        if isCloudHost {
            return vm.activeCloudAlerts().compactMap { a in
                guard let source = a.nfsSource else { return nil }
                let rates = info?.nfs?.sources.first { $0.source == source }
                return NFSAlertRow(
                    source: source, tint: a.worst, since: a.startDate, mountsPerH: rates?.mountsPerH,
                    resetsPerH: info?.nfs?.log == true ? rates?.resetsPerH : nil, cloudID: a.id
                )
            }
        }
        let now = Date()
        return vm.nfsAlerts.map {
            NFSAlertRow(
                source: $0.source, tint: $0.tint, since: $0.since, mountsPerH: $0.mountsPerH,
                resetsPerH: info?.nfs?.log == true ? $0.resetsPerH : nil, snoozed: $0.isSnoozed(at: now)
            )
        }
    }

    private func snooze(_ row: NFSAlertRow) {
        if let id = row.cloudID {
            guard let cloud else { return }
            Task { await cloud.snooze([id], for: 3600) }
        } else {
            vm.snoozeNFS(source: row.source, until: Date().addingTimeInterval(3600))
        }
    }

    private var panic: PanicReport? { info?.crashes?.panics.first }

    /// The NFS alert or churn that came before the panic.
    private func panicLink(_ p: PanicReport) -> NFSPanicLink? {
        guard let at = p.date else { return nil }
        if isCloudHost { return NFSPanicLink.cloud(alerts: cloud?.alerts ?? [], panic: at) }
        return NFSPanicLink.local(span: nfsSpan?(at, vm.thresholds.health.nfsMounts.warn), panic: at)
    }

    private var pinned: Date? {
        if case .pinned(let t) = model.mode { return t }
        return nil
    }

    private var cursor: Date? { model.hoverAt ?? pinned }

    // MARK: Ring

    private var ring: some View {
        let value = frame.value(.health, at: cursor) ?? score.score
        let tint = HealthScore.tint(score: value)
        return VStack(alignment: .leading, spacing: 12) {
            KLabel("Health score")
            HStack(spacing: 16) {
                ZStack {
                    Circle().stroke(WB.border, lineWidth: 9)
                    Circle().trim(from: 0, to: max(0.01, value / 100))
                        .stroke(tint.color, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 0) {
                        Text("\(Int(value.rounded()))")
                            .font(.system(size: 30, weight: .semibold).monospacedDigit())
                            .foregroundStyle(tint.valueColor)
                        Text("of 100").font(.system(size: 11, design: .monospaced)).foregroundStyle(WB.faint)
                    }
                }
                .frame(width: 100, height: 100)
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.word(tint)).font(.system(size: 15, weight: .semibold)).foregroundStyle(tint.valueColor)
                    Text(cursor == nil ? "now" : "at " + (cursor ?? Date()).formatted(date: .omitted, time: .standard))
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
                }
            }
            VStack(spacing: 6) {
                ForEach(Array(score.parts.prefix(4)), id: \.check) { p in
                    HStack(spacing: 8) {
                        Text(p.label).font(.system(size: 12)).foregroundStyle(WB.muted)
                            .frame(width: 110, alignment: .leading).lineLimit(1)
                        bar(p)
                        Text("\(Int(p.score.rounded()))").font(.system(size: 12).monospacedDigit())
                            .frame(width: 28, alignment: .trailing)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .top)
        .wbCard()
    }

    private static func word(_ t: ThresholdTint) -> String {
        switch t {
        case .nominal: return "healthy"
        case .warn: return "warn"
        case .critical: return "critical"
        case .stale: return "no data"
        }
    }

    private func bar(_ p: HealthScore.Part) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(WB.border)
                Capsule().fill(p.tint.color).frame(width: geo.size.width * max(0.02, p.score / 100))
            }
        }
        .frame(height: 5)
    }

    // MARK: Score chart

    private var scoreChart: some View {
        let series = frame.series[.health] ?? []
        let lim = RailMetric.health.limits(vm.thresholds)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                KLabel("Score over the window")
                Spacer()
                Text("warn \(Int(lim.warn ?? 0)) · critical \(Int(lim.critical ?? 0))")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
            }
            MetricChart(
                series: series, xDomain: frame.window,
                warn: lim.warn, critical: lim.critical,
                hoverAt: model.hoverAt, pinnedAt: pinned,
                yDomain: 0...100, yAxisLabel: RailMetric.health.axisLabel, valueFormat: RailMetric.health.format,
                selectionRange: model.pendingSelection,
                onHover: { model.hoverAt = $0 },
                onPinTap: { model.pin(at: $0) },
                onDragBegin: { model.beginSelection(at: $0) },
                onDragUpdate: { model.updateSelection(to: $0) },
                onDragEnd: { model.endSelection() }
            )
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .wbCard()
    }

    // MARK: Checks

    private var checks: some View {
        VStack(alignment: .leading, spacing: 0) {
            KLabel("Checks").padding(.horizontal, 14).padding(.vertical, 10)
            if score.parts.isEmpty {
                Text("No health data from this host's sampler.")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.bottom, 12)
            }
            ForEach(Array(score.parts.enumerated()), id: \.element.check) { _, p in
                Divider().overlay(WB.border)
                checkRow(p)
            }
        }
        .wbCard()
    }

    private func checkRow(_ p: HealthScore.Part) -> some View {
        HStack(spacing: 10) {
            Circle().fill(p.tint.color).frame(width: 8, height: 8)
            Text(p.label).font(.system(size: 13)).frame(width: 170, alignment: .leading).lineLimit(1)
            Text(valueText(p)).font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(p.tint.valueColor)
                .frame(width: 130, alignment: .leading).lineLimit(1)
            spark(p).frame(width: 120, height: 22)
            Text(limitText(p)).font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text("\(Int(p.score.rounded()))").font(.system(size: 12).monospacedDigit()).foregroundStyle(WB.muted)
            bar(p).frame(width: 70)
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
    }

    /// Only the checks with a series draw a sparkline.
    @ViewBuilder
    private func spark(_ p: HealthScore.Part) -> some View {
        let span = frame.window.upperBound.timeIntervalSince(frame.window.lowerBound)
        let source: (pts: [MetricPoint], domain: ClosedRange<Double>?)? = {
            switch p.check {
            case .cpu: return (frame.points(.cpu), 0...1)
            case .mem: return (frame.points(.mem), 0...1)
            case .disk: return (frame.points(.disk), 0...1)
            case .signal(let sig):
                let (name, domain): (String, ClosedRange<Double>?) = {
                    switch sig {
                    case .procs: return ("procs", nil)
                    case .zombies: return ("zombies", nil)
                    case .pids: return ("pids", 0...1)
                    case .files: return ("files", 0...1)
                    case .inodes: return ("inodes", 0...1)
                    case .memPressure: return (vm.hostOS == "linux" ? "psi_mem" : "mem_pressure", 0...100)
                    case .ioPressure: return ("psi_io_full", 0...100)
                    case .dockerVolumes: return ("docker_volumes", nil)
                    case .dockerSpace: return ("docker_reclaim", nil)
                    case .networkMounts: return ("network_mounts", nil)
                    case .collectorTimeouts: return ("collector_timeouts", nil)
                    case .sampleTime: return ("sample_time", nil)
                    case .nfsMounts: return ("nfs_mounts", nil)
                    case .nfsResets: return ("nfs_resets", nil)
                    case .longProc, .kernelPanics, .dockerRuntime: return ("", nil)
                    }
                }()
                let pts = frame.named[name] ?? []
                return pts.isEmpty ? nil : (pts, domain ?? 0...max(1, (pts.map(\.v).max() ?? 1) * 1.15))
            }
        }()
        if let source {
            CanvasSparkline(
                samples: source.pts, tint: p.tint.color, warn: nil, windowSeconds: span,
                yDomain: source.domain, height: 22, xDomain: frame.window
            )
        } else {
            Color.clear
        }
    }

    private func valueText(_ p: HealthScore.Part) -> String {
        switch p.check {
        case .cpu, .mem, .disk:
            let m: RailMetric = p.check == .cpu ? .cpu : p.check == .mem ? .mem : .disk
            return m.format(frame.value(m, at: cursor) ?? p.value)
        case .signal(let s):
            switch s {
            case .procs, .zombies, .longProc, .kernelPanics: return HealthStatus.count(Int(p.value))
            case .nfsMounts, .nfsResets: return "\(HealthStatus.count(Int(p.value))) / h"
            case .dockerRuntime: return (info?.docker?.runtime?.state ?? (p.value == 1 ? "running" : "stopped")).capitalized
            case .pids, .files, .inodes: return percent(p.value)
            case .memPressure:
                if let h = vm.health.info, h.memPressurePct == nil, h.psi == nil, let lvl = h.memPressure {
                    return lvl == 4 ? "critical" : lvl == 2 ? "high" : "normal"
                }
                return String(format: "%.0f%%", p.value)
            case .ioPressure: return String(format: "%.0f%%", p.value)
            case .dockerVolumes, .networkMounts: return HealthStatus.count(Int(p.value))
            case .dockerSpace: return ByteFormat.gigabytes(Int64(p.value))
            case .collectorTimeouts:
                let names = info?.sampler?.timeoutCollectors ?? []
                return HealthStatus.count(Int(p.value)) + (names.isEmpty ? "" : " (\(names.joined(separator: ", ")))")
            case .sampleTime: return String(format: "%.1f s", p.value)
            }
        }
    }

    private func limitText(_ p: HealthScore.Part) -> String {
        guard let l = p.limit else {
            if case .signal(.longProc) = p.check { return "over the CPU rule" }
            if case .signal(.dockerRuntime) = p.check { return "info only" }
            return ""
        }
        func f(_ v: Double) -> String {
            switch p.check {
            case .cpu, .mem, .disk, .signal(.pids), .signal(.files), .signal(.inodes): return percent(v)
            case .signal(.memPressure), .signal(.ioPressure): return String(format: "%.0f%%", v)
            case .signal(.dockerSpace): return ThresholdMetric.dockerSpace.format(v)
            case .signal(.sampleTime): return ThresholdMetric.sampleTime.format(v)
            case .signal(.nfsMounts), .signal(.nfsResets): return HealthStatus.count(Int(v)) + " / h"
            case .signal: return HealthStatus.count(Int(v))
            }
        }
        if case .signal(.memPressure) = p.check, vm.health.info?.memPressurePct == nil, vm.health.info?.psi == nil {
            return ""
        }
        let text = "warn \(f(l.warn)) · critical \(f(l.critical))"
        switch p.check {
        case .signal(.collectorTimeouts): return text + ", in 10 min"
        case .signal(.nfsMounts), .signal(.nfsResets): return text + ", for 10 min"
        default: return text
        }
    }

    private func percent(_ ratio: Double) -> String { "\(Int((ratio * 100).rounded()))%" }

    // MARK: Long-running processes

    private var longRunning: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                KLabel("Long-running processes")
                Spacer()
                if !vm.ignoredProcs.isEmpty {
                    Text("ignored here: " + vm.ignoredProcs.sorted().joined(separator: ", "))
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(WB.faint).lineLimit(1)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            ForEach(vm.longProcs) { p in
                Divider().overlay(WB.border)
                HStack(spacing: 12) {
                    Text(p.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        .frame(width: 180, alignment: .leading).help(p.cmd ?? p.name)
                    Text(verbatim: "pid \(p.pid)").font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
                    Text("\(Int(p.cpuPct.rounded()))% CPU").font(.system(size: 12).monospacedDigit())
                    Text("high for " + ShortDuration.long(p.highFor(at: Date())))
                        .font(.system(size: 12).monospacedDigit()).foregroundStyle(WB.muted)
                    Spacer()
                    Menu {
                        Button("Ignore \"\(p.name)\" on all hosts") { onIgnore?(p.name, .allHosts) }
                        if let node {
                            Button("Ignore \"\(p.name)\" on this host") { onIgnore?(p.name, .host(node.id)) }
                        }
                        if let cmd = p.cmd { Divider(); Button("Copy command") { Pasteboard.copy(cmd) } }
                    } label: { Text("Ignore") }
                    .menuStyle(.borderlessButton).fixedSize().controlSize(.small)
                    .disabled(onIgnore == nil)
                }
                .padding(.horizontal, 14).padding(.vertical, 7)
                .contentShape(Rectangle())
                .onTapGesture {
                    // A Cloud row carries the key of the server.
                    let live = vm.procs.latest?.items.first { $0.pid == p.pid && $0.name == p.name }
                    model.openProcess = live.map(ProcessRef.local)
                        ?? ProcessRef(key: ProcessRef.key(name: p.name, cmd: p.cmd), pid: p.pid, name: p.name, cmd: p.cmd ?? "")
                }
            }
        }
        .wbCard()
    }
}
