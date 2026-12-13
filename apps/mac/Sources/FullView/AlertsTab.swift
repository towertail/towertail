import SwiftUI

/// The cloud alerts of a Cloud host, or what is wrong now on a local or
/// SSH-only host. Local and SSH hosts keep no alert history.
struct AlertsTab: View {
    let vm: ServerViewModel
    @Bindable var model: FullViewModel
    /// The cloud alerts of a host with a Cloud link.
    var cloud: CloudAlertsModel? = nil
    var canAct = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let cloud {
                CloudAlertsList(
                    model: cloud, canAct: canAct,
                    onProcesses: openProcesses,
                    onEditRule: {
                        openWindow(id: "server-edit", value: vm.id)
                        ActivationPolicyCoordinator.shared.bringToFront()
                    }
                )
            } else if vm.liveSource == .cloud {
                note("Alert history for cloud hosts is on the web.")
            } else {
                current
                note("This Mac keeps no alert history for local hosts.")
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.bottom, 12)
    }

    /// Shows the process of the alert next to the host, or the Processes tab.
    private func openProcesses(_ a: CloudAlert) {
        guard let p = a.proc else {
            model.tab = .processes
            return
        }
        model.compare(ProcessRef(
            key: p.key ?? ProcessRef.key(name: p.name, cmd: p.cmd), pid: p.pid, name: p.name, cmd: p.cmd ?? ""))
    }

    private var current: some View {
        VStack(alignment: .leading, spacing: 0) {
            KLabel("Now").padding(.horizontal, 14).padding(.vertical, 10)
            let reasons = vm.health.alertReasons
            if reasons.isEmpty, vm.agentOffenders.isEmpty {
                Text("No open alert on this host.")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.bottom, 12)
            }
            ForEach(Array(reasons.enumerated()), id: \.offset) { _, r in
                Divider().overlay(WB.border)
                HStack(spacing: 10) {
                    Circle().fill(r.tint.color).frame(width: 8, height: 8)
                    Text(r.text).font(.system(size: 13))
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
            ForEach(vm.agentOffenders) { o in
                Divider().overlay(WB.border)
                offender(o)
            }
        }
        .wbCard()
    }

    /// One AI session over a limit, with its trace.
    private func offender(_ o: AgentOffender) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Circle().fill(o.tint.color).frame(width: 8, height: 8)
                Text(o.key == nil ? "AI sessions over limit" : "AI session over limit · \(o.title)")
                    .font(.system(size: 13)).lineLimit(1)
                Spacer()
                Button("Open in Agents") {
                    model.tab = .agents
                    if let key = o.key { model.agents.focus(key) }
                }
                Button("Copy trace") { Pasteboard.copy(o.traceText ?? ThresholdNotifier.agentBody(o, now: Date())) }
            }
            .buttonStyle(.link)
            Text("\(o.limit.ruleText(vm.aiRule)) · over for \(ShortDuration.text(Date().timeIntervalSince(o.since)))")
                .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.muted)
            if let chain = o.traceText ?? o.heaviestPath {
                Text(chain)
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
    }
}

/// The alert rules and the connection of one host.
struct SettingsTab: View {
    let vm: ServerViewModel
    let node: Node?
    @State private var tester = ServerTester()

    var body: some View {
        Group {
            if vm.liveSource == .cloud {
                Text("Rules of cloud hosts are set on the web.")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(WB.faint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(14)
            } else if let node {
                ServerDetailView(node: node, tester: tester, tab: .alerts)
                    .id(node.id)
            } else {
                ContentUnavailableView("No settings", systemImage: "gearshape")
            }
        }
    }
}
