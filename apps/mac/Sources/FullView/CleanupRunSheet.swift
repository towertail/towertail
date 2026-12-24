import AppKit
import SwiftUI

/// Confirm, run and result of one cleanup run in one sheet. Nothing runs
/// until the user clicks Delete.
struct CleanupRunSheet: View {
    @Bindable var model: DiskUsageModel
    let plan: CleanupRunPlan
    let onClose: () -> Void

    @State private var copied = false
    @State private var password = ""

    private var runner: CleanupRunner { model.cleanup }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch runner.state {
            case .idle:
                confirm
            case .running(let started, let done, let total):
                running(started: started, done: done, total: total)
            case .finished(let outcome):
                result(outcome)
            }
        }
        .padding(EdgeInsets(top: 18, leading: 20, bottom: 16, trailing: 20))
        .frame(width: 640)
        .interactiveDismissDisabled(runner.isRunning)
    }

    private var shown: CleanupRunPlan { runner.plan ?? plan }

    // MARK: Confirm

    @ViewBuilder
    private var confirm: some View {
        let s = plan.script
        VStack(alignment: .leading, spacing: 2) {
            Text("Delete \(s.count) \(s.count == 1 ? "item" : "items") on \(plan.hostLabel)?")
                .font(.system(size: 17, weight: .bold))
            Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
            if model.isStale, let rec = model.record {
                Text("The scan is \(UsageText.ago(rec.finishedAt).replacingOccurrences(of: " ago", with: "")) old. Rescan first to see the current sizes.")
                    .font(.system(size: 12)).foregroundStyle(UsagePalette.reviewChipFG)
            }
        }
        itemList
        if s.needsPassword { passwordRow }
        Self.box("You cannot undo this.", tone: .danger)
        HostDetails(label: "Show the script", text: plan.preview)
        HStack(spacing: 8) {
            Spacer()
            Button("Cancel") { onClose() }
                .buttonStyle(UsageSecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)
            Button("Delete \(DiskSize.text(s.totalBytes))") {
                model.runCleanup(plan, password: password)
                password = ""
            }
            .buttonStyle(UsageDangerButtonStyle())
            .disabled(s.needsPassword && password.isEmpty)
        }
    }

    private var subtitle: String {
        var parts = [DiskSize.text(plan.script.totalBytes)]
        if let rec = model.record { parts.append("scanned \(UsageText.ago(rec.finishedAt))") }
        return parts.joined(separator: " · ")
    }

    private var itemList: some View {
        let s = plan.script
        let rows = s.chosen.map { (label: $0.label, bytes: $0.bytes, admin: s.needsAdmin($0)) }
            + s.mine.map { (label: s.result.displayPath($0.path), bytes: $0.bytes, admin: false) }
        return ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                    if i > 0 { Rectangle().fill(UsagePalette.rowLine).frame(height: 1) }
                    HStack(spacing: 8) {
                        Text(row.label).lineLimit(1).truncationMode(.middle)
                        if row.admin {
                            Text("admin")
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(UsagePalette.sudoBG, in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(UsagePalette.reviewChipFG)
                        }
                        Spacer()
                        Text(DiskSize.text(row.bytes)).font(.system(size: 13, design: .monospaced))
                    }
                    .font(.system(size: 13))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                }
            }
        }
        .frame(maxHeight: 240)
        .fixedSize(horizontal: false, vertical: true)
        .background(UsagePalette.card, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(UsagePalette.border))
    }

    private var passwordRow: some View {
        let s = plan.script
        let user = plan.command.ssh?.user ?? NSUserName()
        let admin = s.chosen.filter(s.needsAdmin).count
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Password of \(user) on \(plan.hostLabel)").font(.system(size: 13))
                Text("Only for the admin \(admin == 1 ? "item" : "items"). Towertail does not keep it.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            SecureField("", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(width: 200)
                .accessibilityLabel("Password of \(user) on \(plan.hostLabel)")
        }
    }

    // MARK: Run

    @ViewBuilder
    private func running(started: Date, done: Int, total: Int) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Deleting on \(shown.hostLabel)…").font(.system(size: 17, weight: .bold))
        }
        VStack(spacing: 6) {
            ProgressView(value: Double(done), total: Double(max(total, 1)))
                .progressViewStyle(.linear)
            HStack {
                Text("\(done) of \(total)" + (runner.current.map { " · \($0)" } ?? ""))
                Spacer()
                TimelineView(.periodic(from: started, by: 1)) { ctx in
                    Text(UsageText.clock(ctx.date.timeIntervalSince(started)))
                }
            }
            .font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
        }
        labeled("Output") { output(waiting: true) }
        HStack(spacing: 8) {
            Text("A command that already started can go on to its end on the host.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
            Button("Cancel run") { runner.cancel() }
                .buttonStyle(UsageDangerButtonStyle())
        }
    }

    // MARK: Result

    @ViewBuilder
    private func result(_ o: CleanupRunOutcome) -> some View {
        let scan = model.result ?? shown.script.result
        let folders = model.cleanupFolders(for: shown)?.map { scan.displayPath(scan.absolutePath(of: $0)) }
        let r = Self.report(o, plan: shown, folders: folders, timeout: runner.timeout)
        HStack(spacing: 8) {
            Image(systemName: o.succeeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(o.succeeded ? Color(nsColor: .systemGreen) : Color(nsColor: .systemRed))
            Text(r.title).font(.system(size: 17, weight: .bold))
        }
        Text(Self.stats(o))
            .font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
        Self.box(r.note, tone: r.tone)
        labeled("Output") { output(waiting: false) }
        HStack(spacing: 8) {
            Spacer()
            Button(copied ? "Copied ✓" : "Copy output") { copyOutput() }
                .buttonStyle(UsageSecondaryButtonStyle())
                .disabled(runner.log.isEmpty)
            Button("Done") {
                runner.reset()
                onClose()
            }
            .buttonStyle(UsagePrimaryButtonStyle())
            .keyboardShortcut(.defaultAction)
        }
    }

    enum Tone { case ok, review, danger }

    struct Report: Equatable {
        let title: String
        let note: String
        let tone: Tone
    }

    /// The title and note of a finished run.
    /// `folders` are the display paths that refresh, nil for a full scan.
    static func report(_ o: CleanupRunOutcome, plan: CleanupRunPlan, folders: [String]?,
                       timeout: TimeInterval) -> Report {
        let host = plan.hostLabel
        let partial = o.ranOnHost
            ? "Item \(o.done) may have finished on the host. The map refreshes what ran."
            : "Nothing ran on the host."
        switch o.end {
        case .cancelled:
            return Report(title: "Stopped by you", note: partial, tone: .review)
        case .timedOut:
            return Report(title: "Stopped after \(Int(timeout / 60)) min", note: partial, tone: .review)
        case .failed(let msg):
            return Report(title: "Could not start the run", note: msg, tone: .danger)
        case .exited(let code):
            if o.wrongHost {
                return Report(title: "Wrong host. Nothing ran.",
                              note: "The host name is not \(plan.script.result.hostname). The guard stopped the script before the first item.",
                              tone: .danger)
            }
            if code == 255, let ssh = plan.command.ssh, !o.ranOnHost {
                return Report(title: "Could not connect over SSH",
                              note: "Nothing ran. Towertail needs SSH key access for \(ssh.target).",
                              tone: .danger)
            }
            if code == 77, plan.script.needsPassword, !o.ranOnHost {
                return Report(title: "Wrong password",
                              note: "The password is not correct. Nothing was deleted.",
                              tone: .danger)
            }
            if code == 0 {
                let note = folders.map { "The map refreshes the cleaned folders: \($0.joined(separator: ", "))." }
                    ?? "The map scans the folder again."
                return Report(title: "Done on \(host)", note: note, tone: .ok)
            }
            return Report(title: "Cleanup ended with errors",
                          note: o.ranOnHost
                              ? "A command failed. The other items are gone, so the map refreshes."
                              : "Nothing ran on the host.",
                          tone: o.ranOnHost ? .review : .danger)
        }
    }

    /// "3 of 3 items · exit 0 · 14 s".
    static func stats(_ o: CleanupRunOutcome) -> String {
        var parts = ["\(o.done) of \(o.total) \(o.total == 1 ? "item" : "items")"]
        if case .exited(let code) = o.end { parts.append("exit \(code)") }
        parts.append(UsageText.duration(Int64(o.duration * 1000)))
        return parts.joined(separator: " · ")
    }

    // MARK: Parts

    private func labeled<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(.secondary)
            content()
        }
    }

    private static let areaWidth: CGFloat = 600
    private static let areaHeight: CGFloat = 240

    private func textArea<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 3) { content() }
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize()
                .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                // A two-axis scroll view centers short content. Pin it to the top left.
                .frame(minWidth: Self.areaWidth, minHeight: Self.areaHeight, alignment: .topLeading)
        }
        .frame(width: Self.areaWidth, height: Self.areaHeight)
        .background(UsagePalette.script, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(UsagePalette.border))
    }

    private func output(waiting: Bool) -> some View {
        let log = runner.log
        return ScrollViewReader { proxy in
            textArea {
                if log.cutBytes > 0 {
                    Text("Earlier output cut (\(DiskSize.text(Int64(log.cutBytes))))").foregroundStyle(.secondary)
                }
                if log.lines.isEmpty {
                    Text(waiting ? startText : "No output.").foregroundStyle(.secondary)
                }
                ForEach(Array(log.lines.enumerated()), id: \.offset) { _, line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .foregroundStyle(line.isError ? UsagePalette.dangerFG : UsagePalette.scriptText)
                }
                Color.clear.frame(height: 1).id("end")
            }
            .onChange(of: log.lines.count) { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    private var startText: String {
        if let ssh = shown.command.ssh {
            return "Connecting to \(ssh.target)\(ssh.port.map { ":\($0)" } ?? "")…"
        }
        return "Starting \(shown.command.display)…"
    }

    private func copyOutput() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(runner.log.text, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copied = false
        }
    }

    private static func box(_ text: String, tone: Tone) -> some View {
        let (bg, fg, line): (Color, Color, Color) = switch tone {
        case .ok: (UsagePalette.safeChipBG, UsagePalette.safeChipFG, .clear)
        case .review: (UsagePalette.reviewChipBG, UsagePalette.reviewChipFG, .clear)
        case .danger: (UsagePalette.dangerBG, UsagePalette.dangerFG, UsagePalette.dangerBorder)
        }
        return Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(fg)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(bg, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(line))
    }
}
