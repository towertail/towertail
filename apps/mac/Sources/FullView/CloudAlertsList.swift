import AppKit
import SwiftUI

/// The cloud alerts of one host: state filters with counts, the rows with
/// ack and snooze, the bulk bar and the detail of a row.
struct CloudAlertsList: View {
    @Bindable var model: CloudAlertsModel
    /// False for a viewer: the list shows no action.
    let canAct: Bool
    var onProcesses: (CloudAlert) -> Void = { _ in }
    var onEditRule: () -> Void = {}

    static let snoozeChoices: [(String, TimeInterval)] = [("1 hour", 3_600), ("4 hours", 4 * 3_600), ("1 day", 86_400)]

    private enum Col {
        static let check: CGFloat = 22
        static let value: CGFloat = 130
        static let since: CGFloat = 120
        static let state: CGFloat = 170
        static let actions: CGFloat = 190
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            VStack(spacing: 0) {
                header
                if let error = model.error {
                    Text(error)
                        .font(.system(size: 12)).foregroundStyle(ThresholdTint.critical.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.bottom, 8)
                }
                if !model.loaded {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(26)
                } else if model.visible.isEmpty {
                    empty
                } else {
                    table
                }
                if canAct, !model.selected.isEmpty { bulkBar }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .wbCard()
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            WBSegments(
                items: CloudAlertFilter.allCases, selection: $model.filter,
                label: { "\($0.displayName) \(model.counts[$0])" }, uppercase: true
            )
            Spacer(minLength: 8)
            if !canAct {
                Text("View only").font(.system(size: 11, design: .monospaced)).foregroundStyle(WB.faint)
                    .help("Your role can see the alerts but cannot ack or snooze them.")
            }
            KLabel(model.partial ? "Last \(CloudAlertsModel.days) days · newest" : "Last \(CloudAlertsModel.days) days")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    // MARK: Table

    private var table: some View {
        VStack(spacing: 0) {
            Divider().overlay(WB.border)
            HStack(spacing: 10) {
                Group {
                    if canAct, !model.actionable.isEmpty {
                        checkbox(on: model.allSelected) { model.toggleAll() }.help("Select all")
                    } else {
                        Color.clear.frame(height: 1)
                    }
                }
                .frame(width: Col.check)
                Color.clear.frame(width: 8, height: 1)
                KLabel("Alert").frame(maxWidth: .infinity, alignment: .leading)
                KLabel("Value").frame(width: Col.value, alignment: .leading)
                KLabel("Since").frame(width: Col.since, alignment: .leading)
                KLabel("State").frame(width: Col.state, alignment: .leading)
                Color.clear.frame(width: Col.actions, height: 1)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.visible) { a in
                        Divider().overlay(WB.border)
                        row(a)
                        if model.expanded == a.id {
                            Divider().overlay(WB.border)
                            detail(a)
                        }
                    }
                }
            }
        }
    }

    private func row(_ a: CloudAlert) -> some View {
        let now = model.now()
        let state = a.state(at: now)
        let picked = model.selected.contains(a.id)
        return HStack(spacing: 10) {
            Group {
                if canAct, state != .resolved {
                    checkbox(on: picked) { model.toggle(a.id) }
                } else {
                    Color.clear.frame(height: 1)
                }
            }
            .frame(width: Col.check)
            Circle().fill(a.worst.color).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(a.title(now: now)).font(.system(size: 13)).lineLimit(1)
                Text(a.detail).font(.system(size: 11)).foregroundStyle(WB.faint).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            valueText(a, state: state).frame(width: Col.value, alignment: .leading)
            Text(sinceText(a, state: state, now: now))
                .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.muted)
                .frame(width: Col.since, alignment: .leading)
            stateChip(a, state: state, now: now).frame(width: Col.state, alignment: .leading)
            actions(a, state: state).frame(width: Col.actions, alignment: .trailing)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(picked ? WB.info.opacity(0.12) : (model.expanded == a.id ? WB.hover : .clear))
        .contentShape(Rectangle())
        .onTapGesture { Task { await model.toggleDetail(a.id) } }
        .help("Show the timeline of this alert")
    }

