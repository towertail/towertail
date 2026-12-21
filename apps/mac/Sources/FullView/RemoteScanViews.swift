import SwiftUI

/// Remote mode: the steps of the server job of a scan.
struct RemoteJobStrip: View {
    let job: DiskScanJob

    struct Step: Equatable {
        enum Mark { case done, pending, failed }
        let mark: Mark
        let label: String
        let value: String
    }

    var body: some View {
        HStack(spacing: 10) {
            Text("Via server").fontWeight(.bold).foregroundStyle(UsagePalette.infoStrong)
            let steps = Self.steps(job)
            ForEach(Array(steps.enumerated()), id: \.offset) { i, s in
                HStack(spacing: 6) {
                    Text(symbol(s.mark)).foregroundStyle(color(s.mark))
                    Text(s.label).foregroundStyle(s.mark == .pending ? UsagePalette.infoMuted : UsagePalette.infoFG)
                    if !s.value.isEmpty {
                        Text(s.value).font(.system(size: 13, design: .monospaced)).foregroundStyle(UsagePalette.infoMuted)
                    }
                    if i < steps.count - 1 {
                        Text("→").foregroundStyle(UsagePalette.infoArrow)
                    }
                }
            }
            Spacer(minLength: 8)
            (Text("Needs ") + Text("--allow-disk-scan").font(.system(size: 13, design: .monospaced)) + Text(" on the sampler"))
                .foregroundStyle(UsagePalette.infoMuted)
                .lineLimit(1)
        }
        .font(.system(size: 13))
        .lineLimit(1)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(UsagePalette.infoBG, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(UsagePalette.infoBorder))
    }

    private func symbol(_ m: Step.Mark) -> String {
        switch m {
        case .done: return "✓"
        case .pending: return "○"
        case .failed: return "✕"
        }
    }

    private func color(_ m: Step.Mark) -> Color {
        switch m {
        case .done: return UsagePalette.okGreen
        case .pending: return UsagePalette.infoMuted
        case .failed: return UsagePalette.dangerFG
        }
    }

    /// Queued → Sampler picked up → Scanned → Result in. A failed,
    /// cancelled or expired job ends with that state.
    static func steps(_ j: DiskScanJob) -> [Step] {
        var out = [Step(mark: .done, label: "Queued", value: j.createdTs.map(time) ?? "")]
        if let s = j.startedTs {
            out.append(Step(mark: .done, label: "Sampler picked up", value: time(s)))
        } else if !j.state.isFinal {
            out.append(Step(mark: .pending, label: "Sampler picked up", value: ""))
        }
        let ms: Int64? = {
            if let s = j.startedTs, let f = j.finishedTs { return Int64(f.timeIntervalSince(s) * 1000) }
            return j.progress?.elapsedMs
        }()
        let took = ms.map(UsageText.duration) ?? ""
        switch j.state {
        case .queued, .running:
            out.append(Step(mark: .pending, label: "Scanned", value: took))
            out.append(Step(mark: .pending, label: "Result in", value: ""))
        case .done:
            out.append(Step(mark: .done, label: "Scanned", value: took))
            out.append(Step(mark: .done, label: "Result in", value: size(j.resultBytes)))
        case .failed:
            out.append(Step(mark: .failed, label: "Failed", value: j.finishedTs.map(time) ?? ""))
        case .cancelled:
            out.append(Step(mark: .failed, label: "Cancelled", value: j.finishedTs.map(time) ?? ""))
        case .expired:
            out.append(Step(mark: .failed, label: "Expired", value: j.finishedTs.map(time) ?? ""))
        }
        return out
    }

    /// One decimal below 10 MB, as a result is often 1 to 3 MB.
    static func size(_ b: Int64) -> String {
        (1_000_000..<10_000_000).contains(b) ? String(format: "%.1f MB", Double(b) / 1e6) : DiskSize.text(b)
    }

    static func time(_ d: Date) -> String {
        d.formatted(Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }
}

/// Remote mode: tells why the server does not scan the node, and how to
/// turn scans on. For a host that the app reaches over SSH, one button
/// sets both switches. Else step 2 gives the command for the host.
struct ScanOptInPanel: View {
    /// The `allowDiskScan` flag of the node.
    let nodeAllows: Bool
    /// The sampler switch: true or false when known, else nil.
    var hostAllows: Bool?
    /// The sampler refused the last scan.
    var samplerOff = false
    let host: String
    /// The message of the server or sampler, if any.
    let message: String?
    /// Sets the switches. Nil: the panel cannot.
    let flow: ScanAllowFlow?
    var onAllowed: () -> Void = {}
    let onScan: () -> Void

    /// The command for a host that the app cannot reach over SSH.
    static let hostCommand = SamplerSwitch.diskScan.command

    private var viaSSH: Bool { flow?.viaSSH == true }
    private var hostOn: Bool { hostAllows == true && !samplerOff }
    /// Step 2 (the command) shows only when the app cannot set the sampler switch.
    var showsHostStep: Bool { !viaSSH }
    var firstDone: Bool { nodeAllows && (!viaSSH || hostOn) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(nodeAllows ? "Disk scans are off on this host" : "Disk scans are off for this node")
                .font(.system(size: 18, weight: .bold))
            Text("A disk scan sends the names and sizes of the folders of the host to the server. Thus the server runs a scan only when you allow it in two places. The scan does not change files.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let message, !message.isEmpty {
                Text(message)
                    .font(.system(size: 13)).foregroundStyle(UsagePalette.warnFG)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            step(1, done: firstDone, title: "Allow disk scans for this node", text: firstText) {
                if !firstDone, let flow, viaSSH || !nodeAllows {
                    Button(buttonTitle(flow)) { allow(flow) }
                        .buttonStyle(UsagePrimaryButtonStyle())
                        .disabled(flow.busy)
                }
                if let progress = flow?.progress {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(progress).font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }
            }
            if showsHostStep {
                step(2, done: hostOn, title: "Turn on disk scans in the sampler",
                     text: "Run this command on the host. The sampler keeps the switch and restarts.") {
                    Text(verbatim: Self.hostCommand)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(UsagePalette.well, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            if let error = flow?.error {
                Text(error).font(.system(size: 13)).foregroundStyle(UsagePalette.dangerFG)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if firstDone, !showsHostStep || hostAllows != false {
                Button("Scan again", action: onScan).buttonStyle(UsagePrimaryButtonStyle())
            }
        }
        .padding(4)
    }

    private var firstText: String {
        guard viaSSH else {
            return "This sets “allowDiskScan” on the node in the server. You must be an admin of the server."
        }
        return "This sets “allowDiskScan” on the node in the server. Then Towertail turns on \(SamplerSwitch.diskScan.flag) in the sampler of \(host) over SSH. You must be an admin of the server."
    }

    private func buttonTitle(_ flow: ScanAllowFlow) -> String {
        if flow.busy { return "Saving…" }
        return nodeAllows ? "Turn on in the sampler" : "Allow disk scans"
    }

    private func allow(_ flow: ScanAllowFlow) {
        let hostOnly = nodeAllows
        Task {
            do {
                if hostOnly { try await flow.allowOnHost() } else { try await flow.allow() }
                onAllowed()
            } catch {
                // The flow shows the error.
            }
        }
    }

    private func step<Accessory: View>(_ n: Int, done: Bool, title: String, text: String,
                                       @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(done ? "✓" : "\(n)")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(done ? UsagePalette.okGreen : .primary)
                .frame(width: 22, height: 22)
                .background(UsagePalette.well, in: Circle())
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(text).font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                accessory()
            }
        }
    }
}
