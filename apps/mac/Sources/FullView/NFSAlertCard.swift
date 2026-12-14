import SwiftUI

/// One open NFS alert of a host, from the local tracker or from the cloud.
struct NFSAlertRow: Identifiable, Equatable {
    let source: String
    var tint: ThresholdTint
    var since: Date?
    var mountsPerH: Int?
    var resetsPerH: Int?
    var snoozed = false
    /// The cloud alert. Nil for a local or SSH host.
    var cloudID: UUID? = nil

    var id: String { source }
}

/// The alert "NFS server drops connections" with the steps for the source.
/// "Restart OrbStack" shows only on this Mac.
struct NFSAlertCard: View {
    let alert: NFSAlertRow
    /// True when the host is this Mac.
    var canRestart = false
    var canSnooze = true
    var control = OrbStackControl()
    var onSnooze: () -> Void = {}

    @State private var confirming = false
    @State private var restarting = false
    @State private var restarted = false
    @State private var copied = false
    @State private var error: String?

    private var steps: [NFSStep] { NFSSteps.steps(for: alert.source) }
    private var isOrbStack: Bool { alert.source == "OrbStack" }
    private var showRestart: Bool { canRestart && isOrbStack && control.isInstalled }
    private var commands: String { NFSSteps.commands(for: alert.source) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("NFS server drops connections").font(.system(size: 17, weight: .semibold))
                    pill(alert.tint == .critical ? "critical" : "warn",
                         fill: alert.tint.color, text: alert.tint == .critical ? .white : .black)
                    pill("source: \(alert.source)", fill: WB.bg, text: .primary, stroke: WB.border)
                    Spacer(minLength: 0)
                }
                Text(description).font(.system(size: 13)).foregroundStyle(WB.muted)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                HStack(spacing: 10) {
                    Text("\(i + 1)").font(.system(size: 13, weight: .semibold)).frame(width: 18, alignment: .leading)
                    Text(step.text).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
                    if let command = step.command {
                        Text(verbatim: command).font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(WB.bg, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(WB.border, lineWidth: 1))
                    }
                }
                .healthRow()
            }
            actions.healthRow()
        }
        .wbCard()
        .confirmationDialog("Restart OrbStack?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Restart OrbStack", role: .destructive) { restart() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This stops all containers and machines in OrbStack for a short time. Save your work first.")
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if showRestart {
                Button {
                    confirming = true
                } label: {
                    HStack(spacing: 6) {
                        if restarting { ProgressView().controlSize(.small) }
                        Text(restarting ? "Restarting OrbStack" : "Restart OrbStack")
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(light: 0xffffff, dark: 0x1c1c1e))
                .padding(.horizontal, 10).padding(.vertical, 3)
                .background(Color(light: 0x1c1c1e, dark: 0xf2f2f7).opacity(restarting ? 0.6 : 1), in: RoundedRectangle(cornerRadius: 6))
                .disabled(restarting)
            }
            if !commands.isEmpty {
                Button(copied ? "Copied" : "Copy commands") {
                    Pasteboard.copy(commands)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                }
            }
            if canSnooze {
                Button(alert.snoozed ? "Snoozed" : "Snooze 1 h", action: onSnooze).disabled(alert.snoozed)
            }
            Spacer(minLength: 8)
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(ThresholdTint.critical.color).lineLimit(2)
            } else if restarted {
                Text("OrbStack restarted. The alert closes when the resets stop.")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
            }
        }
        .controlSize(.regular)
    }

    private func restart() {
        restarting = true
        restarted = false
        error = nil
        Task {
            do {
                try await control.restart()
                restarted = true
            } catch {
                self.error = "Restart failed: \(error.localizedDescription)"
            }
            restarting = false
        }
    }

    private var description: String {
        let lead = isOrbStack
            ? "The source is OrbStack, because the mounts have the device name OrbStack:. "
            : "The NFS server \(alert.source) drops its connections. "
        var rates: [String] = []
        if let m = alert.mountsPerH { rates.append("\(HealthStatus.count(m)) mounts") }
        if let r = alert.resetsPerH { rates.append("\(HealthStatus.count(r)) connection resets") }
        let since = alert.since.map { "Since \($0.formatted(date: .omitted, time: .shortened)), about " } ?? "About "
        let rate = rates.isEmpty ? "" : since + rates.joined(separator: " and ") + " each hour. "
        let tail = isOrbStack
            ? "Each reset and remount is a chance to hit a race in the macOS NFS client. That race can crash the Mac."
            : "Each reset and remount adds load and can hang the apps that use the share."
        return lead + rate + tail
    }

    private func pill(_ text: String, fill: Color, text color: Color, stroke: Color? = nil) -> some View {
        Text(text).font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(fill, in: Capsule())
            .overlay(Capsule().stroke(stroke ?? .clear, lineWidth: 1))
    }
}
