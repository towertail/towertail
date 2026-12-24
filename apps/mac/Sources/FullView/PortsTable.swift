import SwiftUI

/// Per-process ports table shown beneath the NET chart. Shape mirrors
/// `ProcessTable` but the data is a single snapshot (no time series): the
/// sampler refreshes ports every 10s by default and re-emits the cached
/// snapshot in between, so there is no useful per-tick history to replay.
/// `collectedAt` drives the staleness label in the header.
struct PortsTable: View {
    let ports: PortList?
    let available: Bool
    let isRootSampler: Bool
    /// Node the table is bound to. Drives the transport of a stop
    /// (local /bin/kill or SSH). Optional: previews / older call
    /// sites can pass nil and the kill button hides.
    let node: Node?
    /// The start time of a pid from the process list. A port row has none.
    let startTime: (Int32) -> Date?

    @State private var sort: [KeyPathComparator<PortRow>] = [
        KeyPathComparator(\PortRow.estOut, order: .reverse),
        KeyPathComparator(\PortRow.estIn, order: .reverse),
    ]

    /// Row queued for the kill confirmation. Non-nil presents the dialog.
    @State private var killCandidate: KillTarget?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header
            if !available {
                unavailable("Per-process ports collection disabled on this host.")
            } else if let ports {
                if ports.items.isEmpty {
                    unavailable("No processes with open sockets.")
                } else {
                    let rows = ports.items.map { PortRow(from: $0) }.sorted(using: sort)
                    Table(rows, sortOrder: $sort) {
                        TableColumn("PID", value: \.pid) { r in
                            PIDCell(
                                pid: r.pid,
                                name: r.name,
                                canKill: node != nil,
                                onKill: { killCandidate = KillTarget(pid: r.pid, name: r.name, start: startTime(r.pid)) }
                            )
                        }
                        .width(min: 72, ideal: 88)

                        TableColumn("User", value: \.user) { r in
                            Text(r.user).lineLimit(1).textSelection(.enabled)
                        }
                        .width(min: 60, ideal: 90)

                        TableColumn("Name", value: \.name) { r in
                            Text(r.name).lineLimit(1).textSelection(.enabled)
                        }
                        .width(min: 100, ideal: 180)

                        TableColumn("Listen TCP", value: \.listenTCPSort) { r in
                            Text(r.listenTCP).lineLimit(1).textSelection(.enabled)
                                .help(r.listenTCP)
                        }
                        .width(min: 80, ideal: 140)

                        TableColumn("Listen UDP", value: \.listenUDPSort) { r in
                            Text(r.listenUDP).lineLimit(1).textSelection(.enabled)
                                .help(r.listenUDP)
                        }
                        .width(min: 80, ideal: 120)

                        TableColumn("Out", value: \.estOut) { r in
                            Text(verbatim: String(r.estOut)).monospacedDigit()
                                .textSelection(.enabled)
                        }
                        .width(min: 40, ideal: 50)

                        TableColumn("In", value: \.estIn) { r in
                            Text(verbatim: String(r.estIn)).monospacedDigit()
                                .textSelection(.enabled)
                        }
                        .width(min: 40, ideal: 50)

                        TableColumn("UDP", value: \.udpSockets) { r in
                            Text(verbatim: String(r.udpSockets)).monospacedDigit()
                                .textSelection(.enabled)
                        }
                        .width(min: 40, ideal: 50)

                        TableColumn("Top remotes", value: \.topRemotesSort) { r in
                            Text(r.topRemotes).lineLimit(1).textSelection(.enabled)
                                .help(r.topRemotes)
                        }
                        .width(min: 100, ideal: 180)
                    }
                    .frame(minHeight: 160, maxHeight: 360)
                }
            } else {
                unavailable("Waiting for first ports snapshot…")
            }
        }
        .padding(.horizontal, 16)
        .stopProcessSheet(node: node, target: $killCandidate)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("Ports").font(.headline)
            if isRootSampler {
                Label("root", systemImage: "shield.lefthalf.filled")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if available {
                Text("user scope")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Sampler running as a non-root user; on Linux this hides PIDs for other users' sockets.")
            }
            if let ports, ports.truncated {
                Text("truncated")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Connection cap (\(ports.maxConn)) was hit — some sockets are not represented.")
            }
            Spacer()
            if let ports {
                Text(ports.collectedTS.formatted(date: .omitted, time: .standard))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func unavailable(_ text: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "network")
                .font(.title2).foregroundStyle(.secondary)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 120)
    }
}

struct PortRow: Identifiable, Hashable {
    let id: Int32
    let pid: Int32
    let user: String
    let name: String
    let listenTCP: String
    let listenUDP: String
    let estOut: Int
    let estIn: Int
    let udpSockets: Int
    let topRemotes: String
    /// Sort proxies: smallest port if any, else .max so empty rows sort last.
    let listenTCPSort: UInt32
    let listenUDPSort: UInt32
    /// Sort proxy for "Top remotes": highest count's port. 0 when empty so
    /// empty rows sort to the bottom on a desc sort.
    let topRemotesSort: Int

    init(from p: PortItem) {
        self.id = p.pid
        self.pid = p.pid
        self.user = p.user ?? "—"
        self.name = p.name ?? "—"
        let tcp = p.listenTCP ?? []
        let udp = p.listenUDP ?? []
        self.listenTCP = tcp.isEmpty ? "—" : tcp.map { String($0) }.joined(separator: ", ")
        self.listenUDP = udp.isEmpty ? "—" : udp.map { String($0) }.joined(separator: ", ")
        self.listenTCPSort = tcp.first ?? .max
        self.listenUDPSort = udp.first ?? .max
        self.estOut = p.estOut
        self.estIn = p.estIn
        self.udpSockets = p.udpSockets ?? 0
        if let remotes = p.topRemotePorts, !remotes.isEmpty {
            self.topRemotes = remotes.map { ":\($0.port)×\($0.count)" }.joined(separator: " ")
            self.topRemotesSort = remotes.first?.count ?? 0
        } else {
            self.topRemotes = "—"
            self.topRemotesSort = 0
        }
    }
}