    private func checkbox(on: Bool, action: @escaping () -> Void) -> some View {
        Toggle("", isOn: Binding(get: { on }, set: { _ in action() }))
            .toggleStyle(.checkbox).labelsHidden()
    }

    private func valueText(_ a: CloudAlert, state: CloudAlertState) -> some View {
        let now = state == .resolved ? nil : a.valueText
        let peak = a.peak != nil && a.peakText != now ? a.peakText : nil
        return HStack(spacing: 4) {
            if let now { Text(now).foregroundStyle(.primary) }
            if let peak { Text("peak \(peak)").foregroundStyle(WB.faint) }
            if now == nil, peak == nil { Text("–").foregroundStyle(WB.faint) }
        }
        .font(.system(size: 12, design: .monospaced)).lineLimit(1)
    }

    private func sinceText(_ a: CloudAlert, state: CloudAlertState, now: Date) -> String {
        guard let start = a.startDate else { return "–" }
        if let end = a.end { return ShortDuration.long(end.timeIntervalSince(start)) }
        return ShortDuration.long(now.timeIntervalSince(start)) + " ago"
    }

    private func stateChip(_ a: CloudAlert, state: CloudAlertState, now: Date) -> some View {
        let (text, color): (String, Color) = {
            switch state {
            case .open: return ("open", ThresholdTint.critical.color)
            case .acked: return ("acked", WB.info)
            case .snoozed:
                let left = a.snoozedUntil.map { ShortDuration.long($0.timeIntervalSince(now)) } ?? ""
                return ("snoozed · \(left) left", WB.pin)
            case .resolved: return ("resolved", WB.muted)
            }
        }()
        return Text(text)
            .font(.system(size: 11, design: .monospaced)).foregroundStyle(color).lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(state == .resolved ? WB.border : color.opacity(0.6), lineWidth: 1))
    }

    @ViewBuilder
    private func actions(_ a: CloudAlert, state: CloudAlertState) -> some View {
        HStack(spacing: 6) {
            if state == .resolved {
                webButton(a)
            } else if canAct {
                if state != .acked {
                    Button("Ack") { Task { await model.ack([a.id]) } }
                        .help("Stop the notifications of this alert")
                }
                snoozeMenu("Snooze…", ending: state == .snoozed) { secs in
                    Task {
                        if let secs { await model.snooze([a.id], for: secs) } else { await model.endSnooze([a.id]) }
                    }
                }
            }
        }
        .buttonStyle(WBButtonStyle())
        .disabled(model.busy)
    }

    /// `nil` ends the snooze.
    private func snoozeMenu(_ title: String, ending: Bool, pick: @escaping (TimeInterval?) -> Void) -> some View {
        Menu(title) {
            ForEach(Self.snoozeChoices, id: \.0) { c in Button(c.0) { pick(c.1) } }
            if ending {
                Divider()
                Button("End snooze") { pick(nil) }
            }
        }
        .menuStyle(.borderlessButton)
        .font(.system(size: 12))
        .fixedSize()
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(WB.hover, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(WB.border, lineWidth: 1))
    }

    private func webButton(_ a: CloudAlert) -> some View {
        Button("Open on web") {
            if let url = model.webURL(for: a) { NSWorkspace.shared.open(url) }
        }
        .disabled(model.webURL(for: a) == nil)
        .help("Show the full alert page on the web")
    }

    // MARK: Detail

    private func detail(_ a: CloudAlert) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            KLabel("Timeline")
            if let pts = model.series[a.id], pts.count > 1, let first = pts.first?.t, let last = pts.last?.t {
                let lo = pts.map(\.v).min() ?? 0, hi = pts.map(\.v).max() ?? 1
                let pad = max((hi - lo) * 0.1, abs(hi) * 0.01, 0.001)
                CanvasSparkline(
                    samples: pts, tint: a.worst.color, warn: nil,
                    windowSeconds: max(60, last.timeIntervalSince(first)), yDomain: (lo - pad)...(hi + pad), height: 46,
                    showsArea: false, xDomain: first...last
                )
            }
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(timeline(a).enumerated()), id: \.offset) { _, l in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(ShortDuration.long(model.now().timeIntervalSince(l.ts)) + " ago")
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.muted)
                            .frame(width: 100, alignment: .leading)
                        Text(Self.describe(l, title: a.title(now: model.now()))).font(.system(size: 12.5))
                    }
                }
            }
            HStack(spacing: 8) {
                webButton(a)
                Button("Open in Processes") { onProcesses(a) }
                    .help("Show the processes of the host")
                Button("Edit rule") { onEditRule() }
                    .help("Open the alert rules of this host")
            }
            .buttonStyle(WBButtonStyle())
            .padding(.top, 2)
        }
        .padding(EdgeInsets(top: 12, leading: 46, bottom: 14, trailing: 14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WB.bg)
    }

    /// The timeline of the server, or the times of the row until it loads.
    private func timeline(_ a: CloudAlert) -> [CloudAlertLine] {
        if let lines = model.details[a.id]?.timeline, !lines.isEmpty { return lines }
        var out: [CloudAlertLine] = []
        if let start = a.startDate { out.append(CloudAlertLine(ts: start, kind: "opened", tint: a.tint)) }
        if let at = a.ackedAt { out.append(CloudAlertLine(ts: at, kind: "acked")) }
        if let end = a.end { out.append(CloudAlertLine(ts: end, kind: "recovered")) }
        return out
    }

    static func describe(_ l: CloudAlertLine, title: String) -> String {
        switch l.kind {
        case "opened": return "Opened · \(l.text ?? title)"
        case "changed": return "Changed · \(l.text ?? l.tint.map { "now \($0)" } ?? "")"
        case "notified": return "Notified\(l.text.map { " · \($0)" } ?? "")"
        case "escalated": return "Escalated\(l.text.map { " · \($0)" } ?? "")"
        case "acked": return "Acked · notifications stopped"
        case "unacked": return "Ack removed"
        case "snoozed":
            return "Snoozed" + (l.until.map { " until \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "")
        case "unsnoozed": return "Snooze ended"
        case "recovered": return "Recovered · \(l.text ?? "back under the limit")"
        case "closed": return "Closed\(l.text.map { " · \($0)" } ?? "")"
        default: return l.kind.capitalized
        }
    }

    // MARK: Empty and bulk

    private var empty: some View {
        VStack(spacing: 4) {
            Text(emptyTitle).font(.system(size: 15))
            if let closed = model.lastClosed {
                Text("The last alert closed \(ShortDuration.long(model.now().timeIntervalSince(closed))) ago. Rules and limits are in Settings.")
                    .font(.system(size: 12)).foregroundStyle(WB.muted)
            } else {
                Text("No alert in the last \(CloudAlertsModel.days) days. Rules and limits are in Settings.")
                    .font(.system(size: 12)).foregroundStyle(WB.muted)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .overlay(alignment: .top) { Divider().overlay(WB.border) }
    }

    private var emptyTitle: String {
        switch model.filter {
        case .open: return "No open alert on this host."
        case .action: return "No alert needs action."
        case .resolved: return "No resolved alert in the last \(CloudAlertsModel.days) days."
        case .all: return "No alert in the last \(CloudAlertsModel.days) days."
        }
    }

    private var bulkBar: some View {
        let ids = Array(model.selected)
        return HStack(spacing: 8) {
            Text("\(ids.count) selected").font(.system(size: 13, weight: .semibold))
            Spacer()
            Button("Ack all") { Task { await model.ack(ids) } }
            snoozeMenu("Snooze all…", ending: false) { secs in
                Task { if let secs { await model.snooze(ids, for: secs) } }
            }
            Button("Clear") { model.clearSelection() }
        }
        .buttonStyle(WBButtonStyle())
        .disabled(model.busy)
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(WB.info.opacity(0.09))
        .overlay(alignment: .top) { Divider().overlay(WB.border) }
    }
}

/// A small button in the look of the workbench.
struct WBButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Look(configuration: configuration)
    }

    private struct Look: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 12))
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(WB.hover, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(WB.border, lineWidth: 1))
                .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
                .contentShape(Rectangle())
        }
    }
}
