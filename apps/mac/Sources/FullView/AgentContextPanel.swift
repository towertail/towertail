import SwiftUI

/// The panel on the right of the Agents tab: the context of the selected row.
struct AgentContextPanel: View {
    let tree: AgentTree
    @Bindable var model: AgentsModel
    var hostOS = ""
    /// False for a past sample: it has no detail and no stop.
    var live = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(WB.sidebar)
    }

    @ViewBuilder
    private var content: some View {
        if let id = model.selected {
            if let n = tree.node(id) {
                switch n.kind {
                case .driver: driver(n)
                case .session: session(n)
                case .process: process(n)
                case .idle: idle(n)
                }
            } else {
                hint("This row is not in the data now.")
            }
        } else {
            hint("Select a row to see its context.")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(WB.muted)
    }

    // MARK: Driver

    private func driver(_ n: AgentNode) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            head("Driver", n.title, sub: n.driver.map { $0.shortLabel })
            if let d = n.driver {
                let fields = d.fields + (d.pid.map { [("PID", "\($0)")] } ?? [])
                if !fields.isEmpty { block { dl(fields.map { Field($0.0, $0.1) }) } }
            } else {
                hint("No driver found. The agent may run detached.")
            }
            block("Usage") {
                dl([
                    Field("Sessions", "\(n.sessions)"), Field("CPU", AgentText.cpu(n.cpu)),
                    Field("Memory", AgentText.memory(n.rss)), Field("Processes", "\(n.procs)"),
                ])
            }
        }
    }

    // MARK: Session

    private func session(_ n: AgentNode) -> some View {
        let info = n.item?.session ?? n.idleItem?.session
        let kind = n.item?.kind ?? n.idleItem?.kind ?? ""
        let headless = n.item?.headless ?? n.idleItem?.headless
        let subParts = [
            [AgentNames.agent(kind), info?.version].compactMap { $0 }.joined(separator: " "),
            headless.map { $0 ? "headless" : "interactive" },
            info?.status,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        let parent = tree.parent(of: n.id).flatMap { tree.node($0) }
        return VStack(alignment: .leading, spacing: 16) {
            head(n.isSubAgent ? "Sub-agent session" : "Agent session", n.title, sub: subParts.joined(separator: " · "))
            if let over = n.over {
                Text("Over limit" + (over.since.map { " for \(AgentText.age(since: $0, now: Date()))" } ?? "") + ". Rule: \(Self.rule(over)).")
                    .font(.system(size: 12)).foregroundStyle(ThresholdTint.critical.color)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThresholdTint.critical.color, lineWidth: 1))
            }
            block("Usage · with all children") {
                dl(usageFields(n, heaviest: n.heaviest))
                detailNote(for: n)
            }
            block("Agent") {
                dl(agentFields(n, info: info, parent: parent))
            }
            if let drivers = n.item?.drivers, !drivers.isEmpty {
                block("Driver · outer to inner") { stack(drivers) }
            } else if let d = n.idleItem?.driver {
                block("Driver") { dl([Field("Kind", AgentNames.driver(d))]) }
            }
            block("Path") { crumbs(n) }
            actions(n)
        }
    }

    private func usageFields(_ n: AgentNode, heaviest: AgentNode?) -> [Field] {
        var out = [
            Field("CPU", "\(AgentText.cpu(n.cpu)) (\(String(format: "%.2f", n.cpu / 100)) cores)"),
            Field("Memory", AgentText.memory(n.rss)), Field("Processes", "\(n.procs)"),
        ]
        if let h = heaviest {
            out.append(Field("Heaviest", "\(h.title) · \(AgentText.cpu(h.ownCPU))", link: h.id))
        } else if let top = n.item?.top {
            out.append(Field("Heaviest", "\(top.name) · \(AgentText.cpu(top.cpuPct))"))
        }
        return out
    }

    private func agentFields(_ n: AgentNode, info: AgentSessionInfo?, parent: AgentNode?) -> [Field] {
        var out = [
            Field("Session ID", info?.id ?? "—", mono: true, copy: info?.id),
            Field("Model", info?.model ?? "—"),
            Field("PID", n.pid.map(String.init) ?? "—", mono: true),
            Field("Started", n.started.map { "\(AgentText.age(since: $0, now: Date())) ago" } ?? "—"),
            Field("Folder", n.item?.cwd ?? "—", mono: true),
        ]
        if n.isSubAgent {
            let p = (n.item?.parentPid ?? n.idleItem?.parentPid).map(String.init)
            out.append(Field("Parent", parent?.kind == .session ? parent!.title : (p.map { "pid \($0)" } ?? "—")))
        }
        return out
    }

    // MARK: Process

    private func process(_ n: AgentNode) -> some View {
        let p = n.proc
        let hasKids = !n.children.isEmpty
        var usage = [
            Field("CPU", AgentText.cpu(n.ownCPU) + " own" + (hasKids ? " · \(AgentText.cpu(n.cpu)) with children" : "")),
            Field("Memory", AgentText.memory(n.ownRSS) + " own" + (hasKids ? " · \(AgentText.memory(n.rss)) with children" : "")),
        ]
        if let t = p?.threads { usage.append(Field("Threads", "\(t)")) }
        if let c = p?.cwd { usage.append(Field("Folder", c, mono: true)) }
        let sub = ["pid \(n.pid ?? 0)", p?.user, n.started.map { "started \(AgentText.age(since: $0, now: Date())) ago" }]
            .compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 16) {
            head("Process", n.title, sub: sub, mono: true)
            if let cmd = p?.cmd, !cmd.isEmpty {
                Text(cmd)
                    .font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(WB.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(WB.border, lineWidth: 1))
            }
            block("Usage") { dl(usage) }
            block("Path") { crumbs(n) }
            actions(n)
        }
    }

    // MARK: Idle

    private func idle(_ n: AgentNode) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            head("Idle sessions", n.title, sub: "Sessions under 5% CPU and 500 MB. Open the row to see them.")
            block {
                dl([Field("CPU", AgentText.cpu(n.cpu)), Field("Memory", AgentText.memory(n.rss))])
            }
        }
    }

    // MARK: Stop

    @ViewBuilder
    private func detailNote(for n: AgentNode) -> some View {
        if let key = n.item?.key ?? n.idleItem?.key {
            if let error = model.detailErrors[key] {
                Text("The full process tree is not available: \(error)")
                    .font(.system(size: 11.5)).foregroundStyle(WB.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else if live, model.canStop, model.details[key] == nil {
                Text("Reading the full process tree…").font(.system(size: 11.5)).foregroundStyle(WB.muted)
            }
        }
    }

    /// The stop button with its inline confirm, and "Copy trace".
    @ViewBuilder
    private func actions(_ n: AgentNode) -> some View {
        let target = model.stopTarget(n.id, in: tree)
        VStack(alignment: .leading, spacing: 8) {
            if live, model.canStop, let target, model.confirmStop == n.id {
                confirm(n, target)
            } else {
                HStack(spacing: 8) {
                    if live, model.canStop {
                        Button(stopLabel(n, target)) { model.confirmStop = n.id }
                            .buttonStyle(PanelButton(danger: true))
                            .disabled(target == nil || model.stopping)
                    }
                    Button("Copy trace") { model.copyTrace(n.id, in: tree) }
                        .buttonStyle(PanelButton())
                }
            }
            if let r = model.stopResult, r.id == n.id, case .failure = r.outcome {
                Text(r.text)
                    .font(.system(size: 12)).foregroundStyle(ThresholdTint.critical.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func stopLabel(_ n: AgentNode, _ target: TreeStopTarget?) -> String {
        let kids = max(0, (target?.count ?? 1) - 1)
        let base = n.kind == .session ? "Stop session" : "Stop \(n.title)"
        return base + (kids > 0 ? " and \(kids) \(kids == 1 ? "child" : "children")" : "")
    }

    private func confirm(_ n: AgentNode, _ target: TreeStopTarget) -> some View {
        let what = AgentStopReport.processes(target.count)
        let grace = Int(target.grace)
        return VStack(alignment: .leading, spacing: 8) {
            Text(hostOS == "windows"
                 ? "Stop \(what) with taskkill /T. Force them after \(grace) s."
                 : "Send SIGTERM to \(what), deepest first. SIGKILL after \(grace) s.")
                .font(.system(size: 12)).foregroundStyle(WB.muted)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.stopPreview(target))
                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(WB.faint)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Stop \(what)") { Task { await model.stop(n.id, in: tree) } }
                    .buttonStyle(PanelButton(danger: true, solid: true))
                    .disabled(model.stopping)
                Button("Cancel") { model.confirmStop = nil }
                    .buttonStyle(PanelButton())
                    .disabled(model.stopping)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(WB.border, lineWidth: 1))
    }

    // MARK: Parts

    private struct Field {
        let label: String
        let value: String
        var mono = false
        var copy: String?
        var link: AgentRowID?

        init(_ label: String, _ value: String, mono: Bool = false, copy: String? = nil, link: AgentRowID? = nil) {
            self.label = label
            self.value = value
            self.mono = mono
            self.copy = copy
            self.link = link
        }
    }

    private func head(_ kind: String, _ title: String, sub: String?, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            KLabel(kind)
            Text(title)
                .font(mono ? .system(size: 14, weight: .semibold, design: .monospaced) : .system(size: 15, weight: .semibold))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let sub, !sub.isEmpty {
                Text(sub).font(.system(size: 12)).foregroundStyle(WB.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func block(_ title: String? = nil, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title { KLabel(title) }
            content()
        }
    }

    private func dl(_ fields: [Field]) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(fields.indices, id: \.self) { i in
                let f = fields[i]
                GridRow {
                    Text(f.label).font(.system(size: 11, design: .monospaced)).foregroundStyle(WB.faint)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let id = f.link {
                            Button {
                                model.select(id, reveal: true, in: tree)
                            } label: {
                                Text(f.value).underline()
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(f.value).textSelection(.enabled)
                        }
                        if let c = f.copy {
                            Button("copy") { model.copySessionID(c) }
                                .buttonStyle(.plain).underline()
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(WB.faint)
                        }
                    }
                    .font(f.mono ? .system(size: 11.5, design: .monospaced) : .system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func stack(_ drivers: [AgentDriver]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(drivers.indices, id: \.self) { i in
                let d = drivers[i]
                let primary = d.primary == true
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(d.displayName + (d.pid.map { " · pid \($0)" } ?? ""))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        if primary { Text("PRIMARY").font(.system(size: 10, design: .monospaced)).tracking(0.8).foregroundStyle(WB.faint) }
                    }
                    if !d.fields.isEmpty { dl(d.fields.map { Field($0.0, $0.1) }) }
                }
                .padding(.leading, 12).padding(.bottom, 10)
                .overlay(alignment: .topLeading) {
                    Circle().fill(primary ? Color.primary : WB.sidebar)
                        .overlay(Circle().stroke(primary ? Color.primary : WB.faint, lineWidth: 1))
                        .frame(width: 7, height: 7).offset(x: -3.5, y: 6)
                }
            }
        }
        .overlay(alignment: .leading) { Rectangle().fill(WB.border).frame(width: 1) }
        .padding(.leading, 3)
    }

    private func crumbs(_ n: AgentNode) -> some View {
        let path = tree.path(to: n.id)
        return FlowText {
            ForEach(path.indices, id: \.self) { i in
                let p = path[i]
                if p.id == n.id {
                    Text(Self.crumb(p))
                } else {
                    Button { model.select(p.id, reveal: true, in: tree) } label: { Text(Self.crumb(p)).underline() }
                        .buttonStyle(.plain)
                    Text("›").foregroundStyle(WB.faint)
                }
            }
        }
    }

    private static func crumb(_ n: AgentNode) -> String {
        switch n.kind {
        case .driver: return n.title
        case .session: return (n.isSubAgent ? "sub-agent " : "") + AgentNames.agent(n.item?.kind ?? n.idleItem?.kind ?? "") + " \(n.pid ?? 0)"
        case .process: return "\(n.title) \(n.pid ?? 0)"
        case .idle: return n.title
        }
    }

    private static func rule(_ o: AgentOver) -> String {
        switch o.limit {
        case "sessionCpu": return "session CPU"
        case "sessionHost": return "session share of the host CPU"
        case "sessionMem": return "session memory"
        case "totalCpu": return "CPU of all AI sessions"
        default: return o.limit
        }
    }
}

/// Wraps its children in lines, like text.
private struct FlowText<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        FlowLayout(spacing: 4) { content }
            .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(WB.muted)
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let r = arrange(width: bounds.width, subviews: subviews)
        for (i, f) in r.frames.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        var frames: [CGRect] = []
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0, x + sz.width > width { x = 0; y += rowH + spacing; rowH = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowH), frames)
    }
}

private struct PanelButton: ButtonStyle {
    var danger = false
    /// A filled red button, for the final stop.
    var solid = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let red = ThresholdTint.critical.color
        configuration.label
            .font(.system(size: 12))
            .foregroundStyle(solid ? Color.white : (danger ? red : Color.primary))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(
                solid ? red.opacity(configuration.isPressed ? 0.8 : 1) : (configuration.isPressed ? WB.hover : WB.surface),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(danger ? red : WB.border, lineWidth: 1))
            .opacity(enabled ? 1 : 0.5)
    }
}
