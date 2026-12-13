import SwiftUI

/// "What changed" sub-tab of DISK: the folders that changed between two
/// stored scans of the scope. For a Cloud host the server compares the scans.
struct DiskChangesView<Leading: View>: View {
    @Bindable var model: DiskChangesModel
    /// "~" and the mounts of the host.
    let scopeChoices: [String]
    /// Sets the scope. The default sets only the scope of this model.
    var onScope: ((String) -> Void)?
    /// The sub-tab picker, at the start of the toolbar row.
    @ViewBuilder var leading: () -> Leading

    var body: some View {
        VStack(spacing: 14) {
            toolbar
            card.frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .onChange(of: model.revision) { model.reload() }
        .task(id: ObjectIdentifier(model)) { await model.watch() }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            leading()
            scopeMenu
            Spacer()
            Group {
                if let at = model.newestAt {
                    let n = model.scanCount
                    Text("Scanned \(UsageText.ago(at)) · \(n) \(n == 1 ? "scan" : "scans") kept\(model.inCloud ? " on the server" : "")")
                } else if model.loading {
                    Text("Loading scans…")
                } else {
                    Text("Not scanned yet")
                }
            }
            .font(.system(size: 13)).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(height: 36)
    }

    private var scopeMenu: some View {
        Menu {
            ForEach(scopeChoices, id: \.self) { s in
                Button {
                    if let onScope { onScope(s) } else { model.setScope(s) }
                } label: {
                    Label(s, systemImage: s == model.scope ? "checkmark" : "")
                }
            }
        } label: {
            Text("Scope  ").foregroundColor(.secondary)
                + Text(model.scope).font(.system(size: 13, design: .monospaced))
        }
        .menuStyle(.button)
        .fixedSize()
        .help("The folder to compare")
    }

    // MARK: Card

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            head
            Divider().overlay(UsagePalette.border)
            if let delta = model.delta {
                tools
                list
                Divider().overlay(UsagePalette.border)
                footer(delta)
            } else {
                empty
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(UsagePalette.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(UsagePalette.border))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var head: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Text(caption).font(.system(size: 14)).foregroundStyle(.secondary)
                chips
            }
            Spacer(minLength: 0)
            if let d = model.delta {
                let total = d.usedChange ?? d.change
                VStack(alignment: .trailing, spacing: 4) {
                    Text(DiskSize.signed(total))
                        .font(.system(size: 44, weight: .semibold, design: .monospaced))
                        .foregroundStyle(total < 0 ? UsagePalette.shrink : UsagePalette.grow)
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text(totalSub(d)).font(.system(size: 14)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 16)
    }

    private var caption: String {
        guard let d = model.delta else { return "Compare two scans of \(model.scope)" }
        return "Scan A \(model.when(d.from.finishedAt)) → scan B \(model.when(d.to.finishedAt))"
    }

    private func totalSub(_ d: DiskScanDelta) -> String {
        let counts = "\(model.grewCount) grew · \(model.shrankCount) shrank"
        guard d.usedChange != nil, let a = d.from.used, let b = d.to.used else {
            return "in \(model.scope) · \(counts)"
        }
        return "used \(DiskSize.text(a)) → \(DiskSize.text(b)) · \(counts)"
    }

    private var chips: some View {
        HStack(spacing: 6) {
            ForEach(DiskDeltaRange.allCases) { r in
                let on = r == model.range && model.delta != nil
                let ok = model.available(r)
                Button(r.label) { model.range = r }
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .foregroundStyle(on ? UsagePalette.primaryFG : Color.primary)
                    .background(on ? UsagePalette.primaryBG : UsagePalette.well, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(on ? .clear : UsagePalette.border))
                    .opacity(ok ? 1 : 0.4)
                    .disabled(!ok)
                    .help(ok ? "" : r.missingHelp)
            }
        }
    }

    private var tools: some View {
        HStack {
            Text("Folders that changed, the largest change first").font(.system(size: 15, weight: .bold))
            Spacer()
            Toggle("Show folders that shrank", isOn: $model.showShrunk)
                .toggleStyle(.checkbox)
                .font(.system(size: 13)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 8)
    }

    // MARK: Rows

    private static var barWidth: CGFloat { 240 }

    private var list: some View {
        let lines = model.lines
        let scale = max(model.barScale, 1)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Folder").frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(width: Self.barWidth, height: 1)
                Text("Change").frame(width: 90, alignment: .trailing)
                Text("Now").frame(width: 80, alignment: .trailing)
            }
            .font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
            .padding(.horizontal, 22).padding(.vertical, 6)
            Divider().overlay(UsagePalette.border).padding(.horizontal, 12)
            if lines.isEmpty {
                Text(model.showShrunk ? "No folder changed." : "No folder grew. Show the folders that shrank to see more.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22).padding(.vertical, 14)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(lines) { line in
                        switch line {
                        case .row(let r, let depth): row(r, depth: depth, scale: scale)
                        case .gap(let g): gapRow(g, scale: scale)
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }
        }
    }

    private func row(_ r: DiskDeltaRow, depth: Int, scale: Int64) -> some View {
        let open = model.expanded.contains(r.id)
        let kids = !r.children.isEmpty || r.more
        return DeltaRowLayout(
            name: HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .foregroundStyle(.secondary)
                    .opacity(kids ? 1 : 0)
                    .frame(width: 14)
                Text(r.name).lineLimit(1).truncationMode(.middle)
                if r.isFile { DeltaTag(text: "file", color: .secondary) }
                if r.status == .new { DeltaTag(text: "new", color: UsagePalette.added) }
                if r.status == .gone { DeltaTag(text: "removed", color: UsagePalette.shrink) }
                if r.estimate { DeltaTag(text: "estimate", color: UsagePalette.gap) }
            }
            .padding(.leading, CGFloat(depth) * 18),
            bar: DeltaBar(change: r.change, scale: scale, striped: r.estimate),
            change: r.change,
            now: r.toBytes.map(DiskSize.text) ?? "—"
        )
        .contentShape(Rectangle())
        .onTapGesture { if kids { model.toggle(r.id) } }
        .help(r.path)
    }

    private func gapRow(_ g: DiskDeltaGap, scale: Int64) -> some View {
        DeltaRowLayout(
            name: HStack(spacing: 6) {
                Color.clear.frame(width: 14, height: 1)
                Text("Space that no folder holds").lineLimit(1)
            },
            bar: DeltaBar(change: g.change, scale: scale, striped: true),
            change: g.change,
            now: DiskSize.text(g.to)
        )
        .help("Used space of the disk minus the scanned bytes: system files, snapshots and folders the scan could not read.")
    }

    // MARK: Footer and empty state

    private func footer(_ d: DiskScanDelta) -> some View {
        var text = "Click a folder to see its children. The striped row is space that no folder holds. An estimate is a folder that one scan left out because it was small."
        if d.truncated { text += " Only the \(DiskScanDelta.maxRows) largest changes show." }
        return Text(text)
            .font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 22).padding(.vertical, 10)
    }

    @ViewBuilder
    private var empty: some View {
        if let error = model.error {
            VStack(alignment: .leading, spacing: 10) {
                Text("No compare").font(.system(size: 18, weight: .bold))
                Text(error).font(.system(size: 13)).foregroundStyle(UsagePalette.reviewChipFG)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 22).padding(.vertical, 18)
        } else if model.loading {
            Text("Loading the scans from the server…")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .padding(.horizontal, 22).padding(.vertical, 18)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text(model.scanCount == 0 ? "No scan yet" : "Only one scan").font(.system(size: 18, weight: .bold))
                Text(model.scanCount == 0
                     ? "Scan \(model.scope) on the Usage tab. Scan again later to see what changed."
                     : "Scan again later to see what changed.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 22).padding(.vertical, 18)
        }
    }
}

/// The columns of one line: name, bar, change and size now.
private struct DeltaRowLayout<Name: View>: View {
    let name: Name
    let bar: DeltaBar
    let change: Int64
    let now: String
    @State private var hover = false

    var body: some View {
        HStack(spacing: 12) {
            name.frame(maxWidth: .infinity, alignment: .leading)
            bar.frame(width: 240, height: 10)
            Text(DiskSize.signed(change))
                .fontWeight(.semibold)
                .foregroundStyle(change < 0 ? UsagePalette.shrink : UsagePalette.grow)
                .frame(width: 90, alignment: .trailing)
            Text(now).foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
        }
        .font(.system(size: 13, design: .monospaced))
        .lineLimit(1)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(hover ? UsagePalette.well : .clear, in: RoundedRectangle(cornerRadius: 8))
        .onHover { hover = $0 }
    }
}

private struct DeltaBar: View {
    let change: Int64
    let scale: Int64
    /// The gap and the estimates.
    let striped: Bool

    var body: some View {
        GeometryReader { geo in
            let w = max(2, geo.size.width * CGFloat(Double(change.magnitude) / Double(max(scale, 1))))
            Canvas { ctx, size in
                let r = CGRect(x: 0, y: 0, width: min(w, size.width), height: size.height)
                let shape = Path(roundedRect: r, cornerRadius: 3)
                if striped {
                    TreemapView.stripes(r, shape: shape, angle: 135, a: UsagePalette.gap, b: .clear, band: 3, in: &ctx)
                } else {
                    ctx.fill(shape, with: .color(change < 0 ? UsagePalette.shrink : UsagePalette.grow))
                }
            }
        }
    }
}

private struct DeltaTag: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(color))
            .fixedSize()
    }
}

/// Colors of "What changed", from the design.
extension UsagePalette {
    static let grow = dyn(light: hex(0xE07800), dark: hex(0xFF9F0A))
    static let shrink = dyn(light: hex(0x1F9D45), dark: hex(0x30D158))
    static let added = dyn(light: hex(0x0066D6), dark: hex(0x0A84FF))
    static let gap = dyn(light: hex(0x8A8C96), dark: hex(0x6D7079))
}
