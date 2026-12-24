import SwiftUI

/// The setup of cleanup or web stops: the approval, then the passkey check.
struct CleanupSetupSheet: View {
    @Bindable var model: CleanupSetupModel
    @Environment(\.dismiss) private var dismiss

    private var host: String { model.action.node.displayName }

    var body: some View {
        VStack(spacing: 0) {
            if let pairing = model.pairing {
                card { step2(pairing) }
            } else if model.goal == .cleanup, model.action.phase == .ask {
                card { step1 }
            } else {
                HostActionSheet(model: model.action)
            }
        }
        .task(id: model.pairing) { await model.waitForKey() }
        .onDisappear { Task { await model.cancel() } }
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14, content: content)
            .padding(20)
            .frame(width: 480)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var step1: some View {
        title(model.action.copy.title)
        message(model.action.copy.text)
        if model.folders.isEmpty {
            message("Scan the host first. The folders come from the last scan.")
        } else {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach($model.folders) { $folder in
                        Toggle(isOn: $folder.on) {
                            HStack {
                                Text(folder.path).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(folder.bytes.map(DiskSize.text) ?? "").foregroundStyle(WB.muted)
                            }
                            .font(.system(size: 12, design: .monospaced))
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
            }
            .frame(maxHeight: 200)
            .fixedSize(horizontal: false, vertical: true)
            .background(UsagePalette.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(UsagePalette.border))
        }
        HStack {
            Text("Largest cleanup")
            Spacer()
            Text(DiskSize.text(model.maxBytes)).font(.system(size: 13, design: .monospaced))
        }
        .font(.system(size: 13))
        HostDetails(text: model.details)
        HStack(spacing: 8) {
            Spacer()
            secondary("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            primary(model.action.copy.approve) { Task { await model.action.approve() } }
                .disabled(!model.canApprove)
        }
    }

    @ViewBuilder private func step2(_ pairing: CleanupSetupModel.Pairing) -> some View {
        switch pairing {
        case .waiting:
            passkeyQuestion(fingerprint: nil)
        case .compare(_, let fingerprint):
            passkeyQuestion(fingerprint: fingerprint)
        case .saving:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                title(model.action.copy.running)
            }
        case .done(let needsAdmin):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle").foregroundStyle(ThresholdTint.nominal.color)
                title(model.goal == .cleanup ? "Cleanup is set up on \(host)" : "Web stops are on for \(host)")
            }
            if needsAdmin { message(CleanupPolicyBlock.adminText) }
            closeRow
        case .rejected:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(UsagePalette.warnFG)
                title("Do not use this passkey")
            }
            message("Towertail removed it from \(host). A different person can have signed on that page. Make sure that you are the only person who has the link, then set up again.")
            closeRow
        case .failed(let error):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(UsagePalette.dangerFG)
                title(model.action.copy.failed)
            }
            message(error.reason)
            HStack(spacing: 8) {
                primary("Try again") { Task { await model.action.approve() } }
                Spacer()
                secondary("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if !error.output.isEmpty, error.output != error.reason {
                HostDetails(label: "Show the output", text: error.output)
            }
        }
    }

    @ViewBuilder private func passkeyQuestion(fingerprint: String?) -> some View {
        title("Is this your passkey?")
        message("Your browser shows a fingerprint after you sign. Compare it with the one that \(host) received.")
        VStack(alignment: .leading, spacing: 8) {
            KLabel("Received by \(host)")
            if let fingerprint {
                Text(fingerprint).font(.system(size: 14, design: .monospaced)).textSelection(.enabled)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    message("Sign in the browser.")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(UsagePalette.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(UsagePalette.border))
        Button("Open the browser page again") { model.openPage() }
            .buttonStyle(.link).font(.system(size: 12))
        HStack(spacing: 8) {
            Spacer()
            if fingerprint == nil {
                secondary("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            } else {
                secondary("They are different") { Task { await model.reject() } }
                // No default action: Return must not trust a key.
                primary("They match") { Task { await model.accept() } }
            }
        }
    }

    private var closeRow: some View {
        HStack {
            Spacer()
            secondary("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 17, weight: .bold)).fixedSize(horizontal: false, vertical: true)
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(WB.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func primary(_ label: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action).buttonStyle(UsageAccentButtonStyle())
    }

    private func secondary(_ label: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action).buttonStyle(UsageSecondaryButtonStyle())
    }
}

/// The switch "Stop processes from the web" of a Cloud host.
struct WebStopRow: View {
    let node: Node
    @Environment(CloudSession.self) private var session: CloudSession?
    @Environment(CloudInstaller.self) private var installer: CloudInstaller?
    /// Nil until the policy of the host loads.
    @State private var on: Bool?
    @State private var setup: CleanupSetupModel?
    @State private var turnOff: HostActionModel?

    private var free: Bool { session?.account.me?.org.plan == "free" }

    var body: some View {
        Toggle(isOn: Binding(get: { on == true }, set: change)) {
            Text("Stop processes from the web")
            if free { Text("Needs the Solo or Team plan") }
        }
        .disabled(free || session?.client == nil)
        .task(id: node.id) { await load() }
        .sheet(item: $setup, onDismiss: reload) { CleanupSetupSheet(model: $0) }
        .sheet(item: $turnOff, onDismiss: reload) { HostActionSheet(model: $0) }
    }

    private func change(_ value: Bool) {
        guard let session, let installer else { return }
        if value {
            setup = CleanupSetupModel(node: node, goal: .webStop, installer: installer,
                                      webURL: session.account.dashboardURL)
        } else {
            turnOff = .turnOffWebStop(node: node, installer: installer)
        }
    }

    private func reload() {
        Task { await load() }
    }

    private func load() async {
        do {
            on = try await session?.client?.cleanupPolicy(nodeID: node.id).policy?.stopEnabled
        } catch {
            on = nil
            Logger.shared.debug("web stop: no cleanup policy: \(error)", category: "cloud")
        }
    }
}
