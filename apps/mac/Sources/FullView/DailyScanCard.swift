import SwiftUI

/// The texts and buttons of the low-disk card.
struct DailyScanCardContent: Equatable {
    var title: String
    var body: String
    /// Show "Turn on daily scan".
    var turnOn: Bool
    var note: String?
    /// Show "Not now" and "Never".
    var dismiss: Bool
    /// The confirmation after a turn-on. It has a close button.
    var confirmed: Bool

    static func make(state: DailyScanState?, turnedOn: Bool, host: String, canAllowScans: Bool,
                     now: Date, calendar: Calendar) -> DailyScanCardContent? {
        guard let state else { return nil }
        if turnedOn {
            let when = DailyScanText.next(state.next, now: now, calendar: calendar)
            return DailyScanCardContent(
                title: "Daily scan is on for \(host).",
                body: when.map { "The next scan starts \($0)." } ?? "The server starts one scan each day.",
                turnOn: false, note: nil, dismiss: false, confirmed: true)
        }
        guard let hint = state.hint else { return nil }
        var c = DailyScanCardContent(
            title: "Daily scan is off on \(host).", body: body(hint, incremental: state.incremental),
            turnOn: true, note: nil, dismiss: true, confirmed: false)
        if !state.planOk {
            c.turnOn = false
            c.note = DailyScanError.planLimit.errorDescription
        } else if !state.scansAllowed {
            c.turnOn = canAllowScans
            c.note = canAllowScans ? "This also allows disk scans on this host." : DailyScanError.scansOff.errorDescription
        }
        return c
    }

    static func body(_ h: DailyScanHint, incremental: Bool) -> String {
        let disk = h.mount == "/" || h.mount.isEmpty ? "The disk" : "The disk \(h.mount)"
        var s = "\(disk) is \(Int((h.usedRatio * 100).rounded()))% full"
        if h.reasons.contains(DailyScanHint.fastGrowth) || h.growth24h >= 1_000_000_000 {
            s += " and grew \(DiskSize.text(h.growth24h)) since yesterday"
        }
        s += "."
        if h.reasons.contains(DailyScanHint.fillsSoon), let d = h.daysToFull {
            let days = Int(d.rounded())
            s += days < 1 ? " At this rate, it is full in less than one day."
                : " At this rate, it is full in about \(days) \(days == 1 ? "day" : "days")."
        }
        s += incremental
            ? " A daily scan takes a few seconds with the change journal."
            : " A daily scan keeps one result each day, so you can see what changed."
        return s
    }
}

enum DailyScanText {
    /// "today at 03:00", "tomorrow at 03:00", "on Dec 14 at 03:00" or "soon".
    static func next(_ next: Date?, now: Date, calendar: Calendar) -> String? {
        guard let next else { return nil }
        if next.timeIntervalSince(now) < 60 { return "soon" }
        let time = clock(next, calendar: calendar)
        if calendar.isDate(next, inSameDayAs: now) { return "today at \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(next, inSameDayAs: tomorrow) { return "tomorrow at \(time)" }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d"
        return "on \(f.string(from: next)) at \(time)"
    }

    static func clock(_ d: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

private enum DailyPalette {
    static let blue = UsagePalette.dyn(light: UsagePalette.hex(0x0066D6), dark: UsagePalette.hex(0x0A84FF))
}

/// The low-disk suggestion of the design: turn on the daily scan.
struct DailyScanCard: View {
    @Bindable var model: DailyScanModel
    let hostLabel: String
    /// Sets `allowDiskScan` on the node. Nil: the card cannot turn on disk scans.
    var onAllowScans: (() async throws -> Void)?

    var body: some View {
        var cal = Calendar.current
        cal.timeZone = model.timeZone
        let content = DailyScanCardContent.make(
            state: model.state, turnedOn: model.turnedOn, host: hostLabel,
            canAllowScans: onAllowScans != nil, now: model.now(), calendar: cal)
        return Group {
            if let content { card(content) }
        }
    }

    private func card(_ c: DailyScanCardContent) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                (Text(c.title).fontWeight(.bold).foregroundColor(DailyPalette.blue) + Text(" " + c.body))
                    .fixedSize(horizontal: false, vertical: true)
                if let note = c.note {
                    Text(note).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if c.turnOn {
                    Button("Turn on daily scan") { Task { await model.turnOn(allowScans: onAllowScans) } }
                        .buttonStyle(DailyAccentButtonStyle())
                }
                if c.dismiss {
                    Button("Not now") { Task { await model.notNow() } }
                        .buttonStyle(UsageSecondaryButtonStyle())
                    Menu {
                        Button("Never suggest this again") { Task { await model.never() } }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("More")
                }
                if c.confirmed {
                    Button("OK") { model.closeConfirmation() }
                        .buttonStyle(UsageSecondaryButtonStyle())
                }
            }
            .disabled(model.busy)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(DailyPalette.blue.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(DailyPalette.blue.opacity(0.45)))
    }
}

/// The toolbar menu: "Daily scan: On / Off / Follow org", with the time.
struct DailyScanSwitch: View {
    @Bindable var model: DailyScanModel
    var onAllowScans: (() async throws -> Void)?

    var body: some View {
        if let s = model.state {
            Menu {
                Button {
                    Task { await model.turnOn(allowScans: onAllowScans) }
                } label: {
                    Label("On", systemImage: s.setting == true ? "checkmark" : "")
                }
                .disabled(!s.planOk || (!s.scansAllowed && onAllowScans == nil))
                Button {
                    Task { await model.setOn(false) }
                } label: {
                    Label("Off", systemImage: s.setting == false ? "checkmark" : "")
                }
                Button {
                    Task { await model.setOn(nil) }
                } label: {
                    Label("Follow org (\(s.orgValue ? "on" : "off"))", systemImage: s.setting == nil ? "checkmark" : "")
                }
                Divider()
                ForEach(lines(s), id: \.self) { Text($0) }
            } label: {
                Text("Daily scan  ").foregroundColor(.secondary) + Text(s.effective ? "On" : "Off")
            }
            .menuStyle(.button)
            .fixedSize()
            .disabled(model.busy)
            .help("Scan this host one time each day")
        }
    }

    /// The status lines under the choices.
    private func lines(_ s: DailyScanState) -> [String] {
        var cal = Calendar.current
        cal.timeZone = model.timeZone
        let now = model.now()
        var out: [String] = []
        if !s.planOk {
            out.append(DailyScanError.planLimit.errorDescription ?? "")
        } else if !s.scansAllowed {
            out.append(DailyScanError.scansOff.errorDescription ?? "")
        }
        let slot = DailyScanModel.nextSlot(hourUtc: s.hourUtc, after: now)
        out.append("Time: \(DailyScanText.clock(slot, calendar: cal)) (\(String(format: "%02d:00", s.hourUtc)) UTC)")
        if s.effective, let next = DailyScanText.next(s.next, now: now, calendar: cal) {
            out.append("Next scan: \(next)")
        }
        if let last = s.last, let at = last.finishedTs ?? last.createdTs {
            out.append("Last daily scan: \(UsageText.ago(at, now: now))")
        }
        return out
    }
}

/// Blue button of the design: "Turn on daily scan".
private struct DailyAccentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .foregroundStyle(.white)
            .background(DailyPalette.blue, in: RoundedRectangle(cornerRadius: 7))
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}
