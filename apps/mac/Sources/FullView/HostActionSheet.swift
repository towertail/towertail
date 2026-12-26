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

/// The title of a sheet, with the state before it.
struct SheetTitle: View {
    enum Mark { case busy, ok, warning, failed }

    private let text: String
    private let mark: Mark?

    init(_ text: String, _ mark: Mark? = nil) {
        self.text = text
        self.mark = mark
    }

    var body: some View {
        HStack(spacing: 8) {
            switch mark {
            case .busy: ProgressView().controlSize(.small)
            case .ok: Image(systemName: "checkmark.circle").foregroundStyle(ThresholdTint.nominal.color)
            case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(UsagePalette.warnFG)
            case .failed: Image(systemName: "exclamationmark.circle").foregroundStyle(UsagePalette.dangerFG)
            case nil: EmptyView()
            }
            Text(text).font(.system(size: 17, weight: .bold)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SheetText: View {
    private let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.system(size: 13)).foregroundStyle(WB.muted).fixedSize(horizontal: false, vertical: true)
    }
}

/// Shows each phase of a `HostActionModel`.
struct HostActionSheet: View {
    let model: HostActionModel
    @Environment(\.dismiss) private var dismiss
    @Environment(NodeStore.self) private var nodes: NodeStore?
    @Environment(CloudSession.self) private var session: CloudSession?
    @Environment(CloudInstaller.self) private var installer: CloudInstaller?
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
        .padding(.horizontal, copy.inline ? 0 : copy.destructive ? 16 : 18).padding(.vertical, copy.inline ? 0 : 16)
        .frame(width: copy.inline ? nil : copy.destructive ? 300 : 480)
        .frame(maxWidth: copy.inline ? 460 : nil, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(model.phase == .running)
        .sheet(item: $connect) { m in
            ConnectSSHSheet(model: m) { node in Task { await model.connected(node) } }
        }
        .sheet(isPresented: $keySetup) {
            SshKeySetupSheet(node: model.node) { next in
                keySetup = false
                guard let next else { return }
                nodes?.update(next)
                Task { await model.connected(next) }
            }
        }
    }

    @ViewBuilder private var ask: some View {
        SheetTitle(copy.title)
        SheetText(copy.text)
        if let option = copy.option {
            @Bindable var model = model
            Toggle(option, isOn: $model.option).toggleStyle(.checkbox).font(.system(size: 13))
        }
        buttons {
            primary(copy.approve, danger: copy.destructive) { approve() }
            close(copy.cancel)
        }
        if !copy.details.isEmpty {
            Divider()
            HostDetails(text: copy.details)
        }
    }

    @ViewBuilder private var needsConnection: some View {
        SheetTitle(copy.connectTitle ?? "Connect to \(host) to continue")
        SheetText(copy.connectText
            ?? "This Mac has no SSH connection to \(host). Add the connection one time. Then Towertail continues.")
        buttons {
            primary("Connect over SSH") { openConnect() }
            close(copy.cancel)
        }
    }

    @ViewBuilder private var running: some View {
        SheetTitle(copy.running, .busy)
        SheetText(copy.runningText)
    }

    @ViewBuilder private var done: some View {
        SheetTitle(copy.done, copy.continues ? .busy : .ok)
        if !copy.doneText.isEmpty { SheetText(copy.doneText) }
        if !copy.inline {
            buttons {
                if !copy.destructive { Spacer() }
                close("Close")
            }
        }
    }

    @ViewBuilder private func failed(_ error: HostActionError) -> some View {
        SheetTitle(failedTitle(error.fix), .failed)
        SheetText(error.reason)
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
                primary("Update sampler") {
                    let installer = installer
                    Task { await model.approve(updating: installer.map { i in { try await i.updateSampler(node: $0) } }) }
                }
            case .setUpKey:
                primary("Set up key") { keySetup = true }
                secondary("Use a password") { openConnect(password: true) }
            case .usePassword:
                primary("Use a password") { openConnect(password: true) }
                secondary("Try again") { approve() }
            }
            if !copy.destructive { Spacer() }
            close("Close")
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

    /// A card in the window has nothing to close.
    @ViewBuilder private func close(_ label: String) -> some View {
        if !copy.inline {
            secondary(label) { dismiss() }.keyboardShortcut(.cancelAction)
        }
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

/// The offer to update a sampler that is too old for an action.
struct UpdateSamplerCard: View {
    let node: Node
    /// Does the action again.
    var then: @MainActor () async throws -> Void = {}
    @Environment(CloudInstaller.self) private var installer: CloudInstaller?
    @State private var action: HostActionModel?

    var body: some View {
        VStack(alignment: .leading) {
            if let action { HostActionSheet(model: action) }
        }
        .task(id: node.id) {
            guard let installer else { return }
            action = .updateSampler(node: node, update: { try await installer.updateSampler(node: $0) }, then: then)
        }
    }
}
