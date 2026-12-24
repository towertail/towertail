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
