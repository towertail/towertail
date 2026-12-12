import Foundation
import SwiftUI

/// Settings that the Towertail server owns in Remote mode — thresholds,
/// polling intervals, notification policy, sampler auto-update, post-wake
/// grace. In Local mode they live here on disk (same JSON file as
/// `ClientSettings`) and are mutated by the Preferences panes as before.
@Observable
@MainActor
final class ServerSettings {
    var thresholds: MetricThresholds
    var alertRules: AlertRules
    var mutedSignals: MutedSignals
    var localPollingIntervalSeconds: Int
    var sshPollingIntervalSeconds: Int
    var notificationsEnabled: Bool
    var notifyWarn: Bool
    var notifyCritical: Bool
    var notifyDebounceSeconds: Int
    var autoUpdateSamplersEnabled: Bool
    /// True after the user sets the auto-update toggle.
    var autoUpdateSamplersChosen: Bool
    /// Seconds after Mac wake / network-return during which collectors
    /// keep polling but notifications are suppressed. Short window that
    /// lets DHCP + Tailscale resettle without paging on the first failed
    /// post-wake dial. 0 disables the grace period entirely.
    var postWakeGraceSeconds: Int
    var longProc: LongProcRule
    /// The rule for AI sessions on the local Mac and all SSH hosts.
    var aiSessions: AISessionRule

    private let url: URL

    init(url: URL = SettingsPersistence.defaultURL()) {
        self.url = url
        let p = SettingsPersistence.load(from: url)
        self.thresholds = MetricThresholds(p.thresholds)
        self.alertRules = p.thresholds.alerts
        self.mutedSignals = p.thresholds.muted ?? .empty
        self.localPollingIntervalSeconds = max(1, min(300, p.localPollingIntervalSeconds))
        self.sshPollingIntervalSeconds = max(1, min(300, p.sshPollingIntervalSeconds))
        self.notificationsEnabled = p.notificationsEnabled
        self.notifyWarn = p.notifyWarn
        self.notifyCritical = p.notifyCritical
        self.notifyDebounceSeconds = p.notifyDebounceSeconds
        self.autoUpdateSamplersEnabled = p.autoUpdateSamplersEnabled
        self.autoUpdateSamplersChosen = p.autoUpdateSamplersChosen
        self.postWakeGraceSeconds = max(0, min(300, p.postWakeGraceSeconds))
        self.longProc = p.longProc
        self.aiSessions = p.aiSessions
    }

    static func loadFromDisk() -> ServerSettings {
        ServerSettings()
    }

    func reloadFromDisk() {
        let p = SettingsPersistence.load(from: url)
        self.thresholds = MetricThresholds(p.thresholds)
        self.alertRules = p.thresholds.alerts
        self.mutedSignals = p.thresholds.muted ?? .empty
        self.localPollingIntervalSeconds = max(1, min(300, p.localPollingIntervalSeconds))
        self.sshPollingIntervalSeconds = max(1, min(300, p.sshPollingIntervalSeconds))
        self.notificationsEnabled = p.notificationsEnabled
        self.notifyWarn = p.notifyWarn
        self.notifyCritical = p.notifyCritical
        self.notifyDebounceSeconds = p.notifyDebounceSeconds
        self.autoUpdateSamplersEnabled = p.autoUpdateSamplersEnabled
        self.autoUpdateSamplersChosen = p.autoUpdateSamplersChosen
        self.postWakeGraceSeconds = max(0, min(300, p.postWakeGraceSeconds))
        self.longProc = p.longProc
        self.aiSessions = p.aiSessions
    }

    func pollingInterval(for kind: NodeKind) -> Int {
        switch kind {
        case .local: return localPollingIntervalSeconds
        case .ssh, .cloud: return sshPollingIntervalSeconds
        }
    }

    func persist() {
        let before = SettingsPersistence.load(from: url)
        var p = before
        p.thresholds = PersistedThresholds(thresholds, alerts: alertRules, muted: mutedSignals)
        p.localPollingIntervalSeconds = localPollingIntervalSeconds
        p.sshPollingIntervalSeconds = sshPollingIntervalSeconds
        p.notificationsEnabled = notificationsEnabled
        p.notifyWarn = notifyWarn
        p.notifyCritical = notifyCritical
        p.notifyDebounceSeconds = notifyDebounceSeconds
        p.autoUpdateSamplersEnabled = autoUpdateSamplersEnabled
        p.autoUpdateSamplersChosen = autoUpdateSamplersChosen
        p.postWakeGraceSeconds = postWakeGraceSeconds
        p.longProc = longProc
        p.aiSessions = aiSessions
        SettingsPersistence.save(p, to: url)
        logSettingsDiff(before: before, after: p, fields: Self.diffFields)
    }

    private static let diffFields: [SettingsField<PersistedSettings>] = [
        SettingsField("cpuWarn") { "\($0.thresholds.cpuWarn)" },
        SettingsField("cpuCritical") { "\($0.thresholds.cpuCritical)" },
        SettingsField("memWarn") { "\($0.thresholds.memWarn)" },
        SettingsField("memCritical") { "\($0.thresholds.memCritical)" },
        SettingsField("diskWarn") { "\($0.thresholds.diskWarn)" },
        SettingsField("diskCritical") { "\($0.thresholds.diskCritical)" },
        SettingsField("cpuAlert") { $0.thresholds.alerts.cpu.logValue },
        SettingsField("memAlert") { $0.thresholds.alerts.mem.logValue },
        SettingsField("diskAlert") { $0.thresholds.alerts.disk.logValue },
        SettingsField("healthAlert") { $0.thresholds.alerts.health.logValue },
        SettingsField("alertTolerance") { "\($0.thresholds.alerts.tolerance)" },
        SettingsField("procsWarn") { "\($0.thresholds.procsWarn)" },
        SettingsField("procsCritical") { "\($0.thresholds.procsCritical)" },
        SettingsField("zombiesWarn") { "\($0.thresholds.zombiesWarn)" },
        SettingsField("zombiesCritical") { "\($0.thresholds.zombiesCritical)" },
        SettingsField("macMemPressure") {
            let p = $0.thresholds.health.macMemPressure
            return "\(p.warn)/\(p.critical)"
        },
        SettingsField("muted") { ($0.thresholds.muted ?? .empty).metrics.map(\.rawValue).sorted().joined(separator: ",") },
        SettingsField("localPollSec") { "\($0.localPollingIntervalSeconds)" },
        SettingsField("sshPollSec") { "\($0.sshPollingIntervalSeconds)" },
        SettingsField("notificationsEnabled") { "\($0.notificationsEnabled)" },
        SettingsField("notifyWarn") { "\($0.notifyWarn)" },
        SettingsField("notifyCritical") { "\($0.notifyCritical)" },
        SettingsField("notifyDebounceSec") { "\($0.notifyDebounceSeconds)" },
        SettingsField("autoUpdateSamplers") { "\($0.autoUpdateSamplersEnabled)" },
        SettingsField("postWakeGraceSec") { "\($0.postWakeGraceSeconds)" },
        SettingsField("longProc") { $0.longProc.logValue },
        SettingsField("aiSessions") { $0.aiSessions.logValue },
        SettingsField("longProcIgnore") { $0.longProc.ignore.joined(separator: ",") },
    ]
}
