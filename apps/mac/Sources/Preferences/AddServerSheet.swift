import SwiftUI

/// Connection fields for a new server. Alert settings are edited later in
/// the server's Alerts section.
struct AddServerSheet: View {
    let onAdd: (Node) -> Void
    let onCancel: () -> Void

    @State private var displayName = ""
    @State private var kind: NodeKind = .ssh
    @State private var address = SSHAddress()
    @State private var showKeyHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $displayName)
                    Picker("Kind", selection: $kind) {
                        Text("SSH").tag(NodeKind.ssh)
                        Text("This Mac").tag(NodeKind.local)
                    }
                    .pickerStyle(.segmented)
                    if kind == .ssh {
                        SSHAddressFields(address: $address) { showKeyHelp = true }
                    }
                } header: {
                    Text("New Server")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .sheet(isPresented: $showKeyHelp) {
            let name = displayName.isEmpty ? address.host : displayName
            SshKeySetupSheet(node: address.applied(to: Node(displayName: name, kind: .ssh))) { next in
                showKeyHelp = false
                if next != nil { address.authMethod = .key }
            }
        }
    }

    private var isValid: Bool {
        guard !displayName.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return kind != .ssh || address.isValid
    }

    private func add() {
        var node = Node(displayName: displayName.trimmingCharacters(in: .whitespaces), kind: kind)
        if kind == .ssh {
            node = address.applied(to: node)
            if address.authMethod == .password, !address.password.isEmpty {
                try? KeychainStore.setPassword(address.password, for: node.id)
            }
        }
        onAdd(node)
    }
}
