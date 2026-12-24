import SwiftUI

/// Settings for one server. Edits apply at once: toggles and pickers on
/// change, text fields when they lose focus or on Return.
struct ServerDetailView: View {
    let tester: ServerTester
    /// Opens the Alerts tab. Nil hides the link.
    var onEditDefaults: (() -> Void)?

    @Environment(NodeStore.self) private var nodeStore
    @Environment(ServerStore.self) private var serverStore
    @Environment(ServerSettings.self) private var settings
    @Environment(ClientSettings.self) private var clientSettings
    @Environment(SamplerUpdateCoordinator.self) private var samplerUpdater
    @Environment(\.backend) private var backend
    @Environment(CloudSession.self) private var cloud: CloudSession?
    @Environment(CloudInstaller.self) private var installer: CloudInstaller?

    @State private var draft: Node
    @State private var portText: String
    @State private var password = ""
    @State private var savedPassword = ""
    @State private var tab: Tab = .connection
    @State private var showKeyHelp = false
    @State private var terminalError: String?
    @State private var folderError: String?
    @State private var confirmTurnOff = false
    @State private var cloudError: String?
    /// Cloud saves run one after the other.
    @State private var cloudChain: Task<Void, Never>?
    /// The fields of the last cloud save, so a second commit does not send them again.
    @State private var cloudSent: CloudHostFields?
    @FocusState private var focus: Field?

    enum Tab: Hashable { case connection, alerts }
    private enum Field: Hashable { case name, user, host, port, password }

    init(node: Node, tester: ServerTester, onEditDefaults: (() -> Void)? = nil, tab: Tab = .connection) {
        self.tester = tester
        self.onEditDefaults = onEditDefaults
        _draft = State(initialValue: node)
        _tab = State(initialValue: tab)
        _portText = State(initialValue: node.sshPort.map(String.init) ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 16)
            Picker("Section", selection: $tab) {
                Text("Connection").tag(Tab.connection)
                Text("Alerts").tag(Tab.alerts)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.top, 12)
            switch tab {
            case .connection: connectionForm
            case .alerts: alertsForm
            }
        }
        .onChange(of: focus) { old, _ in
            if old != nil { commit() }
        }
        .onDisappear(perform: commit)
        .task(id: draft.id) { await readFolderSwitch() }
        .onChange(of: nodeStore.node(withId: draft.id)?.cloudFields) { _, fields in
            // The cloud holds these fields. A change from the cloud or another Mac shows at once.
            if draft.isCloud, let fields { draft.cloudFields = fields }
        }
        .onAppear {
            if draft.authMethod == .password {
                savedPassword = (try? KeychainStore.getPassword(for: draft.id)) ?? ""
                password = savedPassword
            }
        }
        .sheet(isPresented: $showKeyHelp) {
            SshKeySetupSheet(node: draft) { next in
                showKeyHelp = false
                guard let next else { return }
                draft.authMethod = next.authMethod
                draft.knownHostFingerprint = next.knownHostFingerprint
                password = ""
                commit()
            }
        }
        .confirmationDialog(ServerTester.turnOffTitle(draft), isPresented: $confirmTurnOff) {
            Button("Turn Off", role: .destructive) {
                if let installer { tester.turnOff(draft, installer: installer) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ServerTester.turnOffMessage)
        }
        .alert("Could not open terminal", isPresented: Binding(get: { terminalError != nil }, set: { if !$0 { terminalError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(terminalError ?? "")
        }
    }

    // MARK: header

    private var vm: ServerViewModel? { serverStore.serverVMs.first { $0.id == draft.id } }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: draft.kind == .local ? "laptopcomputer" : "server.rack")
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 9).fill(.background))
            VStack(alignment: .leading, spacing: 2) {
                Text(draft.displayName.isEmpty ? "Untitled" : draft.displayName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Test") { tester.test([draft], backend: backend, nodeStore: nodeStore) }
                .disabled(tester.running)
            if draft.kind == .ssh {
                Button("Open SSH") {
                    if case .failure(let err) = TerminalLauncher.openSSH(for: draft, app: clientSettings.defaultTerminalApp) {
                        terminalError = err.localizedDescription
                    }
                }
            }
        }
    }

