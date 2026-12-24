import SwiftUI

/// The cleanup plans of a remote host, in the footer of the cleanup list.
/// A plan deletes nothing. An admin approves it later on a device.
struct CleanupPlansList: View {
    @Bindable var model: CleanupPlansModel
    let hostLabel: String
    let node: Node
    /// Scans again, after a sampler update.
    let rescan: @MainActor () -> Void
    /// The recommendations of the last scan, for the folders of the setup.
    let recs: [DiskRec]
    @Environment(CloudInstaller.self) private var installer: CloudInstaller?
    @State private var setup: CleanupSetupModel?

    /// Rows that show before "Show all".
    static let shortCount = 2
    @State private var showAll = false

    var body: some View {
        Group {
            if model.available {
                content
            }
        }
        .sheet(item: $setup, onDismiss: { Task { await model.loadPolicy() } }) { CleanupSetupSheet(model: $0) }
        .task(id: model.nodeID) { await model.load() }
        .task(id: model.nodeID) { await model.watch() }
        .sheet(isPresented: Binding(get: { model.review != nil }, set: { if !$0 { model.close() } })) {
            CleanupPlanSheet(model: model, hostLabel: hostLabel, setUp: setUp.map { start in
                { model.close(); start() }
            })
        }
    }

    private var setUp: (() -> Void)? {
        guard let installer else { return nil }
        return { setup = model.cleanupSetup(node: node, recs: recs, installer: installer) }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Cleanup plans").font(.system(size: 13, weight: .bold))
                let n = model.pending.count
                if n > 0 {
                    Text("\(n) \(n == 1 ? "waits" : "wait") for approval")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(UsagePalette.accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(UsagePalette.accent)
                }
                Spacer()
                if !model.planLimit {
                    Button("Make a plan…") { Task { await model.newDraft() } }
                        .buttonStyle(UsageSecondaryButtonStyle())
                        .fixedSize()
                        .disabled(model.busy)
                        .help("Make a plan from the newest full scan. You check the items before you ask for approval.")
                }
            }
            if let block = model.policy?.block, !model.planLimit {
                CleanupPolicyLine(block: block, host: hostLabel, setUp: setUp)
            }
            if model.planLimit {
                Text(CleanupPlanError.planLimit.errorDescription ?? "")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else if model.loaded && model.plans.isEmpty {
                Text("No plans yet.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                let rows = showAll ? model.plans : Array(model.plans.prefix(Self.shortCount))
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { i, plan in
                        if i > 0 { Rectangle().fill(UsagePalette.rowLine).frame(height: 1) }
                        row(plan)
                    }
                }
                .background(UsagePalette.script, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(UsagePalette.border))
                if model.plans.count > Self.shortCount {
                    Button(showAll ? "Show fewer" : "Show all \(model.plans.count)") { showAll.toggle() }
                        .buttonStyle(.link).font(.system(size: 11))
                }
            }
            if let error = model.error, model.review == nil {
                Text(error).font(.system(size: 11)).foregroundStyle(UsagePalette.reviewChipFG)
            }
            if model.needsNewSampler {
                UpdateSamplerCard(node: node) { rescan() }
            }
        }
    }

    private func row(_ plan: CleanupPlan) -> some View {
        Button { model.show(plan) } label: {
            HStack(spacing: 8) {
                CleanupPlanStateChip(state: plan.state)
                if plan.state == .pending, let order = model.order(for: plan) {
                    CleanupOrderStateChip(state: order.state)
                }
                Text(DiskSize.text(plan.totalBytes)).font(.system(size: 12, weight: .semibold, design: .monospaced))
                Text("· \(plan.items.count) \(plan.items.count == 1 ? "item" : "items")")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(CleanupPlanText.when(plan, order: model.order(for: plan), now: model.now()))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show the items of this plan")
    }
}

/// The review of one plan: a draft to ask for approval, or a stored plan.
struct CleanupPlanSheet: View {
    @Bindable var model: CleanupPlansModel
    let hostLabel: String
    var setUp: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let r = model.review {
                header(r)
                Divider()
                summary(r)
                items(r)
                Divider()
                actions(r)
            }
        }
        .frame(width: 580)
        .background(UsagePalette.card)
        .task(id: model.review?.plan.id) {
            if let plan = model.review?.plan, plan.id != nil { await model.refresh(for: plan) }
        }
    }

