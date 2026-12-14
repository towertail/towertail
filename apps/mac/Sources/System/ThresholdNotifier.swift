import Foundation
import SwiftUI
import UserNotifications
import AppKit

/// Evaluates per-(host, metric) alert transitions and fires a macOS
/// notification on warn/critical escalation. Uses the sustained alert level
/// and the metric's notify rule, plus per-node opt-in (notifyOnWarn,
/// notifyOnCritical), the global on/off, and a debounce so a metric that
/// flaps around the line doesn't buzz the user continuously. A muted signal
/// (`ServerViewModel.mutedSignals`) never escalates.
///
/// Tap routing: each notification carries the hostId + metric in userInfo.
/// A tap posts to `NotificationTapRouter`, which invokes a handler
/// registered by the App layer.
@MainActor
final class ThresholdNotifier: CloudAlertPoster {
    static let cloudAlertCategory = "towertail.cloudAlert"
    private let settings: ServerSettings
    private let reachability: SystemReachabilityMonitor?
    private let defaults: UserDefaults
    static let panicsSeenKey = "notifiedPanicIncidents"
    /// A panic that is older than this at the first sight does not notify.
    static let panicFreshness: TimeInterval = 24 * 3600
    /// Delivers a local notification. Tests replace it.
    var deliver: (@MainActor (UNNotificationRequest) -> Void)?
    private(set) var lastTint: [Key: ThresholdTint] = [:]
    /// Timestamp of the most recent notification for a (host, metric) pair.
    /// Used to suppress repeats while the metric stays above threshold.
    private var lastFired: [Key: Date] = [:]
    private var started = false
    /// Hosts in the no-data state, so each episode notifies one time.
    private var noDataActive: Set<UUID> = []
    private var noDataFired: [UUID: Date] = [:]
    /// Keys flagged at the last evaluation, so each process notifies one time.
    private var longProcSeen: [UUID: Set<LongProcKey>] = [:]
    private var longProcFired: [FiredKey: Date] = [:]
    /// The same for AI session offenders. The key is the host and `AgentOffender.id`.
    private var agentSeen: [UUID: Set<String>] = [:]
    private var agentFired: [AgentFiredKey: Date] = [:]

    struct AgentFiredKey: Hashable {
        let hostId: UUID
        let offender: String
    }

    struct FiredKey: Hashable {
        let hostId: UUID
        let proc: LongProcKey
    }

    struct Key: Hashable {
        let hostId: UUID
        let metric: Metric
    }

    init(settings: ServerSettings, reachability: SystemReachabilityMonitor? = nil, defaults: UserDefaults = .standard) {
        self.settings = settings
        self.reachability = reachability
        self.defaults = defaults
    }

    func start() {
        guard !started else { return }
        started = true
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationTapRouter.shared
        center.setNotificationCategories([Self.cloudCategory()])
        // Authorization is requested lazily on the first would-be fire so the
        // user doesn't get prompted at launch before they've set anything up.
    }

    static func cloudCategory() -> UNNotificationCategory {
        UNNotificationCategory(
            identifier: cloudAlertCategory,
            actions: [
                UNNotificationAction(identifier: CloudAlertAction.ackID, title: "Ack", options: []),
                UNNotificationAction(identifier: CloudAlertAction.snoozeID, title: "Snooze 1 h", options: []),
            ],
            intentIdentifiers: [],
            options: []
        )
    }

    static func cloudIdentifier(alertId: UUID) -> String { "towertail.cloud.\(alertId.uuidString)" }

