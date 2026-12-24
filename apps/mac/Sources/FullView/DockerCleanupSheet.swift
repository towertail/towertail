import SwiftUI

/// The choice of the Docker data to remove, then the run.
struct DockerCleanupSheet: View {
    let node: Node
    @State var cleanup: DockerCleanup
    @State private var action: HostActionModel?
    @Environment(\.dismiss) private var dismiss

    private static let order: [DockerCleanup.Group] = [.buildCache, .images, .containers, .volumes]

    var body: some View {
        if let action {
            HostActionSheet(model: action)
        } else {
            ask
        }
    }

    private var ask: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Free up Docker space on \(node.displayName)?").font(.system(size: 17, weight: .bold))
            ForEach(Self.order, id: \.self) { group in
                Toggle(isOn: Binding(
                    get: { cleanup.groups.contains(group) },
                    set: { if $0 { cleanup.groups.insert(group) } else { cleanup.groups.remove(group) } }
                )) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.title).font(.system(size: 13))
                            Text(group.note).font(.system(size: 12)).foregroundStyle(WB.muted)
                        }
                        Spacer()
                        Text(ByteFormat.gigabytes(group.bytes(in: cleanup.reclaimable)))
                            .font(.system(size: 13, design: .monospaced))
                    }
                }
                .toggleStyle(.checkbox)
            }
            HostDetails(text: cleanup.action(for: node).copy.details)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(UsageSecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Free \(ByteFormat.gigabytes(cleanup.bytes))") {
                    let model = cleanup.action(for: node)
                    action = model
                    Task { await model.approve() }
                }
                .buttonStyle(UsageDangerButtonStyle())
                .disabled(cleanup.bytes == 0)
            }
        }
        .padding(20)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