    private func header(_ r: CleanupPlanReview) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Cleanup plan for \(hostLabel)").font(.system(size: 15, weight: .bold))
            Spacer()
            Text(CleanupPlanText.made(r.plan, now: model.now()))
                .font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(EdgeInsets(top: 14, leading: 18, bottom: 12, trailing: 18))
    }

    private func summary(_ r: CleanupPlanReview) -> some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                Text(r.isDraft ? "Selected" : "In the plan").font(.system(size: 12)).foregroundStyle(.secondary)
                Text(DiskSize.text(r.totalBytes)).font(.system(size: 34, weight: .semibold, design: .monospaced))
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                if !r.isDraft { CleanupPlanStateChip(state: r.plan.state) }
                Text(countText(r)).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(EdgeInsets(top: 14, leading: 18, bottom: 6, trailing: 18))
    }

    private func countText(_ r: CleanupPlanReview) -> String {
        var s = "\(r.selectedItems.count) of \(r.plan.items.count) items"
        if r.blockedCount > 0 { s += " · \(r.blockedCount) blocked" }
        return s
    }

    private func items(_ r: CleanupPlanReview) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(r.plan.items) { item in itemRow(item, r) }
                if !r.plan.skipped.isEmpty {
                    Text("Not in the plan")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(EdgeInsets(top: 12, leading: 8, bottom: 4, trailing: 8))
                    ForEach(Array(r.plan.skipped.enumerated()), id: \.offset) { _, skip in skipRow(skip) }
                }
            }
            .padding(EdgeInsets(top: 4, leading: 10, bottom: 8, trailing: 10))
        }
        .frame(minHeight: 140, maxHeight: 380)
    }

    private func itemRow(_ item: CleanupPlanItem, _ r: CleanupPlanReview) -> some View {
        let canToggle = r.canToggle(item)
        return HStack(alignment: .top, spacing: 10) {
            // A plan with an order shows the items of the order.
            let ordered = model.order(for: r.plan).map { o in o.items.contains { $0.id == item.id } }
            Toggle("", isOn: Binding(get: { ordered ?? r.isOn(item) }, set: { _ in model.toggle(item.id) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .tint(UsagePalette.accent)
                .disabled(!canToggle || model.busy)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.label.isEmpty ? item.id : item.label).font(.system(size: 13, weight: .semibold))
                    CleanupPlanTag(group: item.group)
                }
                Text(CleanupPlanText.detail(item))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                if let blocked = item.blocked {
                    Text(blocked).font(.system(size: 11)).foregroundStyle(UsagePalette.reviewChipFG)
                }
                if let result = model.order(for: r.plan)?.report?.result(for: item.id) {
                    CleanupItemResultLine(result: result)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { if canToggle && !model.busy { model.toggle(item.id) } }
            Text(DiskSize.text(item.bytes)).font(.system(size: 13, weight: .semibold, design: .monospaced))
                .padding(.top, 1)
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .opacity(item.blocked == nil ? 1 : 0.55)
    }

    private func skipRow(_ skip: CleanupPlanSkip) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(skip.label).font(.system(size: 12))
                Text(skip.reasonText).font(.system(size: 11)).foregroundStyle(UsagePalette.reviewChipFG)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(DiskSize.text(skip.bytes)).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .padding(.leading, 28)
        .opacity(0.8)
    }

    @ViewBuilder
    private func actions(_ r: CleanupPlanReview) -> some View {
        let order = model.order(for: r.plan)
        let canApprove = model.canApprove(r.plan)
        let block = r.plan.state == .pending ? model.policy?.block : nil
        VStack(alignment: .leading, spacing: 10) {
            if let order {
                CleanupOrderStatus(order: order, now: model.now())
            }
            if let block {
                CleanupPolicyLine(block: block, host: hostLabel, setUp: setUp)
            }
            if canApprove, let url = model.approveURL(r.plan) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Label("Approve in browser", systemImage: "arrow.up.forward.app")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(UsageAccentButtonStyle(height: 38))
                .disabled(model.busy || block != nil)
                .help("Opens the plan in the web app. You check the items and sign the order with a passkey there.")
                Text("You approve with a passkey in the browser. Nothing is deleted until then.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            if r.isDraft && !r.digestMatches {
                Text("The plan of the server does not match its items. Make the plan again.")
                    .font(.system(size: 12)).foregroundStyle(UsagePalette.dangerFG)
            }
            if let text = model.requested {
                Text(text).font(.system(size: 12)).foregroundStyle(UsagePalette.okGreen)
            }
            if let error = model.error {
                Text(error).font(.system(size: 12)).foregroundStyle(UsagePalette.reviewChipFG)
            }
            HStack(spacing: 8) {
                if r.plan.state == .pending {
                    Button("Dismiss plan") { Task { await model.dismiss(r.plan) } }
                        .buttonStyle(UsageDangerButtonStyle())
                        .disabled(model.busy)
                }
                Spacer()
                Button(r.isDraft ? "Cancel" : "Close") { model.close() }
                    .buttonStyle(UsageSecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                if r.isDraft {
                    Button("Ask for approval") { Task { await model.requestApproval() } }
                        .buttonStyle(UsageAccentButtonStyle())
                        .disabled(!r.canRequest || model.busy)
                        .help("Stores the plan. An admin approves it on a device.")
                }
            }
            Text(footnote(r, approve: canApprove))
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(EdgeInsets(top: 12, leading: 18, bottom: 16, trailing: 18))
        .background(UsagePalette.footer)
    }

    /// With "Approve in browser", the line under the button tells what deletes.
    private func footnote(_ r: CleanupPlanReview, approve: Bool) -> String {
        let digest = r.isDraft ? r.requestDigest : r.plan.digest
        guard r.isDraft || r.plan.state == .pending else { return "Digest \(digest.prefix(16))…" }
        var lines: [String] = []
        if r.isDraft && r.selectedItems.isEmpty {
            lines.append("Select at least one item.")
        } else if !approve {
            lines.append("Nothing is deleted until an admin approves on a device.")
        }
        if r.plan.state == .pending, let exp = r.plan.expiresTs {
            lines.append("The plan expires \(CleanupPlanText.left(exp, now: model.now())).")
        }
        return lines.joined(separator: " ") + "\nDigest \(digest.prefix(16))…"
    }
}

/// The state of a plan as a small chip.
struct CleanupPlanStateChip: View {
    let state: CleanupPlanState

    var body: some View {
        let (bg, fg): (Color, Color) = switch state {
        case .pending: (UsagePalette.accent.opacity(0.18), UsagePalette.accent)
        case .ordered, .done: (UsagePalette.safeChipBG, UsagePalette.safeChipFG)
        case .draft: (UsagePalette.infoBG, UsagePalette.infoFG)
        default: (UsagePalette.well, Color.secondary)
        }
        Text(state.label)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(bg, in: RoundedRectangle(cornerRadius: 5))
            .foregroundStyle(fg)
    }
}

/// The outline tag of the group: safe or review.
private struct CleanupPlanTag: View {
    let group: String

    var body: some View {
        if group == DiskRecGroup.safe.rawValue || group == DiskRecGroup.review.rawValue {
            let safe = group == DiskRecGroup.safe.rawValue
            let tint = safe ? UsagePalette.okGreen : UsagePalette.reviewChipFG
            Text(group)
                .font(.system(size: 10, design: .monospaced))
                .padding(.horizontal, 5).padding(.vertical, 0.5)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(tint))
                .foregroundStyle(tint)
        }
    }
}

enum CleanupPlanText {
    /// The second line of an item: the path, or the known action of a tool.
    static func detail(_ item: CleanupPlanItem) -> String {
        item.isToolAction ? "known action \(item.action) · \(item.displayPath)" : item.displayPath
    }

    /// The right side of a list row. A done order gives the freed bytes.
    static func when(_ plan: CleanupPlan, order: CleanupOrder? = nil, now: Date) -> String {
        if let order, order.state == .done, let report = order.report {
            return "freed \(DiskSize.text(report.freedBytes))"
        }
        switch plan.state {
        case .pending:
            if let exp = plan.expiresTs { return "expires \(left(exp, now: now))" }
        case .draft:
            return "from the scan of \(UsageText.ago(plan.scanFinishedTs, now: now))"
        default:
            break
        }
        let at = plan.updatedTs ?? plan.createdTs ?? plan.scanFinishedTs
        return UsageText.ago(at, now: now)
    }

    /// "made 09:12 by the AI", or for a draft "from the scan of today 09:12".
    static func made(_ plan: CleanupPlan, now: Date) -> String {
        guard plan.state != .draft, let created = plan.createdTs else {
            return "from the scan of \(UsageText.when(plan.scanFinishedTs, now: now))"
        }
        return "made \(UsageText.when(created, now: now)) by \(plan.sourceText)"
    }

    /// "in 6 days", "in 5 h", "in 20 min" or "now".
    static func left(_ d: Date, now: Date) -> String {
        let s = Int(d.timeIntervalSince(now))
        if s < 60 { return "now" }
        if s < 3_600 { return "in \(s / 60) min" }
        if s < 86_400 { return "in \(s / 3_600) h" }
        let days = s / 86_400
        return days == 1 ? "in 1 day" : "in \(days) days"
    }
}