    /// Builds the notification of a cloud alert event. A change to ok has no actions.
    static func cloudContent(event: StreamEvent, hostName: String, alertId: UUID) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = event.title ?? hostName
        content.body = event.text ?? ""
        let isOk = event.tint == "ok"
        content.sound = event.tint == "critical" ? .defaultCritical : .default
        if !isOk { content.categoryIdentifier = cloudAlertCategory }
        // A tap opens a tab. Metrics that have no tab open the CPU tab.
        let metric = event.metric.flatMap(Metric.init(rawValue:)) ?? .cpu
        content.userInfo = [
            "hostId": event.nodeId.uuidString,
            "metric": metric.rawValue,
            "alertId": alertId.uuidString,
        ]
        return content
    }

    /// Delivers a cloud notification. Tests replace it.
    var deliverCloud: @MainActor (UNNotificationRequest) -> Void = { req in
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        center.add(req, withCompletionHandler: nil)
    }

    /// The global switch of this Mac also stops the notifications of the cloud.
    func postCloud(event: StreamEvent, hostName: String) {
        guard settings.notificationsEnabled, let alertId = event.alertId else { return }
        let req = UNNotificationRequest(
            identifier: Self.cloudIdentifier(alertId: alertId),
            content: Self.cloudContent(event: event, hostName: hostName, alertId: alertId),
            trigger: nil
        )
        deliverCloud(req)
        Logger.shared.info(
            "notification: cloud",
            category: "notifications",
            hostID: event.nodeId, host: hostName,
            kv: ["metric": event.metric ?? "", "tint": event.tint ?? ""]
        )
    }

    func withdrawCloud(alertId: UUID) {
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: [Self.cloudIdentifier(alertId: alertId)])
    }

    /// A short notice when an action of a cloud notification fails.
    func postCloudFailure(_ text: String) {
        let content = UNMutableNotificationContent()
        content.title = text
        let req = UNNotificationRequest(identifier: "towertail.cloud.failure.\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    func evaluate(vm: ServerViewModel, node: Node) {
        for metric in [Metric.cpu, .mem, .disk, .health] {
            let key = Key(hostId: vm.id, metric: metric)
            let current = vm.alertTint(for: metric)
            let previous = lastTint[key] ?? .nominal
            lastTint[key] = current

            // Only fire on escalation (nominal→warn, nominal→critical, warn→critical).
            // Downgrades update state silently so the next escalation can fire.
            guard current.rank > previous.rank else { continue }
            guard vm.alertRules[metric].notify.allows(current) else { continue }

            let allowed: Bool = {
                switch current {
                case .warn: return settings.notifyWarn && node.notifyOnWarn
                case .critical: return settings.notifyCritical && node.notifyOnCritical
                default: return false
                }
            }()
            guard settings.notificationsEnabled, allowed else { continue }
            // Suppress during sleep / no-internet / post-wake warm-up.
            // We explicitly don't notify about a threshold crossing when
            // we're in a state where the UI itself says "paused" — the
            // signal would be noise, not information.
            if let r = reachability, !r.availability.notificationsAllowed { continue }
            // Snooze gate. We still update lastTint above so that if the
            // user snoozes at warn and the host later escalates to critical
            // after the snooze expires, we treat that as a real escalation
            // rather than the initial warn→critical that happened while
            // muted.
            if node.isSnoozed { continue }

            if let last = lastFired[key],
               Date().timeIntervalSince(last) < Double(settings.notifyDebounceSeconds) {
                continue
            }
            lastFired[key] = Date()

            let level = current == .critical ? "Critical" : "Warning"
            post(
                host: vm, kind: metric.rawValue, metric: metric, critical: current == .critical,
                title: "\(vm.hostname): \(metric.displayName) \(level)",
                body: Self.bodyText(vm: vm, metric: metric)
            )
        }
    }

    /// One critical notification when a host enters the no-data state.
    func evaluateNoData(vm: ServerViewModel, node: Node, now: Date = Date()) {
        guard let since = vm.noDataSince else {
            noDataActive.remove(vm.id)
            return
        }
        guard noDataActive.insert(vm.id).inserted else { return }
        guard settings.notificationsEnabled, settings.notifyCritical, node.notifyOnCritical else { return }
        if let r = reachability, !r.availability.notificationsAllowed { return }
        if node.isSnoozed { return }
        if let last = noDataFired[vm.id],
           now.timeIntervalSince(last) < Double(settings.notifyDebounceSeconds) {
            return
        }
        noDataFired[vm.id] = now
        post(
            host: vm, kind: "no_data", metric: .cpu, critical: true,
            title: "\(vm.hostname): no data",
            body: Self.noDataBody(vm: vm, since: since)
        )
    }

    /// One notification each time an NFS alert opens or escalates. The title
    /// has the source. A snoozed source stays silent.
    func evaluateNFS(vm: ServerViewModel, node: Node, now: Date = Date()) {
        let changes = vm.takeNFSChanges()
        for c in changes where c.kind != .closed {
            guard !c.alert.isSnoozed(at: now), canNotify(vm: vm, node: node, critical: c.alert.tint == .critical) else { continue }
            post(
                host: vm, kind: "nfs", metric: .health, critical: c.alert.tint == .critical,
                title: "\(vm.hostname): NFS server drops connections (\(c.alert.source))",
                body: Self.nfsBody(c.alert)
            )
        }
    }

    /// One notification for each new kernel panic. The report id is the
    /// incident, so a report that the sampler lists again stays silent.
    func evaluatePanics(vm: ServerViewModel, node: Node, now: Date = Date()) {
        guard let crashes = vm.health.info?.crashes, crashes.isRead else { return }
        var seen = Set(defaults.stringArray(forKey: Self.panicsSeenKey) ?? [])
        let fresh = crashes.panics.filter { !seen.contains($0.id) }
        guard !fresh.isEmpty else { return }
        seen.formUnion(fresh.map(\.id))
        defaults.set(Array(seen.sorted().suffix(200)), forKey: Self.panicsSeenKey)
        let critical = vm.health.tint(of: .kernelPanics) == .critical
        guard !vm.mutedSignals.contains(.kernelPanics), canNotify(vm: vm, node: node, critical: critical) else { return }
        for p in fresh.reversed() {
            if let date = p.date, now.timeIntervalSince(date) > Self.panicFreshness { continue }
            post(
                host: vm, kind: "panic", metric: .health, critical: critical,
                title: "\(vm.hostname): kernel panic",
                body: Self.panicBody(p)
            )
        }
    }

    /// The global switch, the node switch, the reachability and the node snooze.
    private func canNotify(vm: ServerViewModel, node: Node, critical: Bool) -> Bool {
        guard settings.notificationsEnabled else { return false }
        guard critical ? settings.notifyCritical && node.notifyOnCritical : settings.notifyWarn && node.notifyOnWarn else { return false }
        if let r = reachability, !r.availability.notificationsAllowed { return false }
        return !node.isSnoozed
    }

    /// "1,402 resets/h and 1,408 mounts/h. Restart OrbStack. This resets its NFS server."
    static func nfsBody(_ a: NFSAlertTracker.Open) -> String {
        var s = "\(HealthStatus.count(a.resetsPerH)) resets/h and \(HealthStatus.count(a.mountsPerH)) mounts/h."
        if let step = NFSSteps.steps(for: a.source).first { s += " \(step.text)" }
        return s
    }

    /// "Some one has grabbed a ref ... (com.apple.filesystems.nfs)"
    static func panicBody(_ p: PanicReport) -> String {
        p.kext.map { "\(p.message) (\($0))" } ?? p.message
    }

    /// One warn notification for each newly flagged long-running process.
    func evaluateLongProcs(vm: ServerViewModel, node: Node, now: Date = Date()) {
        let current = Set(vm.longProcs.map(\.key))
        let previous = longProcSeen[vm.id] ?? []
        longProcSeen[vm.id] = current
        for key in longProcFired.keys where key.hostId == vm.id && !current.contains(key.proc) {
            if let t = longProcFired[key], now.timeIntervalSince(t) >= Double(settings.notifyDebounceSeconds) {
                longProcFired[key] = nil
            }
        }
        let fresh = vm.longProcs.filter { !previous.contains($0.key) }
        guard !fresh.isEmpty, vm.longProcRule.notifies else { return }
        guard settings.notificationsEnabled, settings.notifyWarn, node.notifyOnWarn else { return }
        if let r = reachability, !r.availability.notificationsAllowed { return }
        if node.isSnoozed { return }
        for p in fresh {
            let key = FiredKey(hostId: vm.id, proc: p.key)
            if let last = longProcFired[key],
               now.timeIntervalSince(last) < Double(settings.notifyDebounceSeconds) {
                continue
            }
            longProcFired[key] = now
            post(
                host: vm, kind: "long_proc", metric: .cpu, critical: false,
                title: "\(vm.hostname): long-running process",
                body: Self.longProcBody(p, now: now)
            )
        }
    }

    /// One notification for each new AI session offender. The rule level picks warn or critical.
    func evaluateAgents(vm: ServerViewModel, node: Node, now: Date = Date()) {
        let current = Set(vm.agentOffenders.map(\.id))
        let previous = agentSeen[vm.id] ?? []
        agentSeen[vm.id] = current
        for key in agentFired.keys where key.hostId == vm.id && !current.contains(key.offender) {
            if let t = agentFired[key], now.timeIntervalSince(t) >= Double(settings.notifyDebounceSeconds) {
                agentFired[key] = nil
            }
        }
        let fresh = vm.agentOffenders.filter { !previous.contains($0.id) }
        guard !fresh.isEmpty, settings.notificationsEnabled else { return }
        if let r = reachability, !r.availability.notificationsAllowed { return }
        if node.isSnoozed { return }
        for o in fresh {
            guard vm.aiRule.notify.allows(o.tint) else { continue }
            let allowed = o.critical
                ? settings.notifyCritical && node.notifyOnCritical
                : settings.notifyWarn && node.notifyOnWarn
            guard allowed else { continue }
            let key = AgentFiredKey(hostId: vm.id, offender: o.id)
            if let last = agentFired[key], now.timeIntervalSince(last) < Double(settings.notifyDebounceSeconds) {
                continue
            }
            agentFired[key] = now
            var extra = ["tab": "agents"]
            if let k = o.key {
                extra["agentPid"] = String(k.pid)
                extra["agentStart"] = String(k.start.timeIntervalSince1970)
            }
            post(
                host: vm, kind: "ai_session", metric: .cpu, critical: o.critical,
                title: "\(vm.hostname): AI session over limit",
                body: Self.agentBody(o, now: now), extra: extra
            )
        }
    }

    /// `"Big-time-data Slack thread" (Claude Code in Orca) uses 4.8 cores for 6m. swift-test › swiftpm-testing-helper 481%.`
    /// Before the trace is read, the path is the `top` process of the session.
    static func agentBody(_ o: AgentOffender, now: Date) -> String {
        let time = ShortDuration.text(now.timeIntervalSince(o.since))
        let cores = String(format: "%.1f cores", o.cpuPct / 100)
        var s: String
        if o.key == nil {
            s = "All AI sessions use \(cores) for \(time)."
        } else {
            let title = o.title.count > 40 ? String(o.title.prefix(39)) + "…" : o.title
            let place = o.driver.map { " in \(AgentNames.driver($0))" } ?? ""
            let uses = o.limit == .sessionMemory ? "\(ByteFormat.size(o.rss)) of memory" : cores
            s = "\"\(title)\" (\(o.agent)\(place)) uses \(uses) for \(time)."
        }
        if let path = o.heaviestPath, let cpu = o.heaviestCPU {
            s += " \(path) \(Int(cpu.rounded()))%."
        }
        return s
    }

    /// "node · vitest run (pid 812) at 85% CPU for 32m. Started 3d ago."
    static func longProcBody(_ p: LongProc, now: Date) -> String {
        var s = "\(p.culprit.label) (pid \(p.pid)) at \(Int(p.cpuPct.rounded()))% CPU for \(ShortDuration.text(p.highFor(at: now)))."
        if let start = p.startTS { s += " Started \(ShortDuration.age(now.timeIntervalSince(start))) ago." }
        return s
    }

    static func noDataBody(vm: ServerViewModel, since: Date) -> String {
        let reference = vm.lastIngestAt ?? vm.staleBaseline
        var s = "No sample for \(ShortDuration.text(since.timeIntervalSince(reference)))."
        if let err = vm.lastError { s += " Last error: \(err)." }
        return s
    }

    /// `metric` picks the full-view tab that a tap opens.
    private func post(
        host: ServerViewModel, kind: String, metric: Metric, critical: Bool,
        title: String, body: String, extra: [String: String] = [:]
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = critical ? .defaultCritical : .default
        content.userInfo = [
            "hostId": host.id.uuidString,
            "metric": metric.rawValue,
        ].merging(extra) { a, _ in a }

        let req = UNNotificationRequest(
            identifier: "towertail.\(host.id.uuidString).\(kind).\(extra["agentPid"] ?? "").\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        if let deliver {
            deliver(req)
        } else {
            let center = UNUserNotificationCenter.current()
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            center.add(req, withCompletionHandler: nil)
        }
        Logger.shared.info(
            "notification: fired",
            category: "notifications",
            hostID: host.id, host: host.hostname,
            kv: ["metric": kind, "level": critical ? "critical" : "warn"]
        )
    }

    static func bodyText(vm: ServerViewModel, metric: Metric) -> String {
        switch metric {
        case .cpu:
            if let v = vm.cpu.latest?.v {
                var s = "CPU at \(Int(round(v * 100)))%"
                if let top = topProcesses(vm: vm, metric: .cpu), !top.isEmpty {
                    s += "\nTop: " + top.joined(separator: ", ")
                }
                return s
            }
        case .mem:
            if let v = vm.mem.latest?.v {
                var s = "Memory at \(Int(round(v * 100)))%"
                if let top = topProcesses(vm: vm, metric: .mem), !top.isEmpty {
                    s += "\nTop: " + top.joined(separator: ", ")
                }
                return s
            }
        case .disk:
            if let v = vm.disk.latest?.v { return "Disk at \(Int(round(v * 100)))%" }
        case .health:
            let text = vm.health.reasons(unmuted: vm.mutedSignals).filter { !$0.signal.hasOwnAlert }.map(\.text).joined(separator: " · ")
            if !text.isEmpty { return text }
        case .net:
            break
        }
        return "Threshold crossed"
    }

    /// Top-2 processes by the alerting metric, merged by name, formatted for a
    /// notification body. Returns nil when there's no proc snapshot yet
    /// (hydration lag or sampler without proc visibility).
    static func topProcesses(vm: ServerViewModel, metric: Metric) -> [String]? {
        guard let items = vm.procs.latest?.items, !items.isEmpty else { return nil }
        let ranking: ProcCulprit.Ranking
        switch metric {
        case .cpu: ranking = .cpu
        case .mem: ranking = .mem
        case .disk, .net, .health: return nil
        }
        return ProcCulprit.top(items, by: ranking, limit: 2).map { "\($0.label) \(ranking.text($0))" }
    }
}

