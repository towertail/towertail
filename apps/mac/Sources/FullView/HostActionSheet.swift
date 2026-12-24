import SwiftUI

/// Commands or host output, closed by default.
struct HostDetails: View {
    var label = "Show details"
    let text: String
    @State private var open = false

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            ScrollView {
                Text(verbatim: text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(UsagePalette.scriptText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 8)
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            .background(UsagePalette.script, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(UsagePalette.border))
            .padding(.top, 6)
        } label: {
            Text(label)
                .font(.system(size: 12)).foregroundStyle(WB.muted)
                .onTapGesture { open.toggle() }
        }
    }
}

/// Shows each phase of a `HostActionModel`.
struct HostActionSheet: View {
    let model: HostActionModel
    @Environment(\.dismiss) private var dismiss
    @Environment(NodeStore.self) private var nodes: NodeStore?
    @Environment(CloudSession.self) private var session: CloudSession?
    @State private var connect: ConnectSSHModel?
    @State private var keySetup = false

    private var copy: HostActionCopy { model.copy }
    private var host: String { model.node.displayName }

    var body: some View {
        VStack(alignment: copy.destructive ? .center : .leading, spacing: 10) {
            switch model.phase {
            case .ask: ask
            case .connect: needsConnection
            case .running: running
            case .done: done
            case .failed(let error): failed(error)
            }
        }
        .multilineTextAlignment(copy.destructive ? .center : .leading)
        .padding(.horizontal, copy.destructive ? 16 : 18).padding(.vertical, 16)
        .frame(width: copy.destructive ? 300 : 480)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(model.phase == .running)
        .sheet(item: $connect) { m in
            ConnectSSHSheet(model: m) { node in Task { await model.connected(node) } }
        }
        .sheet(isPresented: $keySetup) {
            SshKeySetupSheet(user: model.node.sshUser ?? "", host: model.node.sshHost ?? "") { keySetup = false }
        }
    }

    @ViewBuilder private var ask: some View {
        title(copy.title)
        message(copy.text)
        buttons {
            primary(copy.approve, danger: copy.destructive) { approve() }
            secondary(copy.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        }
        Divider()
        HostDetails(text: copy.details)
    }

    @ViewBuilder private var needsConnection: some View {
        title(copy.connectTitle ?? "Connect to \(host) to continue")
        message(copy.connectText
            ?? "This Mac has no SSH connection to \(host). Add the connection one time. Then Towertail continues.")
        buttons {
            primary("Connect over SSH") { openConnect() }
            secondary(copy.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private var running: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            title(copy.running)
        }
        message(copy.runningText)
    }

    @ViewBuilder private var done: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle").foregroundStyle(ThresholdTint.nominal.color)
            title(copy.done)
        }
        if !copy.doneText.isEmpty { message(copy.doneText) }
        buttons {
            if !copy.destructive { Spacer() }
            secondary("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private func failed(_ error: HostActionError) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(UsagePalette.dangerFG)
            title(failedTitle(error.fix))
        }
        message(error.reason)
        buttons {
            switch error.fix {
            case .retry:
                primary("Try again") { approve() }
            case .connect:
                primary("Connect over SSH") { openConnect() }
            case .changeSSHUser:
                primary("Change SSH user") { openConnect() }
                secondary("Try again") { approve() }
            case .updateSampler:
                primary("Update sampler") { approve() }
            case .setUpKey:
                primary("Set up key") { keySetup = true }
                secondary("Use a password") { openConnect(password: true) }
            case .usePassword:
                primary("Use a password") { openConnect(password: true) }
                secondary("Try again") { approve() }
            }
            if !copy.destructive { Spacer() }
            secondary("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        if !error.output.isEmpty, error.output != error.reason {
            Divider()
            HostDetails(label: "Show the output", text: error.output)
        }
    }

    private func failedTitle(_ fix: HostActionFix) -> String {
        switch fix {
        case .setUpKey: return "\(host) does not accept your SSH key"
        case .updateSampler: return "\(host) needs a newer sampler for this"
        case .retry, .connect, .changeSSHUser, .usePassword: return copy.failed
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 17, weight: .bold)).fixedSize(horizontal: false, vertical: true)
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(WB.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let layout = copy.destructive ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
        return layout { content() }
    }

    @ViewBuilder private func primary(_ label: String, danger: Bool = false, action: @escaping () -> Void) -> some View {
        if danger {
            // No default action: Return must not stop a process.
            Button(action: action) { wide(label) }.buttonStyle(UsageDangerButtonStyle())
        } else {
            Button(action: action) { wide(label) }.buttonStyle(UsageAccentButtonStyle()).keyboardShortcut(.defaultAction)
        }
    }

    private func secondary(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { wide(label) }.buttonStyle(UsageSecondaryButtonStyle())
    }

    private func wide(_ label: String) -> some View {
        Text(label).frame(maxWidth: copy.destructive ? .infinity : nil)
    }

    private func approve() {
        Task { await model.approve() }
    }

    private func openConnect(password: Bool = false) {
        guard let nodes else { return }
        let node = model.node
        let client = session?.client
        var lookup: (@MainActor () async throws -> String?)?
        if node.isCloud {
            lookup = {
                guard let client else { throw LifecycleError.notSignedIn }
                return try await client.getNode(id: node.id).machineId
            }
        }
        let m = ConnectSSHModel(node: node, cloudMachineID: lookup) { next, password in
            if let password { try KeychainStore.setPassword(password, for: next.id) }
            nodes.update(next)
        }
        if password { m.address.authMethod = .password }
        connect = m
    }
}
