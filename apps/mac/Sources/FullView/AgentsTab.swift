import SwiftUI

/// AI sessions of the host as one tree table, with a context panel.
struct AgentsTab: View {
    let vm: ServerViewModel
    @Bindable var model: FullViewModel
    let node: Node?
    let cloud: (any CloudHistoryLoader)?

    /// REST points of the AI CPU chart of a Cloud host, in percent of one core.
    @State private var cloudPoints: [MetricPoint] = []

    private var agents: AgentsModel { model.agents }

    private var at: Date? {
        if case .pinned(let t) = model.mode { return t }
        return nil
    }

    var body: some View {
        let tree = agents.tree(vm: vm, at: at)
        Group {
            if !vm.agentsAvailable, let node, node.hasSSH || node.isCloud {
                UpdateSamplerCard(node: node).padding(12)
            } else if !vm.agentsAvailable {
                message("This host sends no AI session data.")
            } else if tree.summary.sessions == 0 {
                message("No AI session runs on this host.")
            } else {
                content(tree)
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 12)
        .overlay(alignment: .bottom) { toast }
        .task(id: tree.roots.map(\.id)) { agents.sync(with: tree) }
        .task(id: ChartKey(host: vm.id, end: Self.grid(at ?? Date()), cloud: cloud != nil)) { await loadCloudChart() }
        .task(id: FollowKey(host: vm.id, ssh: node?.hasSSH == true, reloads: agents.reloads,
                            session: at == nil ? agents.detailKey(of: agents.selected, in: tree) : nil)) {
            agents.ensureClient(host: vm.id, ssh: node?.hasSSH == true) { makeAgentHostClient(for: node, cloud: cloud) }
            if let key = agents.detailKey(of: agents.selected, in: tree), at == nil { await agents.follow(key) }
        }
    }

    /// Restarts the detail read on a new host or session.
    private struct FollowKey: Hashable {
        let host: UUID
        let ssh: Bool
        let reloads: Int
        let session: AgentKey?
    }

    private static let chartSpan: TimeInterval = 600

    private struct ChartKey: Hashable {
        let host: UUID
        let end: Date
        let cloud: Bool
    }

    private static func grid(_ d: Date) -> Date {
        Date(timeIntervalSince1970: (d.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    /// Reads `agent_cpu` (percent of the host) and keeps it in percent of one core.
    private func loadCloudChart() async {
        guard let cloud else {
            cloudPoints = []
            return
        }
        let end = Self.grid(at ?? Date())
        let window = end.addingTimeInterval(-Self.chartSpan)...end
        guard let r = try? await cloud.window(host: vm.id, metrics: ["agent_cpu"], window: window, step: .seconds(10)),
              !Task.isCancelled else { return }
        let cores = Double(max(vm.cpuCores ?? 1, 1))
        cloudPoints = (r.series["agent_cpu"] ?? []).map { MetricPoint(t: $0.ts, v: $0.value * cores) }
    }

    /// Cloud: the REST points, then the live points after the last one.
    private func chartPoints(_ window: ClosedRange<Date>) -> [MetricPoint] {
        let live = vm.agents.cpuPoints(in: window)
        guard cloud != nil else { return live }
        let rest = cloudPoints.filter { window.contains($0.t) }
        guard let last = rest.last else { return live }
        return rest + live.filter { $0.t > last.t }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func content(_ tree: AgentTree) -> some View {
        let shown = agents.shown(tree)
        return VStack(spacing: 0) {
            header(tree.summary)
            Divider().overlay(WB.border)
            tools(tree)
            Divider().overlay(WB.border)
            HStack(spacing: 0) {
                AgentTreeGrid(
                    rows: agents.rows(in: shown), selected: agents.selected, cores: vm.cpuCores, filter: agents.filter,
                    onToggle: { agents.toggle($0) },
                    onSelect: { agents.select($0) },
                    onKey: { key in handle(key, shown) }
                )
                Divider().overlay(WB.border)
                AgentContextPanel(tree: tree, model: agents, node: node, cloud: cloud, live: at == nil).frame(width: 340)
            }
        }
        .background(WB.bg, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(WB.border, lineWidth: 1))
    }

    private func handle(_ key: KeyEquivalent, _ shown: AgentTree) -> KeyPress.Result {
        switch key {
        case .downArrow: agents.moveDown(agents.rows(in: shown))
        case .upArrow: agents.moveUp(agents.rows(in: shown))
        case .rightArrow: agents.openOrDescend(in: shown)
        case .leftArrow: agents.closeOrAscend(in: shown)
        case .return, .space: agents.toggleSelected(in: shown)
        default: return .ignored
        }
        return .handled
    }

    // MARK: Header

    private func header(_ s: AgentSummary) -> some View {
        let cores = max(vm.cpuCores ?? 1, 1)
        let maxCPU = Double(cores) * 100
        return HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                KLabel("AI sessions")
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(AgentText.cpu(s.cpu)).font(.system(size: 20, weight: .semibold, design: .monospaced))
                    Text("CPU · \(String(format: "%.1f", s.cpu / 100))" + (vm.cpuCores.map { " of \($0) cores" } ?? " cores")
                         + " · \(AgentText.memory(s.rss)) memory")
                        .font(.system(size: 12.5)).foregroundStyle(WB.muted)
                }
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        Rectangle().fill(Color.primary).frame(width: geo.size.width * min(1, s.cpu / maxCPU))
                        Rectangle().fill(WB.faint.opacity(0.5)).frame(width: geo.size.width * min(max(0, 1 - s.cpu / maxCPU), s.otherCPU / maxCPU))
                        Spacer(minLength: 0)
                    }
                    .background(WB.hover)
                    .clipShape(Capsule())
                }
                .frame(maxWidth: 520).frame(height: 6)
                .help("Host CPU: AI sessions, other processes, free")
                Text("\(s.active) active of \(s.sessions) sessions · \(s.procs) processes · other processes \(AgentText.cpu(s.otherCPU))")
                    .font(.system(size: 12.5)).foregroundStyle(WB.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            chart.frame(width: 340)
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
    }

    private var chart: some View {
        let end = at ?? Date()
        let window = end.addingTimeInterval(-Self.chartSpan)...end
        let pts = chartPoints(window)
        let top = max(100, (((pts.map(\.v).max() ?? 0) / 100).rounded(.up)) * 100)
        return VStack(alignment: .leading, spacing: 2) {
            KLabel("AI CPU · last 10 min")
            MetricChart(
                series: [ChartSeries(name: "AI CPU", color: WB.cpu, points: pts)], xDomain: window,
                warn: nil, critical: nil, hoverAt: nil, pinnedAt: nil, yDomain: 0...top,
                yAxisLabel: { "\(Int($0.rounded()))%" }, valueFormat: { AgentText.cpu($0) }, showsTooltip: false
            )
            .frame(height: 64)
        }
    }

    // MARK: Tools

    private func tools(_ tree: AgentTree) -> some View {
        @Bindable var a = agents
        return HStack(spacing: 8) {
            KLabel("Group")
            WBSegments(items: AgentGrouping.allCases, selection: $a.grouping, label: \.displayName)
            Button("Expand all") { agents.expandAll(in: tree) }.buttonStyle(ToolButton())
            Button("Collapse all") { agents.collapseAll() }.buttonStyle(ToolButton())
            Spacer(minLength: 8)
            TextField("Filter: title, command, pid", text: $a.filter)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9).padding(.vertical, 5)
                .frame(width: 220)
                .background(WB.surface, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(WB.border, lineWidth: 1))
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    @ViewBuilder
    private var toast: some View {
        if let text = agents.notice {
            Text(text)
                .font(.system(size: 12.5)).foregroundStyle(WB.bg)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.primary, in: RoundedRectangle(cornerRadius: 8))
                .padding(.bottom, 20)
                .transition(.opacity)
        }
    }
}

private struct ToolButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(configuration.isPressed ? WB.hover : WB.surface, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(WB.border, lineWidth: 1))
    }
}