/// The notifier calls of `CloudFeed`. A fake replaces the notifier in tests.
@MainActor
protocol CloudAlertPoster: AnyObject {
    func postCloud(event: StreamEvent, hostName: String)
    func withdrawCloud(alertId: UUID)
}

/// An action button of a cloud alert notification.
enum CloudAlertAction: Equatable, Sendable {
    case ack
    case snooze(Date)

    static let ackID = "ACK"
    static let snoozeID = "SNOOZE_1H"

    /// Maps an action identifier. Other identifiers (the tap) give nil.
    static func from(identifier: String, now: Date = Date()) -> CloudAlertAction? {
        switch identifier {
        case ackID: return .ack
        case snoozeID: return .snooze(now.addingTimeInterval(3600))
        default: return nil
        }
    }
}

/// UNUserNotificationCenter delegate singleton. When the user taps a
/// notification this invokes the `onTap` handler that the App layer
/// registers at launch. Using a direct callback (rather than SwiftUI's
/// @Observable + .onChange) avoids relying on the menu-bar popover's
/// content closure being instantiated — MenuBarExtra builds its content
/// lazily, so a modifier attached there never observes anything until the
/// user opens the popover at least once.
final class NotificationTapRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = NotificationTapRouter()

    private let lock = NSLock()
    private var handler: ((FullViewContext) -> Void)?
    private var buffered: [FullViewContext] = []
    private var actionHandler: (@Sendable (UUID, CloudAlertAction) async -> Void)?

    func setActionHandler(_ h: @escaping @Sendable (UUID, CloudAlertAction) async -> Void) {
        lock.lock()
        actionHandler = h
        lock.unlock()
    }

    func setHandler(_ h: @escaping (FullViewContext) -> Void) {
        lock.lock()
        handler = h
        let pending = buffered
        buffered.removeAll()
        lock.unlock()
        // Drain taps that came in before the App had a chance to wire up.
        if !pending.isEmpty {
            DispatchQueue.main.async {
                for ctx in pending { h(ctx) }
            }
        }
    }

    /// The window that a tap opens. A notification with `tab` = `agents` opens the Agents tab.
    static func context(from userInfo: [AnyHashable: Any]) -> FullViewContext? {
        guard let idStr = userInfo["hostId"] as? String, let id = UUID(uuidString: idStr),
              let metricStr = userInfo["metric"] as? String, let metric = Metric(rawValue: metricStr)
        else { return nil }
        var ctx = FullViewContext(hostId: id, metric: metric)
        guard userInfo["tab"] as? String == "agents" else { return ctx }
        let key = (userInfo["agentPid"] as? String).flatMap(Int32.init).flatMap { pid in
            (userInfo["agentStart"] as? String).flatMap(Double.init).map {
                AgentKey(pid: pid, start: Date(timeIntervalSince1970: $0))
            }
        }
        ctx.focus = AgentFocus(key: key)
        return ctx
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let action = CloudAlertAction.from(identifier: response.actionIdentifier) {
            lock.lock()
            let h = actionHandler
            lock.unlock()
            guard let h, let idStr = userInfo["alertId"] as? String, let alertId = UUID(uuidString: idStr) else {
                completionHandler()
                return
            }
            // The handler is `@Sendable`, so the completion handler stays out of its closure.
            nonisolated(unsafe) let done = completionHandler
            Task {
                await h(alertId, action)
                done()
            }
            return
        }
        if let ctx = Self.context(from: userInfo) {
            lock.lock()
            let h = handler
            if h == nil { buffered.append(ctx) }
            lock.unlock()
            if let h {
                DispatchQueue.main.async { h(ctx) }
            }
        }
        completionHandler()
    }
}
