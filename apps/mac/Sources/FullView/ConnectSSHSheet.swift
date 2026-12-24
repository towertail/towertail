import SwiftUI

/// Address and sign-in of a host, for a grouped form.
struct SSHAddressFields: View {
    @Binding var address: SSHAddress
    var onKeyHelp: (() -> Void)? = nil

    var body: some View {
        LabeledContent("Address") {
            HStack(spacing: 4) {
                TextField("User", text: $address.user).labelsHidden().frame(width: 90)
                Text("@").foregroundStyle(.secondary)
                TextField("Host", text: $address.host, prompt: Text("host or IP")).labelsHidden()
                Text(":").foregroundStyle(.secondary)
                TextField("Port", text: $address.port, prompt: Text("22")).labelsHidden().frame(width: 52)
            }
        }
        Picker("Sign in with", selection: $address.authMethod) {
            Text("SSH key").tag(AuthMethod.key)
            Text("Password").tag(AuthMethod.password)
        }
        .pickerStyle(.segmented)
        if address.authMethod == .password {
            SecureField("Password", text: $address.password)
                .help("Stored in macOS Keychain, not in settings.json.")
        } else if let onKeyHelp {
            LabeledContent("") {
                Button("Set up key", action: onKeyHelp).buttonStyle(.link).disabled(!address.isValid)
            }
        }
    }
}

/// Adds the SSH connection that an action needs.
struct ConnectSSHSheet: View {
    @State var model: ConnectSSHModel
    let onConnected: (Node) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    SSHAddressFields(address: $model.address)
                } header: {
                    Text("Connect to \(model.node.displayName)")
                }
                if let name = model.hostNameToConfirm {
                    Section {
                        Text("Towertail found a computer with the name \(name). Is this the same computer?")
                        Button("Yes, this is the same computer") { finish(model.confirm()) }
                    }
                }
                if let error = model.error {
                    Section {
                        Text(error.reason).foregroundStyle(UsagePalette.dangerFG)
                        if !error.output.isEmpty { HostDetails(label: "Show the output", text: error.output) }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Connect over SSH") { Task { finish(await model.submit()) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.address.isValid || model.busy)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func finish(_ node: Node?) {
        guard let node else { return }
        dismiss()
        onConnected(node)
    }
}
