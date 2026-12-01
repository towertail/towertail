import SwiftUI

/// The tree table: Name, CPU, Memory, Procs, Time. Rows are in a `LazyVStack`, not a `Table`,
/// because the open state and the keys need full control.
struct AgentTreeGrid: View {
    let rows: [AgentVisibleRow]
    let selected: AgentRowID?
    let cores: Int?
    let filter: String
    let onToggle: (AgentRowID) -> Void
    let onSelect: (AgentRowID) -> Void
    /// Handles the tree keys. Returns `.handled` so the window does not move the pin (D22).
    let onKey: (KeyEquivalent) -> KeyPress.Result

    @FocusState private var focused: Bool

    private static let cpuW: CGFloat = 120, memW: CGFloat = 84, procW: CGFloat = 64, timeW: CGFloat = 76

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(WB.border)
            if rows.isEmpty {
                Text(filter.isEmpty ? "No rows." : "No row matches \"\(filter)\".")
                    .font(.system(size: 12.5)).foregroundStyle(WB.muted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                Spacer(minLength: 0)
            } else {
                list
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(phases: [.down, .repeat]) { press in
            switch press.key {
            case .upArrow, .downArrow, .leftArrow, .rightArrow, .return, .space: return onKey(press.key)
            default: return .ignored
            }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            KLabel("Name").padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading)
            KLabel("CPU").lineLimit(1).fixedSize().padding(.horizontal, 10).frame(width: Self.cpuW, alignment: .trailing)
            KLabel("Memory").lineLimit(1).fixedSize().padding(.horizontal, 10).frame(width: Self.memW, alignment: .trailing)
            KLabel("Procs").lineLimit(1).fixedSize().padding(.horizontal, 10).frame(width: Self.procW, alignment: .trailing)
            KLabel("Time").lineLimit(1).fixedSize().padding(.horizontal, 10).frame(width: Self.timeW, alignment: .trailing)
        }
        .padding(.vertical, 7)
    }

    private var list: some View {
        let maxCPU = Double(min(max(cores ?? 8, 1), 8)) * 100
        let now = Date()
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        AgentRowView(
                            row: row, selected: row.id == selected, maxCPU: maxCPU, now: now,
                            cpuW: Self.cpuW, memW: Self.memW, procW: Self.procW, timeW: Self.timeW,
                            onToggle: { onToggle(row.id) },
                            onSelect: { focused = true; onSelect(row.id) }
                        )
                        .id(row.id)
                    }
                }
            }
            .onChange(of: selected) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }
}

private struct AgentRowView: View {
    let row: AgentVisibleRow
    let selected: Bool
    let maxCPU: Double
    let now: Date
    let cpuW: CGFloat, memW: CGFloat, procW: CGFloat, timeW: CGFloat
    let onToggle: () -> Void
    let onSelect: () -> Void

    @State private var hovering = false

    private var n: AgentNode { row.node }
    private var isOver: Bool { n.over != nil }
    private var strong: Bool { n.kind == .driver || n.kind == .session }

    var body: some View {
        HStack(spacing: 0) {
            name.frame(maxWidth: .infinity, alignment: .leading)
            cpu.frame(width: cpuW, alignment: .trailing)
            num(AgentText.memory(n.rss)).frame(width: memW, alignment: .trailing)
            num("\(n.procs)").frame(width: procW, alignment: .trailing)
            num(n.kind == .idle ? "" : AgentText.age(since: n.started, now: now)).frame(width: timeW, alignment: .trailing)
        }
        .frame(minHeight: 34)
        .background(selected ? WB.border : hovering ? WB.hover : .clear)
        .overlay(alignment: .bottom) { Rectangle().fill(WB.border).frame(height: 1) }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { onToggle() }
        .onTapGesture { onSelect() }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var name: some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                ForEach(0..<row.depth, id: \.self) { _ in
                    Rectangle().fill(WB.border).frame(width: 1).padding(.leading, 7).padding(.trailing, 8)
                }
            }
            chevron
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(n.title)
                    .font(titleFont)
                    .foregroundStyle(n.kind == .idle ? WB.muted : Color.primary)
                    .lineLimit(1).truncationMode(.tail)
                Text(n.subtitle)
                    .font(.system(size: 12)).foregroundStyle(WB.faint)
                    .lineLimit(1).fixedSize()
                if let over = n.over {
                    Text("over limit" + (over.since.map { " · \(AgentText.age(since: $0, now: now))" } ?? ""))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(ThresholdTint.critical.color)
                        .lineLimit(1).fixedSize()
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    private var titleFont: Font {
        switch n.kind {
        case .driver: return .system(size: 13, weight: .semibold)
        case .session: return .system(size: 13, weight: .medium)
        case .process: return .system(size: 12, design: .monospaced)
        case .idle: return .system(size: 13)
        }
    }

    @ViewBuilder
    private var chevron: some View {
        if n.children.isEmpty {
            Color.clear.frame(width: 18, height: 18)
        } else {
            Button(action: onToggle) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .rotationEffect(.degrees(row.isOpen ? 90 : 0))
                    .foregroundStyle(WB.faint)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(row.isOpen ? "Close" : "Open")
        }
    }

    private var cpu: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                Capsule().fill(WB.hover)
                Capsule().fill(isOver ? ThresholdTint.critical.color : WB.faint)
                    .frame(width: 42 * min(1, n.cpu / maxCPU))
            }
            .frame(width: 42, height: 4)
            Text(AgentText.cpu(n.cpu))
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced).monospacedDigit())
                .foregroundStyle(isOver ? ThresholdTint.critical.color : Color.primary)
                .frame(minWidth: 48, alignment: .trailing)
        }
        .padding(.horizontal, 10)
    }

    private func num(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 12, design: .monospaced).monospacedDigit())
            .foregroundStyle(strong ? Color.primary : WB.muted)
            .padding(.horizontal, 10)
    }
}
