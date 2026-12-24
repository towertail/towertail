import SwiftUI

/// The approval to make an SSH key and to add it to a host.
struct SshKeySetupSheet: View {
    let node: Node
    var installer = SSHKeyInstaller()
    /// The host that signs in with the key. Nil when the user cancels.
    let onDone: (Node?) -> Void

    private enum Phase {
        case ask, running, done(Node), failed(String)
    }

    @State private var phase = Phase.ask
    @State private var password = ""

    private var host: String { node.displayName }
    private var user: String { node.sshUser ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch phase {
            case .ask: ask
            case .running:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    title("Setting up the key on \(host)")
                }
            case .done(let next):
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle").foregroundStyle(ThresholdTint.nominal.color)
                    title("\(host) accepts your key")
                }
                HStack {
                    Spacer()
                    Button("Close") { onDone(next) }
                        .buttonStyle(UsageSecondaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
            case .failed(let reason):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(UsagePalette.dangerFG)
                    title("Towertail could not set up the key")
                }
                message(reason)
                HStack(spacing: 8) {
                    Button("Try again") { phase = .ask }.buttonStyle(UsageAccentButtonStyle())
                    Spacer()
                    Button("Close") { onDone(nil) }
                        .buttonStyle(UsageSecondaryButtonStyle())
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(isRunning)
    }

    private var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    @ViewBuilder private var ask: some View {
        title("Set up an SSH key for \(host)?")
        message("Towertail makes a key on this Mac, adds it to \(host) and tests the connection. Your password is necessary one time.")
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Password of \(user) on \(host)").font(.system(size: 13))
                Text("Towertail does not keep it.").font(.system(size: 12)).foregroundStyle(WB.muted)
            }
            Spacer()
            SecureField("", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
                .accessibilityLabel("Password of \(user) on \(host)")
                .onSubmit(setUp)
        }
        HostDetails(text: "ssh-keygen -t ed25519\nssh-copy-id -i ~/.ssh/id_ed25519.pub \(user)@\(node.sshHost ?? "")")
        HStack(spacing: 8) {
            Spacer()
            Button("Cancel") { onDone(nil) }
                .buttonStyle(UsageSecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button("Set up key", action: setUp)
                .buttonStyle(UsageAccentButtonStyle())
                .disabled(password.isEmpty)
        }
    }

    private func setUp() {
        guard !password.isEmpty else { return }
        let secret = password
        password = ""
        phase = .running
        Task {
            do {
                phase = .done(try await installer.setUp(node, password: secret))
            } catch {
                phase = .failed(HostActionError(error, node: node).reason)
            }
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 17, weight: .bold)).fixedSize(horizontal: false, vertical: true)
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(WB.muted).fixedSize(horizontal: false, vertical: true)
    }
}