    private var statusLine: String {
        guard draft.enabled else { return "Paused" }
        guard let vm else { return "—" }
        let state: String
        switch vm.state {
        case .unknown: state = "Connecting"
        case .online: state = "Online"
        case .warn: state = "Warn"
        case .critical: state = "Critical"
        case .offline(let reason): state = "Offline: \(reason)"
        case .suspended(let reason): state = "Paused: \(reason)"
        }
        return [state, vm.osArch].filter { !$0.isEmpty && $0 != "—" }.joined(separator: " · ")
    }

    // MARK: connection

    private var connectionForm: some View {
        Form {
            Section {
                TextField("Name", text: $draft.displayName)
                    .focused($focus, equals: .name)
                    .onSubmit(commit)
                    .disabled(cloudLock != nil)
                if draft.kind == .ssh {
                    LabeledContent("Address") {
                        HStack(spacing: 4) {
                            TextField("User", text: optionalText(\.sshUser))
                                .labelsHidden()
                                .frame(width: 90)
                                .focused($focus, equals: .user)
                            Text("@").foregroundStyle(.secondary)
                            TextField("Host", text: optionalText(\.sshHost))
                                .labelsHidden()
                                .focused($focus, equals: .host)
                            Text(":").foregroundStyle(.secondary)
                            TextField("Port", text: $portText, prompt: Text("22"))
                                .labelsHidden()
                                .frame(width: 52)
                                .focused($focus, equals: .port)
                        }
                        .onSubmit(commit)
                    }
                    if let problem = addressProblem {
                        Text(problem)
                            .font(.caption)
                            .foregroundStyle(ThresholdTint.critical.color)
                    }
                    Picker("Sign in with", selection: Binding(get: { draft.authMethod }, set: {
                        draft.authMethod = $0
                        if $0 == .key { password = "" }
                        commit()
                    })) {
                        Text("SSH key").tag(AuthMethod.key)
                        Text("Password").tag(AuthMethod.password)
                    }
                    .pickerStyle(.segmented)
                    if draft.authMethod == .password {
                        SecureField("Password", text: $password)
                            .focused($focus, equals: .password)
                            .onSubmit(commit)
                            .help("Stored in macOS Keychain, not in settings.json.")
                    } else {
                        LabeledContent("") {
                            Button("Set up key") { showKeyHelp = true }
                                .buttonStyle(.link)
                        }
                    }
                } else {
                    LabeledContent("Address", value: "This Mac")
                }
            }

            Section {
                LabeledContent("Tags") {
                    TagEditor(tags: Binding(get: { draft.tags }, set: { draft.tags = $0; commit() }))
                }
                .disabled(cloudLock != nil)
                Toggle("Monitor this server", isOn: Binding(get: { draft.enabled }, set: { draft.enabled = $0; commit() }))
                    .disabled(cloudLock != nil)
                Toggle("Send working folders", isOn: Binding(get: { draft.sendProcFolders }, set: setSendFolders))
                    .help("The sampler sends the working folder and repository of the top processes. Turn off to keep folder paths on this host.")
                    .disabled(cloudLock != nil)
                if draft.isCloud {
                    WebStopRow(node: draft)
                }
                if let folderError {
                    Text(folderError).font(.caption).foregroundStyle(.red)
                }
                cloudNote
            }

            if draft.kind == .ssh {
                Section {
                    LabeledContent("Sampler") {
                        HStack(spacing: 8) {
                            samplerStatus
                            Button("Reinstall") { tester.reinstall([draft]) }
                                .disabled(tester.running)
                                .help("Force-upload the bundled sampler to ~/.towertail/bin/towertail-sampler.")
                        }
                    }
                    if cloud?.isSignedIn == true, let installer {
                        monitoringRow(installer)
                    }
                    if let fp = draft.knownHostFingerprint {
                        LabeledContent("Host key") {
                            HStack(spacing: 8) {
                                Text(fp)
                                    .font(.system(.caption, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                Button("Forget") {
                                    draft.knownHostFingerprint = nil
                                    commit()
                                }
                                .help("Clears the pinned fingerprint. The next connect prompts again.")
                            }
                        }
                    }
                } footer: {
                    Text("Changes apply at once.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func monitoringRow(_ installer: CloudInstaller) -> some View {
        let link = nodeStore.node(withId: draft.id)?.cloud
        return LabeledContent("24/7 monitoring") {
            HStack(spacing: 8) {
                if let link {
                    Text(link.lastStatus.map { $0.running ? "Running" : "Stopped" } ?? "On")
                        .foregroundStyle(.secondary)
                    Button("Check") { tester.checkSampler(draft, installer: installer) }
                    Button("Restart") { tester.restartSampler(draft, installer: installer) }
                    Button("Turn off") { confirmTurnOff = true }
                } else {
                    Button("Turn on") { tester.turnOn([draft], installer: installer) }
                }
            }
            .disabled(tester.running)
        }
    }

    @ViewBuilder
    private var samplerStatus: some View {
        if samplerUpdater.isUpdating(id: draft.id) {
            ProgressView().controlSize(.mini)
            Text("Updating…").foregroundStyle(.secondary)
        } else {
            Text(vm?.samplerVersion.isEmpty == false ? vm!.samplerVersion : "—")
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
            if let err = samplerUpdater.lastUpdateError[draft.id] {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(ThresholdTint.warn.color)
                    .help("Auto-update failed: \(err)")
            }
        }
    }

    // MARK: alerts

    private var alertsForm: some View {
        Form {
            if draft.isCloud {
                CloudHostRulesView(nodeID: draft.id)
            } else {
                localRulesSections
            }

            Section {
                Picker("Notify on", selection: Binding(
                    get: { AlertNotify(warn: draft.notifyOnWarn, critical: draft.notifyOnCritical) },
                    set: { draft.notifyOnWarn = $0.notifiesWarn; draft.notifyOnCritical = $0.notifiesCritical; commit() }
                )) {
                    Text("Off").tag(AlertNotify.off)
                    Text("Critical").tag(AlertNotify.critical)
                    Text("Warn + Critical").tag(AlertNotify.all)
                }
                .pickerStyle(.segmented)
                .disabled(cloudLock != nil)
                Picker("Tint menu-bar icon on", selection: Binding(
                    get: { AlertNotify(warn: draft.iconOnWarn, critical: draft.iconOnCritical) },
                    set: { draft.iconOnWarn = $0.notifiesWarn; draft.iconOnCritical = $0.notifiesCritical; commit() }
                )) {
                    Text("Off").tag(AlertNotify.off)
                    Text("Critical").tag(AlertNotify.critical)
                    Text("Warn + Critical").tag(AlertNotify.all)
                }
                .pickerStyle(.segmented)
                .disabled(cloudLock != nil)
                cloudNote
            } header: {
                Text("For this server")
            } footer: {
                Text("Use Critical for noisy hosts that often sit in warn.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// The rules of a local or SSH host stay on this Mac.
    @ViewBuilder
    private var localRulesSections: some View {
        Section {
            ForEach(ThresholdMetric.usage) { m in
                overrideRow(m)
            }
        } header: {
            HStack {
                Text("Thresholds")
                Spacer()
                if let onEditDefaults {
                    Button("Edit defaults", action: onEditDefaults)
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        }

        Section {
            ForEach(ThresholdMetric.health) { m in
                overrideRow(m)
            }
        } header: {
            Text("Host health")
        } footer: {
            Text("A muted signal sends no notification and does not tint the menu-bar icon. The card still shows its value.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section {
            Toggle("Custom alert timing", isOn: Binding(get: { draft.customAlerts != nil }, set: {
                draft.customAlerts = $0 ? settings.alertRules : nil
                commit()
            }))
            .help("When off, this server uses the alert timing from the Alerts tab.")
            if draft.customAlerts != nil {
                timingRow("CPU", .cpu)
                timingRow("Memory", .mem)
                timingRow("Disk", .disk)
                timingRow("Host health", .health)
                AlertToleranceControl(tolerance: Binding(get: { draft.customAlerts?.tolerance ?? 1 }, set: {
                    draft.customAlerts?.tolerance = $0
                    commit()
                }))
            }
        }

        Section("Long-running processes") {
            Toggle("Use custom long-running rule", isOn: Binding(get: { draft.customLongProc != nil }, set: {
                var rule = settings.longProc
                rule.ignore = []
                draft.customLongProc = $0 ? rule : nil
                commit()
            }))
            .help("When off, this server uses the rule from the Alerts tab.")
            if let rule = draft.customLongProc {
                LongProcRuleControls(rule: Binding(get: { rule }, set: {
                    draft.customLongProc = $0
                    commit()
                }))
            }
            LabeledContent("Ignore on this host") {
                TagEditor(tags: Binding(get: { draft.ignoredProcs }, set: {
                    draft.ignoredProcs = $0
                    commit()
                }), prompt: "Add…")
            }
        }
    }

    private func overrideRow(_ m: ThresholdMetric) -> some View {
        let os = vm?.hostOS ?? ""
        let global = settings.thresholds.pair(for: m, hostOS: os)
        var defaultText = "\(m.format(global.warn)) / \(m.format(global.critical))"
        if m == .memPressure && os != "darwin" && os != "linux" {
            let mac = settings.thresholds.health.macMemPressure
            defaultText = "PSI \(defaultText) · macOS \(m.format(mac.warn)) / \(m.format(mac.critical))"
        }
        let override = draft.thresholdOverrides?[m]
        let inherited = settings.mutedSignals.contains(m)
        let muted = inherited || draft.mutedSignals.contains(m)
        return HStack(spacing: 10) {
            Text(m.title)
                .foregroundStyle(muted ? .secondary : .primary)
                .frame(width: 116, alignment: .leading)
                .help(m.help(hostOS: os) ?? "")
            if override != nil {
                ThresholdPairFields(
                    pair: Binding(get: { draft.thresholdOverrides?[m] ?? global }, set: { setOverride(m, $0) }),
                    scale: m.scale,
                    unit: m.unit,
                    range: m.range
                )
                Text("default \(defaultText)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                Text(defaultText).foregroundStyle(.secondary)
                Text("default").font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            if muted {
                Text("muted").font(.caption).foregroundStyle(ThresholdTint.warn.color)
            }
            if override != nil {
                Button("Revert") { setOverride(m, nil) }
                    .buttonStyle(.link)
            } else {
                Button("Override") { setOverride(m, global) }
                    .controlSize(.small)
            }
            MuteToggle(
                muted: Binding(get: { draft.mutedSignals.contains(m) }, set: {
                    draft.mutedSignals.set(m, muted: $0)
                    commit()
                }),
                inheritedMute: inherited,
                unsupported: backend is RemoteBackend
            )
        }
    }

    private func timingRow(_ title: String, _ metric: Metric) -> some View {
        HStack {
            Text(title)
            Spacer()
            SustainPicker(seconds: Binding(get: { draft.customAlerts?[metric].sustainSeconds ?? 0 }, set: {
                draft.customAlerts?[metric].sustainSeconds = $0
                commit()
            }))
            .labelsHidden()
            .frame(width: ThresholdColumns.sustain)
            NotifyPicker(notify: Binding(get: { draft.customAlerts?[metric].notify ?? .off }, set: {
                draft.customAlerts?[metric].notify = $0
                commit()
            }))
            .labelsHidden()
            .frame(width: ThresholdColumns.notify)
        }
    }

    // MARK: editing

    private func setOverride(_ m: ThresholdMetric, _ pair: ThresholdPair?) {
        var o = draft.thresholdOverrides ?? ThresholdOverrides()
        o[m] = pair
        draft.thresholdOverrides = o.isEmpty ? nil : o
        commit()
    }

    private func optionalText(_ path: WritableKeyPath<Node, String?>) -> Binding<String> {
        Binding(get: { draft[keyPath: path] ?? "" }, set: { draft[keyPath: path] = $0 })
    }

    private var trimmedPort: String { portText.trimmingCharacters(in: .whitespaces) }

    private var addressProblem: String? {
        guard draft.kind == .ssh else { return nil }
        if (draft.sshUser ?? "").trimmingCharacters(in: .whitespaces).isEmpty { return "Enter an SSH user." }
        if (draft.sshHost ?? "").trimmingCharacters(in: .whitespaces).isEmpty { return "Enter a host." }
        if !trimmedPort.isEmpty, Int(trimmedPort).map({ (1...65535).contains($0) }) != true { return "Port must be 1 to 65535." }
        return nil
    }

    // MARK: cloud

    /// Why the cloud fields of the host are read-only. Nil when the user can change them.
    private var cloudLock: String? {
        Self.cloudLock(isCloud: draft.isCloud, signedIn: cloud?.client != nil, me: cloud?.account.me)
    }

    static func cloudLock(isCloud: Bool, signedIn: Bool, me: CloudMe?) -> String? {
        guard isCloud else { return nil }
        guard signedIn else { return "Sign in to Cloud to change these settings." }
        return me?.isAdmin == true ? nil : "The cloud holds these settings. Only an org admin can change them."
    }

    @ViewBuilder
    private var cloudNote: some View {
        if let cloudError {
            Text(cloudError).font(.caption).foregroundStyle(ThresholdTint.critical.color)
        } else if let cloudLock {
            Text(cloudLock).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Saves the cloud fields, one save after the other. A failure shows
    /// the error and puts back the values of the cloud.
    private func saveToCloud(_ fields: CloudHostFields) {
        guard cloudLock == nil, let hosts = cloud?.hosts, fields != cloudSent else { return }
        cloudSent = fields
        let id = draft.id
        let previous = cloudChain
        cloudChain = Task { @MainActor in
            await previous?.value
            do {
                try await hosts.save(fields, for: id)
                cloudError = nil
            } catch {
                cloudError = "Cloud did not save the change. \(error.localizedDescription)"
                cloudSent = nil
                if let stored = nodeStore.node(withId: id) { draft.cloudFields = stored.cloudFields }
            }
        }
    }

    /// A Cloud host gets the switch from the server, so the change goes there first.
    /// Local, SSH and Remote hosts keep it on the node.
    private func setSendFolders(_ send: Bool) {
        guard draft.isCloud else {
            draft.sendProcFolders = send
            commit()
            return
        }
        guard let client = cloud?.client else {
            folderError = "Sign in to Cloud to change this."
            return
        }
        let id = draft.id
        Task {
            do {
                try await client.setHideProcFolders(nodeID: id, hide: !send)
                draft.sendProcFolders = send
                folderError = nil
                commit()
            } catch {
                folderError = "Cloud did not save the change. \(error.localizedDescription)"
            }
        }
    }

    /// Shows the value that the server holds for a Cloud host.
    private func readFolderSwitch() async {
        guard draft.isCloud, let client = cloud?.client,
              let hide = try? await client.getNode(id: draft.id).hideProcFolders,
              draft.sendProcFolders == hide else { return }
        draft.sendProcFolders = !hide
        commit()
    }

    /// Writes the draft onto the stored node. Starts from the stored copy so
    /// fields this view does not edit (snooze, favorite) stay current.
    private func commit() {
        guard var n = nodeStore.node(withId: draft.id) else { return }
        let name = draft.displayName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, addressProblem == nil else { return }
        let stored = n
        n.displayName = name
        if n.kind == .ssh {
            n.sshUser = draft.sshUser?.trimmingCharacters(in: .whitespaces)
            n.sshHost = draft.sshHost?.trimmingCharacters(in: .whitespaces)
            n.sshPort = trimmedPort.isEmpty ? nil : Int(trimmedPort)
            n.authMethod = draft.authMethod
            n.knownHostFingerprint = draft.knownHostFingerprint
        }
        n.tags = draft.tags
        n.enabled = draft.enabled
        n.iconOnWarn = draft.iconOnWarn
        n.iconOnCritical = draft.iconOnCritical
        n.notifyOnWarn = draft.notifyOnWarn
        n.notifyOnCritical = draft.notifyOnCritical
        if stored.isCloud {
            // The cloud holds these fields. The reply of the cloud writes them to the node.
            let wanted = n.cloudFields
            n.cloudFields = stored.cloudFields
            if wanted != stored.cloudFields { saveToCloud(wanted) }
        }
        n.thresholdOverrides = draft.thresholdOverrides
        n.customAlerts = draft.customAlerts
        n.customLongProc = draft.customLongProc
        n.ignoredProcs = draft.ignoredProcs
        n.mutedSignals = draft.mutedSignals
        n.sendProcFolders = draft.sendProcFolders

        var passwordChanged = false
        if n.kind == .ssh, n.authMethod == .password, !password.isEmpty, password != savedPassword {
            try? KeychainStore.setPassword(password, for: n.id)
            savedPassword = password
            passwordChanged = true
        } else if stored.authMethod == .password, n.authMethod != .password {
            try? KeychainStore.deletePassword(for: n.id)
            savedPassword = ""
        }

        guard n != stored || passwordChanged else { return }
        let b = backend
        let node = n
        Task {
            try? await b?.updateNode(node)
            // A new password does not change the node, so restart its pacer.
            if passwordChanged, node == stored { await b?.respawnPacer(id: node.id) }
        }
    }
}
