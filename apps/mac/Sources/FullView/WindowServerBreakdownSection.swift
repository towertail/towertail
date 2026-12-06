import Charts
import SwiftUI

/// "Who makes it draw": the load of WindowServer by app and by window.
struct WindowServerBreakdownSection: View {
    @Bindable var model: WindowServerBreakdownModel
    @State private var open: Int32?

    private static let chartSeries = 5

    /// Maps an app to its color. Index 0 is the biggest share.
    private struct Colors {
        let order: [Int32]
        private let palette: [Color] = [WB.mem, WB.netOut, WB.disk, WB.cpu, WB.pin, WB.write, WB.load, WB.health]

        init(order: [Int32]) { self.order = order }

        func color(_ pid: Int32) -> Color {
            if pid == AppShare.otherPID { return WB.muted }
            guard let i = order.firstIndex(of: pid) else { return WB.faint }
            return palette[i % palette.count]
        }
    }

    private var rough: Bool { model.latest.map { $0.mode == .rough } ?? !model.granted }

    var body: some View {
        let colors = Colors(order: model.appOrder)
        VStack(alignment: .leading, spacing: 10) {
            tiles
            HStack(spacing: 8) {
                KLabel("Who makes it draw")
                WBChip(text: rough ? "rough" : "estimate · last 30 s", color: WB.pin)
                Spacer(minLength: 0)
            }
            WBSegments(
                items: BreakdownView.allCases, selection: $model.view, label: \.displayName,
                isEnabled: { $0 == .apps || !rough }
            )
            if rough { roughBlock }
            if let error = model.error {
                Text(error).font(.system(size: 11)).foregroundStyle(ThresholdTint.warn.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let r = model.latest {
                if r.apps.isEmpty {
                    note(rough ? "No GPU use or render helper CPU in the last reading."
                               : "No pixels changed in the last reading.")
                } else {
                    shareBar(r.apps, colors)
                    if model.view == .apps { appRows(r.apps, colors) } else { windowRows(r.windows, colors) }
                }
            } else {
                note("Reading the screen for a few seconds…")
            }
            if model.history.count > 1 { historyChart(colors) }
            footer
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Who makes WindowServer draw")
    }

    // MARK: Tiles

    private var tiles: some View {
        let r = model.latest
        return HStack(spacing: 6) {
            tile("CPU", r.map { String(format: "%.1f%%", $0.wsCPU) })
            tile("GPU", r?.wsGPU.map { String(format: "%.1f%%", $0) })
            tile("Frames/s", r?.framesPerSec.map { String(format: "%.0f", $0) })
            tile("Changed", r?.changedMpxPerSec.map { String(format: "%.0f", $0) }, unit: "Mpx/s")
        }
    }

    private func tile(_ label: String, _ value: String?, unit: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label.uppercased())
                .font(.system(size: 9.5, weight: .medium, design: .monospaced)).foregroundStyle(WB.faint)
                .lineLimit(1).minimumScaleFactor(0.8)
            Text(value ?? "—").font(.system(size: 15, weight: .semibold).monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(unit ?? " ").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(WB.faint).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 7).padding(.vertical, 6)
        .background(WB.bg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(WB.border, lineWidth: 1))
    }

    // MARK: Rough mode

    private var roughBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("The split uses GPU time and the CPU of render helpers. Allow Screen Recording to measure the changed pixels of each window.")
                .font(.system(size: 11)).foregroundStyle(WB.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(action: model.requestAccess) {
                    Text("Allow Screen Recording")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(WB.bg, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(WB.border, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHandOnHover()
            }
            Text("macOS can ask you to quit and reopen Towertail.")
                .font(.system(size: 11)).foregroundStyle(WB.faint)
        }
    }

    // MARK: Bar and rows

    private func shareBar(_ apps: [AppShare], _ colors: Colors) -> some View {
        GeometryReader { geo in
            let gap: CGFloat = 2
            let room = max(geo.size.width - gap * CGFloat(max(apps.count - 1, 0)), 0)
            HStack(spacing: gap) {
                ForEach(apps) { a in
                    colors.color(a.appPID).frame(width: max(2, room * a.share))
                }
            }
        }
        .frame(height: 12)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityElement()
        .accessibilityLabel("Share of WindowServer load by app")
    }

    private func appRows(_ apps: [AppShare], _ colors: Colors) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(apps) { a in
                let isOpen = open == a.appPID
                VStack(alignment: .leading, spacing: 0) {
                    Divider().overlay(WB.border)
                    Button { open = isOpen ? nil : a.appPID } label: { appHead(a, isOpen, colors) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(a.name), \(Self.percent(a.share))")
                        .accessibilityHint(isOpen ? "Hides the windows" : "Shows the windows")
                    if isOpen { appDetail(a, colors) }
                }
            }
        }
    }

    private func appHead(_ a: AppShare, _ isOpen: Bool, _ colors: Colors) -> some View {
        HStack(spacing: 7) {
            Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(WB.faint).frame(width: 10)
            Circle().fill(colors.color(a.appPID)).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 1) {
                Text(a.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text(Self.summary(a)).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(WB.faint).lineLimit(1)
                if a.softwareCompositing { softwareBadge }
            }
            Spacer(minLength: 2)
            ZStack(alignment: .leading) {
                Capsule().fill(WB.border)
                GeometryReader { g in
                    Capsule().fill(colors.color(a.appPID)).frame(width: g.size.width * min(max(a.share, 0), 1))
                }
            }
            .frame(width: 44, height: 5)
            Text(Self.percent(a.share)).font(.system(size: 12, weight: .semibold).monospacedDigit())
                .lineLimit(1).frame(width: 40, alignment: .trailing)
            Text(String(format: "%.1f%%", a.estimateCPU)).font(.system(size: 11, design: .monospaced))
                .foregroundStyle(WB.muted).frame(width: 38, alignment: .trailing)
        }
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }

    private var softwareBadge: some View {
        Text("SOFTWARE COMPOSITING")
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundStyle(ThresholdTint.warn.color)
            .padding(.horizontal, 4)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(ThresholdTint.warn.color, lineWidth: 1))
    }

    private func appDetail(_ a: AppShare, _ colors: Colors) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(a.windows.prefix(6)) { w in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Self.title(w.window)).font(.system(size: 11.5)).lineLimit(1)
                    Spacer(minLength: 2)
                    Text(Self.size(w.window)).foregroundStyle(WB.faint)
                    Text(w.fps.map(Self.fps) ?? "—").frame(width: 46, alignment: .trailing)
                    Text(w.changedPct.map { String(format: "%.0f%%", $0) } ?? "").foregroundStyle(WB.muted)
                        .frame(width: 34, alignment: .trailing)
                }
                .font(.system(size: 11, design: .monospaced))
            }
            if a.windows.count > 6 {
                Text("+ \(a.windows.count - 6) more").font(.system(size: 11, design: .monospaced)).foregroundStyle(WB.faint)
            }
            if !a.isOther { Text(Self.cost(a)).font(.system(size: 11, design: .monospaced)).foregroundStyle(WB.faint) }
            if a.softwareCompositing {
                (Text("Runs with ") + Text("--disable-gpu-compositing").font(.system(size: 11, design: .monospaced))
                 + Text(" or ") + Text("--use-gl=disabled").font(.system(size: 11, design: .monospaced))
                 + Text(". Each frame goes to WindowServer as plain pixels. Remove the flags to move this work to the GPU."))
                    .font(.system(size: 11.5)).foregroundStyle(WB.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ThresholdTint.warn.color, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
            }
        }
        .padding(.leading, 34).padding(.bottom, 8)
    }

    private func windowRows(_ rows: [WindowShare], _ colors: Colors) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Spacer().frame(width: 16)
                Text("WINDOW"); Spacer(minLength: 2)
                Text("SIZE").frame(width: 66, alignment: .trailing)
                Text("FPS").frame(width: 34, alignment: .trailing)
                Text("SHARE").frame(width: 40, alignment: .trailing)
            }
            .font(.system(size: 9.5, weight: .medium, design: .monospaced)).foregroundStyle(WB.faint)
            .padding(.vertical, 4)
            ForEach(rows.prefix(12)) { w in
                VStack(alignment: .leading, spacing: 0) {
                    Divider().overlay(WB.border)
                    HStack(spacing: 6) {
                        Circle().fill(colors.color(w.appPID)).frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Self.title(w.window)).font(.system(size: 12)).lineLimit(1)
                            Text("\(w.window.ownerName) · layer \(w.window.layer)")
                                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(WB.faint).lineLimit(1)
                        }
                        Spacer(minLength: 2)
                        Text(Self.size(w.window)).foregroundStyle(WB.faint).frame(width: 66, alignment: .trailing)
                        Text(w.fps.map { String(format: "%.0f", $0) } ?? "—").frame(width: 34, alignment: .trailing)
                        Text(w.share.map(Self.percent) ?? "—").fontWeight(.semibold).frame(width: 40, alignment: .trailing)
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .frame(minHeight: 36)
                }
            }
        }
    }

    // MARK: History chart

    private struct SeriesPoint: Identifiable {
        let t: Date
        let key: String
        let value: Double
        var id: String { "\(key)@\(t.timeIntervalSince1970)" }
    }

    private func historyChart(_ colors: Colors) -> some View {
        let tops = Array(model.appOrder.prefix(Self.chartSeries))
        let keys = tops.map { "\($0)" } + ["other"]
        var points: [SeriesPoint] = []
        var peak = 0.0
        for r in model.history {
            var byKey: [String: Double] = [:]
            for a in r.apps { byKey[tops.contains(a.appPID) ? "\(a.appPID)" : "other", default: 0] += a.estimateCPU }
            peak = max(peak, byKey.values.reduce(0, +))
            for k in keys { points.append(SeriesPoint(t: r.at, key: k, value: byKey[k] ?? 0)) }
        }
        let end = model.history.last?.at ?? Date()
        let range = tops.map { colors.color($0) } + [WB.muted]
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                KLabel("WindowServer CPU by app · 15 min")
                Spacer(minLength: 4)
                Text(String(format: "max %.0f%%", peak)).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(WB.faint)
            }
            Chart(points) { p in
                AreaMark(x: .value("Time", p.t), y: .value("CPU", p.value))
                    .foregroundStyle(by: .value("App", p.key))
            }
            .chartForegroundStyleScale(domain: keys, range: range)
            .chartLegend(.hidden)
            .chartXScale(domain: end.addingTimeInterval(-900)...end)
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks(values: [end.addingTimeInterval(-600), end.addingTimeInterval(-300)]) {
                    AxisValueLabel(format: .dateTime.hour().minute())
                        .font(.system(size: 9.5, design: .monospaced))
                }
            }
            .frame(height: 76)
            .accessibilityLabel("WindowServer CPU by app over 15 minutes")
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().overlay(WB.border)
            Text(rough
                 ? "Towertail splits WindowServer CPU by GPU time and render helper CPU. macOS does not give an exact split. Main display."
                 : "Towertail splits WindowServer CPU by the pixels that each window changes. macOS does not give an exact split. Main display.")
                .font(.system(size: 11.5)).foregroundStyle(WB.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(WB.faint).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Text

    private static func percent(_ share: Double) -> String {
        share > 0 && share < 0.01 ? "<1%" : String(format: "%.0f%%", share * 100)
    }

    private static func fps(_ v: Double) -> String { v < 10 ? String(format: "%.1f fps", v) : String(format: "%.0f fps", v) }

    private static func size(_ w: WindowInfo) -> String { "\(Int(w.bounds.width))×\(Int(w.bounds.height))" }

    private static func title(_ w: WindowInfo) -> String { w.title ?? "Window" }

    private static func summary(_ a: AppShare) -> String {
        var s = a.windows.count == 1 ? "1 window" : "\(a.windows.count) windows"
        if let f = a.fps { s += " · " + fps(f) }
        return s
    }

    private static func cost(_ a: AppShare) -> String {
        var s = String(format: "Render cost: helpers %.1f%% CPU", a.renderCPU)
        if let g = a.gpuPct { s += String(format: " · GPU %.1f%%", g) }
        return s
    }
}
