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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HealthCardHead(title: "Docker") {
                Text("from the Docker socket · 2 s limit")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
            }
            if let error = info.error, !info.isRead {
                Text("Docker read failed: \(error)").font(.system(size: 13))
                    .foregroundStyle(ThresholdTint.critical.color)
                    .healthRow()
            } else {
                HStack(spacing: 10) {
                    KLabel("Item").frame(maxWidth: .infinity, alignment: .leading)
                    KLabel("Total").frame(width: 64, alignment: .trailing)
                    KLabel("Unused").frame(width: 80, alignment: .trailing)
                    KLabel("Prune frees").frame(width: 110, alignment: .trailing)
                }
                .healthRow(fill: WB.bg)
                let volumesTint = ThresholdTint(
                    value: Double(info.volumesUnused), warn: limits.dockerVolumes.warn, critical: limits.dockerVolumes.critical
                )
                item("Volumes", info.volumes, HealthStatus.count(info.volumesUnused), volumesTint, info.reclaimable.volumes)
                item("Images", info.images, HealthStatus.count(info.imagesUnused), .nominal, info.reclaimable.images)
                item("Containers", info.containers, "\(HealthStatus.count(info.containersStopped)) stopped", .nominal,
                     info.reclaimable.containers)
                item("Build cache", info.buildCache, "—", .nominal, info.reclaimable.buildCache)
                HStack(spacing: 10) {
                    Text("A prune frees \(ByteFormat.gigabytes(info.reclaimable.total))")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 8)
                    Text(verbatim: "docker system prune --volumes")
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(WB.bg, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(WB.border, lineWidth: 1))
                }
                .healthRow()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .wbCard()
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

/// Mount counts by group. The sampler measures only the local disks.
struct MountsCard: View {
    let info: MountInfo
    let disks: [DiskSample]
    /// The network mounts pair.
    let limit: ThresholdPair

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HealthCardHead(title: "Mounts") {
                Text("network mounts are counted, not measured")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
            }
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
            if networkTypes.isEmpty {
                group("Network", info.network, info.network == 0 ? "none" : "not measured", tint(info.network))
            }
            ForEach(networkTypes, id: \.0) { type, n in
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
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .wbCard()
    }

    private func tint(_ n: Int) -> ThresholdTint {
        ThresholdTint(value: Double(n), warn: limit.warn, critical: limit.critical)
    }

    private var containers: [DiskSample] { disks.filter { !($0.volumes ?? []).isEmpty } }

    /// Most mounts first.
    private var networkTypes: [(String, Int)] {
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
}

/// The title line of a health card: label left, detail right.
private struct HealthCardHead<Detail: View>: View {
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

private extension View {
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
