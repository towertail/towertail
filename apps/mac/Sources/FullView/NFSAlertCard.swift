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
/// The OrbStack steps have a button. Each one asks first.
struct NFSAlertCard: View {
    let alert: NFSAlertRow
    /// The host that the buttons change. Nil shows no button.
    var node: Node? = nil
    var canSnooze = true
    var onSnooze: () -> Void = {}

    @State private var action: HostActionModel?

    private var steps: [String] { NFSSteps.steps(for: alert.source) }
    private var isOrbStack: Bool { alert.source == "OrbStack" }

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
                    Text(step).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
                    if isOrbStack, let node {
                        if i == 0 {
                            Button("Restart OrbStack") { action = .restartOrbStack(on: node) }
                                .buttonStyle(UsagePrimaryButtonStyle())
                        } else {
                            Button("Update OrbStack") { action = .updateOrbStack(on: node) }
                                .buttonStyle(UsageSecondaryButtonStyle())
                        }
                    }
                }
                .healthRow()
            }
            if canSnooze {
                HStack {
                    Button(alert.snoozed ? "Snoozed" : "Snooze 1 h", action: onSnooze).disabled(alert.snoozed)
                    Spacer()
                }
                .controlSize(.regular)
                .healthRow()
            }
        }
        .wbCard()
        .sheet(item: $action) { HostActionSheet(model: $0) }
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
