import SwiftUI

/// The state of a signed order in the plan sheet: the passkey signature,
/// the host, and the result.
struct CleanupOrderStatus: View {
    let order: CleanupOrder
    let now: Date

    var body: some View {
        let (bg, border, fg) = colors
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(fg)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(order.statusText(now: now))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(fg)
                    .fixedSize(horizontal: false, vertical: true)
                if !order.resultCounts.isEmpty {
                    Text(order.resultCounts).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Text(detail)
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(bg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(border))
    }

    /// "order 7c1e2a90… · signed by fritz MacBook · 4 items"
    private var detail: String {
        var parts = ["order \(order.hash.isEmpty ? String(order.id.uuidString.lowercased().prefix(8)) : String(order.hash.prefix(8)))…"]
        let names = order.approvals.map(\.name).filter { !$0.isEmpty }
        if !names.isEmpty { parts.append("signed by \(names.joined(separator: ", "))") }
        parts.append("\(order.items.count) \(order.items.count == 1 ? "item" : "items")")
        return parts.joined(separator: " · ")
    }

    private var icon: String {
        switch order.state {
        case .awaitingSignature: return "person.badge.key"
        case .approved: return "clock"
        case .done: return "checkmark.circle.fill"
        case .refused: return "xmark.octagon.fill"
        case .expired, .unknown: return "hourglass"
        }
    }

    private var colors: (Color, Color, Color) {
        switch order.state {
        case .awaitingSignature, .approved: return (UsagePalette.infoBG, UsagePalette.infoBorder, UsagePalette.infoFG)
        case .done: return (UsagePalette.safeChipBG, UsagePalette.okGreen.opacity(0.5), UsagePalette.okGreen)
        case .refused: return (UsagePalette.dangerBG, UsagePalette.dangerBorder, UsagePalette.dangerFG)
        case .expired, .unknown: return (UsagePalette.well, UsagePalette.border, Color.secondary)
        }
    }
}

/// The state of an order as a small chip, for the plan list.
struct CleanupOrderStateChip: View {
    let state: CleanupOrderState

    var body: some View {
        let (bg, fg): (Color, Color) = switch state {
        case .awaitingSignature, .approved: (UsagePalette.infoBG, UsagePalette.infoFG)
        case .done: (UsagePalette.safeChipBG, UsagePalette.safeChipFG)
        case .refused: (UsagePalette.dangerBG, UsagePalette.dangerFG)
        case .expired, .unknown: (UsagePalette.well, Color.secondary)
        }
        Text(state.label)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(bg, in: RoundedRectangle(cornerRadius: 5))
            .foregroundStyle(fg)
    }
}

/// One line when the host cannot run an order: the reason, the command
/// for the host, and the admin switch of the web.
struct CleanupPolicyLine: View {
    let block: CleanupPolicyBlock
    let host: String
    /// Opens the setup. Nil: the line offers no setup.
    var setUp: (() -> Void)?

    private var offersSetup: Bool { block.canSetUp && setUp != nil }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if !offersSetup {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(UsagePalette.warnFG)
            }
            text
                .font(.system(size: 11))
                .foregroundStyle(offersSetup ? UsagePalette.infoFG : UsagePalette.warnText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            if offersSetup, let setUp {
                Button("Set up cleanup", action: setUp)
                    .buttonStyle(UsageAccentButtonStyle(height: 26))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(offersSetup ? UsagePalette.infoBG : UsagePalette.warnBG, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7)
            .stroke(offersSetup ? UsagePalette.infoBorder : UsagePalette.warnBorder))
    }

    private var text: Text {
        if offersSetup {
            return Text("Cleanup is off on \(host).").fontWeight(.semibold)
                + Text(" Set it up to approve cleanups from Towertail.")
        }
        var t = Text(block.headline).fontWeight(.semibold)
        if block.needsAdmin { t = t + Text(" " + CleanupPolicyBlock.adminText) }
        return t
    }
}

/// The result of one item on the host, under the item in the plan sheet.
struct CleanupItemResultLine: View {
    let result: CleanupItemResult

    var body: some View {
        let (text, color): (String, Color) = switch result.state {
        case CleanupItemResult.deleted: ("deleted · freed \(DiskSize.text(result.freedBytes))", UsagePalette.okGreen)
        case CleanupItemResult.skipped: ("skipped: \(result.reason ?? "no reason")", UsagePalette.reviewChipFG)
        case CleanupItemResult.failed: ("failed: \(result.reason ?? "no reason")", UsagePalette.dangerFG)
        default: ("\(result.state): \(result.reason ?? "")", Color.secondary)
        }
        Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(color)
            .lineLimit(2)
    }
}
