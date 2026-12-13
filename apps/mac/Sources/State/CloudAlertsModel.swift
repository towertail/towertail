import Foundation
import Observation

/// The cloud alerts of one host for the Alerts tab: the list of the last
/// 30 days, the state filters, the selection and the ack and snooze actions.
@Observable
@MainActor
final class CloudAlertsModel {
    /// The range of the list. The web has the same longest range.
    static let days = 30
    /// The time to wait after an event before the list loads again.
    static let reloadDelay: Duration = .milliseconds(800)

    let nodeID: UUID
    @ObservationIgnored let api: any CloudAlertAPI
    @ObservationIgnored private let feed: CloudAlertFeed?
    /// The web app. Nil: no "Open on web".
    @ObservationIgnored let webURL: URL?
    @ObservationIgnored let now: () -> Date
    @ObservationIgnored private var reloadTask: Task<Void, Never>?

    /// All alerts of the range, as the server sent them and the stream changed them.
    private(set) var alerts: [CloudAlert] = []
    private(set) var loaded = false
    private(set) var busy = false
    /// True when the plan or the row limit cut the list.
    private(set) var partial = false
    var filter: CloudAlertFilter = .open {
        didSet { if filter != oldValue { selected = [] } }
    }
    var selected: Set<UUID> = []
    /// The row with the open detail.
    var expanded: UUID?
    private(set) var details: [UUID: CloudAlertDetail] = [:]
    private(set) var series: [UUID: [MetricPoint]] = [:]
    /// The text of the last failed load or action.
    var error: String?

    init(nodeID: UUID, api: any CloudAlertAPI, feed: CloudAlertFeed? = nil, webURL: URL? = nil,
         now: @escaping () -> Date = Date.init) {
        self.nodeID = nodeID
        self.api = api
        self.feed = feed
        self.webURL = webURL
        self.now = now
    }

    // MARK: List

    var counts: CloudAlertCounts {
        let t = now()
        var c = CloudAlertCounts()
        for a in alerts {
            let s = a.state(at: t)
            c.all += 1
            if s == .resolved { c.resolved += 1 } else { c.open += 1 }
            if s == .open { c.action += 1 }
        }
        return c
    }

    /// The rows of the filter: open first, then acked, snoozed and resolved.
    /// Critical before warn, and the newest first.
    var visible: [CloudAlert] {
        let t = now()
        let rank: [CloudAlertState: Int] = [.open: 0, .acked: 1, .snoozed: 2, .resolved: 3]
        return alerts
            .filter { filter.matches($0.state(at: t)) }
            .sorted { a, b in
                let (sa, sb) = (rank[a.state(at: t)] ?? 0, rank[b.state(at: t)] ?? 0)
                if sa != sb { return sa < sb }
                if a.worst != b.worst { return a.worst == .critical }
                return (a.startDate ?? .distantPast) > (b.startDate ?? .distantPast)
            }
    }

    /// The rows that take an ack or a snooze.
    var actionable: [CloudAlert] {
        let t = now()
        return visible.filter { $0.state(at: t) != .resolved }
    }

    /// The end of the newest resolved alert, for the empty list.
    var lastClosed: Date? { alerts.compactMap(\.end).max() }

    func load() async {
        let t = now()
        do {
            let page = try await api.hostAlerts(
                nodeID: nodeID, from: t.addingTimeInterval(-Double(Self.days) * 86_400), to: t)
            alerts = page.alerts.filter { $0.nodeId == nodeID }
            partial = page.truncated == true || page.clamped == true || (page.total ?? 0) > page.alerts.count
            selected.formIntersection(alerts.map(\.id))
            error = nil
        } catch {
            self.error = Self.text(error)
            Logger.shared.warn("cloud alerts: load failed: \(error)", category: "cloud", hostID: nodeID)
        }
        loaded = true
    }

    /// Loads the list again after a short wait. Many events give one load.
    func reloadSoon() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: Self.reloadDelay)
            guard !Task.isCancelled, let self else { return }
            await self.load()
            if let id = self.expanded, self.details[id] != nil { await self.loadDetail(id) }
        }
    }

    /// Reads the alert frames of the stream until the task ends.
    func watch() async {
        guard let feed else { return }
        for await signal in feed.subscribe(nodeID: nodeID) {
            apply(signal)
        }
    }

    func apply(_ signal: CloudAlertSignal) {
        switch signal {
        case .updated(let u):
            guard let i = alerts.firstIndex(where: { $0.id == u.id }) else { return reloadSoon() }
            if u.ackedBy != nil, alerts[i].ackedBy == nil { alerts[i].ackedAt = now() }
            alerts[i].ackedBy = u.ackedBy
            alerts[i].snoozedUntil = u.snoozedUntil
            alerts[i].serverState = nil
        case .event(let e):
            guard e.nodeId == nodeID else { return }
            reloadSoon()
        }
    }

    // MARK: Actions

    func ack(_ ids: [UUID]) async { await mark(ids, .ack) }

    func snooze(_ ids: [UUID], for seconds: TimeInterval) async {
        await mark(ids, .snooze(until: now().addingTimeInterval(seconds)))
    }

    func endSnooze(_ ids: [UUID]) async { await mark(ids, .unsnooze) }

    /// One id uses the route of the alert, more ids the bulk route.
    private func mark(_ ids: [UUID], _ m: CloudAlertMark) async {
        guard !ids.isEmpty else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            if ids.count == 1 {
                put(try await api.markAlert(id: ids[0], m))
            } else {
                var failed: [String] = []
                for r in try await api.markAlerts(ids: ids, m) {
                    if let a = r.alert { put(a) }
                    if let e = r.error { failed.append(e) }
                }
                if !failed.isEmpty {
                    error = "\(failed.count) of \(ids.count) alerts did not change: \(failed[0])"
                }
            }
            selected.subtract(ids)
        } catch {
            self.error = Self.text(error)
        }
    }

    /// Takes the ack and the snooze of a reply. The page fields stay.
    private func put(_ a: CloudAlert) {
        guard let i = alerts.firstIndex(where: { $0.id == a.id }) else { return }
        alerts[i].ackedBy = a.ackedBy
        alerts[i].ackedAt = a.ackedAt
        alerts[i].snoozedUntil = a.snoozedUntil
        alerts[i].serverState = nil
    }

    // MARK: Selection

    func toggle(_ id: UUID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    var allSelected: Bool {
        let ids = actionable.map(\.id)
        return !ids.isEmpty && ids.allSatisfy(selected.contains)
    }

    func toggleAll() {
        selected = allSelected ? [] : Set(actionable.map(\.id))
    }

    func clearSelection() { selected = [] }

    // MARK: Detail

    /// Opens or closes the detail of a row. The first open loads the timeline and the values.
    func toggleDetail(_ id: UUID) async {
        if expanded == id {
            expanded = nil
            return
        }
        expanded = id
        if details[id] == nil { await loadDetail(id) }
    }

    func loadDetail(_ id: UUID) async {
        do {
            let d = try await api.alertDetail(id: id)
            details[id] = d
            guard series[id] == nil, let start = d.alert.startDate ?? alerts.first(where: { $0.id == id })?.startDate
            else { return }
            let stop = d.alert.end ?? now()
            let pad = max(900, stop.timeIntervalSince(start) * 0.25)
            series[id] = try await api.alertSeries(d.alert, from: start.addingTimeInterval(-pad), to: stop)
        } catch {
            Logger.shared.debug("cloud alerts: detail failed: \(error)", category: "cloud", hostID: nodeID)
        }
    }

    /// The alerts page of the web with the alert in the panel.
    func webURL(for alert: CloudAlert) -> URL? {
        guard let webURL, var parts = URLComponents(url: webURL, resolvingAgainstBaseURL: false) else { return nil }
        let base = parts.path.hasSuffix("/") ? String(parts.path.dropLast()) : parts.path
        parts.path = base + "/alerts"
        parts.queryItems = [
            URLQueryItem(name: "host", value: nodeID.uuidString.lowercased()),
            URLQueryItem(name: "state", value: "all"),
            URLQueryItem(name: "range", value: "\(Self.days)d"),
            URLQueryItem(name: "open", value: alert.id.uuidString.lowercased()),
        ]
        return parts.url
    }

    private static func text(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
