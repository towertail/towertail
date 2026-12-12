import Foundation

/// Export envelope written to disk when the user picks "Export settings…".
/// The shape is deliberately a superset of `PersistedSettings` so future
/// additions can land by extending both types in lockstep — the import
/// code only copies over the sections the user ticked, so unknown fields
/// on older builds are simply ignored rather than stomping state.
struct SettingsExport: Codable, Equatable {
    static let currentVersion = 1

    var version: Int
    var exportedAt: Date
    var appVersion: String?
    /// OS id of the app that wrote this file — "darwin", "windows", or "linux".
    /// The importer renders a banner when `sourcePlatform` differs from the
    /// running OS so the user notices cross-OS imports before merging.
    var sourcePlatform: String?

    var general: GeneralSection
    var globalThresholds: PersistedThresholds
    /// Imported with `globalThresholds`. Nil in files from older builds.
    var longProc: LongProcRule?
    var aiSessions: AISessionRule?
    var notifications: NotificationsSection
    var nodes: [Node]
    /// Foreign `platform.<os>` blocks carried verbatim from the source file.
    /// A Mac export includes its own `platform.darwin` implicitly via `general`,
    /// plus any `platform.windows` / `platform.linux` blocks already on disk —
    /// so a user who exports from Mac, imports on Windows, then exports again
    /// never loses their original Windows prefs.
    var platformBlocks: [String: JSONValue]?

    struct GeneralSection: Codable, Equatable {
        var localPollingIntervalSeconds: Int
        var sshPollingIntervalSeconds: Int
        var cardDensity: String
        var launchAtLogin: Bool
        var autoUpdateSamplersEnabled: Bool
        /// Nil in files from older builds.
        var autoUpdateSamplersChosen: Bool?
        var defaultTerminalApp: String
        var postWakeGraceSeconds: Int?
        var menuBarIconStyle: String?
        var popoverLayout: String?

        enum CodingKeys: String, CodingKey {
            case localPollingIntervalSeconds, sshPollingIntervalSeconds
            case cardDensity, launchAtLogin, autoUpdateSamplersEnabled, autoUpdateSamplersChosen
            case defaultTerminalApp, postWakeGraceSeconds, menuBarIconStyle, popoverLayout
        }
    }

    struct NotificationsSection: Codable, Equatable {
        var notificationsEnabled: Bool
        var notifyWarn: Bool
        var notifyCritical: Bool
        var notifyDebounceSeconds: Int
    }

    static func from(_ p: PersistedSettings, appVersion: String? = nil) -> SettingsExport {
        SettingsExport(
            version: currentVersion,
            exportedAt: Date(),
            appVersion: appVersion,
            sourcePlatform: "darwin",
            general: GeneralSection(
                localPollingIntervalSeconds: p.localPollingIntervalSeconds,
                sshPollingIntervalSeconds: p.sshPollingIntervalSeconds,
                cardDensity: p.cardDensity,
                launchAtLogin: p.launchAtLogin,
                autoUpdateSamplersEnabled: p.autoUpdateSamplersEnabled,
                autoUpdateSamplersChosen: p.autoUpdateSamplersChosen,
                defaultTerminalApp: p.defaultTerminalApp,
                postWakeGraceSeconds: p.postWakeGraceSeconds,
                menuBarIconStyle: p.menuBarIconStyle,
                popoverLayout: p.popoverLayout
            ),
            globalThresholds: p.thresholds,
            longProc: p.longProc,
            aiSessions: p.aiSessions,
            notifications: NotificationsSection(
                notificationsEnabled: p.notificationsEnabled,
                notifyWarn: p.notifyWarn,
                notifyCritical: p.notifyCritical,
                notifyDebounceSeconds: p.notifyDebounceSeconds
            ),
            nodes: p.nodes,
            platformBlocks: p.platformBlocks.foreign.isEmpty ? nil : p.platformBlocks.foreign
        )
    }
}

/// Which top-level sections the user chose to import. `serverThresholds`
/// is independent of `servers` so a user can sync just per-node threshold
/// overrides without replacing host definitions (useful when the hosts
/// already exist on the target Mac with local SSH key config).
struct ImportSelection: Equatable {
    var general: Bool
    var globalThresholds: Bool
    var notifications: Bool
    var servers: Bool
    var serverThresholds: Bool
    var serverStrategy: ServerStrategy

    enum ServerStrategy: String, CaseIterable {
        case merge     // add new, update matching by id (or name), keep others
        case overwrite // replace entire list with the imported set
    }

    static let allDefaults = ImportSelection(
        general: true,
        globalThresholds: true,
        notifications: true,
        servers: true,
        serverThresholds: true,
        serverStrategy: .merge
    )
}

struct ImportApplyReport: Equatable {
    var generalApplied: Bool
    var globalThresholdsApplied: Bool
    var notificationsApplied: Bool
    var serversAdded: Int
    var serversUpdated: Int
    var serversRemoved: Int
    var serverThresholdsUpdated: Int

    var summary: String {
        var parts: [String] = []
        if generalApplied { parts.append("general") }
        if globalThresholdsApplied { parts.append("thresholds") }
        if notificationsApplied { parts.append("notifications") }
        if serversAdded + serversUpdated + serversRemoved > 0 {
            var s = "servers(+\(serversAdded)"
            if serversUpdated > 0 { s += " ~\(serversUpdated)" }
            if serversRemoved > 0 { s += " -\(serversRemoved)" }
            s += ")"
            parts.append(s)
        }
        if serverThresholdsUpdated > 0 {
            parts.append("server-thresholds(\(serverThresholdsUpdated))")
        }
        return parts.isEmpty ? "no changes" : parts.joined(separator: ", ")
    }
}

enum SettingsTransferError: LocalizedError {
    case unreadable(String)
    case unsupportedVersion(Int)
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let m): return "Couldn't read file: \(m)"
        case .unsupportedVersion(let v): return "Unsupported settings version: \(v)"
        case .malformed(let m): return "File isn't a valid Towertail settings export: \(m)"
        }
    }
}

enum SettingsTransfer {
    static func encode(_ export: SettingsExport) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(export)
    }

    static func decode(_ data: Data) throws -> SettingsExport {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        do {
            let export = try dec.decode(SettingsExport.self, from: data)
            if export.version > SettingsExport.currentVersion {
                throw SettingsTransferError.unsupportedVersion(export.version)
            }
            return export
        } catch let e as SettingsTransferError {
            throw e
        } catch {
            throw SettingsTransferError.malformed(error.localizedDescription)
        }
    }

    /// Folds the selected sections of `imported` into `base` and returns
    /// the merged PersistedSettings plus a report of what changed. Pure —
    /// no disk I/O, no AppKit — so it can be unit-tested and the caller
    /// decides when to persist.
    static func apply(
        _ imported: SettingsExport,
        to base: PersistedSettings,
        selection: ImportSelection
    ) -> (merged: PersistedSettings, report: ImportApplyReport) {
        var out = base
        var report = ImportApplyReport(
            generalApplied: false,
            globalThresholdsApplied: false,
            notificationsApplied: false,
            serversAdded: 0,
            serversUpdated: 0,
            serversRemoved: 0,
            serverThresholdsUpdated: 0
        )

        if selection.general {
            out.localPollingIntervalSeconds = imported.general.localPollingIntervalSeconds
            out.sshPollingIntervalSeconds = imported.general.sshPollingIntervalSeconds
            out.cardDensity = imported.general.cardDensity
            out.launchAtLogin = imported.general.launchAtLogin
            // Same rule as the settings file: only a choice of the user turns it off.
            let chosen = imported.general.autoUpdateSamplersChosen ?? false
            out.autoUpdateSamplersChosen = chosen
            out.autoUpdateSamplersEnabled = chosen ? imported.general.autoUpdateSamplersEnabled : true
            out.defaultTerminalApp = imported.general.defaultTerminalApp
            if let grace = imported.general.postWakeGraceSeconds {
                out.postWakeGraceSeconds = grace
            }
            if let style = imported.general.menuBarIconStyle {
                out.menuBarIconStyle = style
            }
            if let layout = imported.general.popoverLayout {
                out.popoverLayout = layout
            }
            report.generalApplied = true
        }

        if selection.globalThresholds {
            let currentAlerts = out.thresholds.alerts
            let currentMuted = out.thresholds.muted
            out.thresholds = imported.globalThresholds
            // An export from before mutes keeps the current mutes.
            if imported.globalThresholds.muted == nil { out.thresholds.muted = currentMuted }
            // An export from before alert rules keeps the current rules.
            if imported.globalThresholds.legacySustain != nil {
                out.thresholds.alerts = currentAlerts
                out.thresholds.legacySustain = nil
            }
            if let rule = imported.longProc { out.longProc = rule }
            if let rule = imported.aiSessions { out.aiSessions = rule }
            report.globalThresholdsApplied = true
        }

        if selection.notifications {
            out.notificationsEnabled = imported.notifications.notificationsEnabled
            out.notifyWarn = imported.notifications.notifyWarn
            out.notifyCritical = imported.notifications.notifyCritical
            out.notifyDebounceSeconds = imported.notifications.notifyDebounceSeconds
            report.notificationsApplied = true
        }

        // Always merge foreign platform blocks — if the imported file was
        // written by the Windows client, its `platform.windows` block is the
        // newer source of truth and replaces whatever we had on disk. Blocks
        // for platforms not present in the import are preserved as-is.
        if let incoming = imported.platformBlocks {
            var merged = out.platformBlocks.foreign
            for (key, value) in incoming {
                merged[key] = value
            }
            out.platformBlocks = PlatformBlocks(foreign: merged)
        }

        if selection.servers {
            let merge = mergeServers(
                existing: out.nodes,
                incoming: imported.nodes,
                strategy: selection.serverStrategy
            )
            out.nodes = merge.nodes
            report.serversAdded = merge.added
            report.serversUpdated = merge.updated
            report.serversRemoved = merge.removed
        } else if selection.serverThresholds {
            // Apply just the per-node threshold overrides onto matching
            // existing nodes. Match by id first, then by displayName so
            // users who hand-created the same host on both Macs still get
            // their thresholds synced.
            var updated = 0
            var byId = Dictionary(uniqueKeysWithValues: out.nodes.enumerated().map { ($1.id, $0) })
            var byName = Dictionary(out.nodes.enumerated().map { ($1.displayName, $0) }, uniquingKeysWith: { a, _ in a })
            for inc in imported.nodes {
                let idx = byId[inc.id] ?? byName[inc.displayName]
                guard let i = idx else { continue }
                if out.nodes[i].thresholdOverrides != inc.thresholdOverrides
                    || out.nodes[i].customAlerts != inc.customAlerts
                    || out.nodes[i].customLongProc != inc.customLongProc
                    || out.nodes[i].ignoredProcs != inc.ignoredProcs
                    || out.nodes[i].mutedSignals != inc.mutedSignals {
                    out.nodes[i].thresholdOverrides = inc.thresholdOverrides
                    out.nodes[i].customAlerts = inc.customAlerts
                    out.nodes[i].customLongProc = inc.customLongProc
                    out.nodes[i].ignoredProcs = inc.ignoredProcs
                    out.nodes[i].mutedSignals = inc.mutedSignals
                    updated += 1
                }
                // Reindex in case displayName was the match path and
                // the id differed — subsequent lookups should still work.
                byId[out.nodes[i].id] = i
                byName[out.nodes[i].displayName] = i
            }
            report.serverThresholdsUpdated = updated
        }

        return (out, report)
    }

    private struct MergeResult {
        var nodes: [Node]
        var added: Int
        var updated: Int
        var removed: Int
    }

    private static func mergeServers(
        existing: [Node],
        incoming: [Node],
        strategy: ImportSelection.ServerStrategy
    ) -> MergeResult {
        switch strategy {
        case .overwrite:
            let removed = existing.filter { e in !incoming.contains(where: { $0.id == e.id }) }.count
            let added = incoming.filter { i in !existing.contains(where: { $0.id == i.id }) }.count
            let updated = incoming.count - added
            return MergeResult(nodes: incoming, added: added, updated: updated, removed: removed)
        case .merge:
            var out = existing
            var added = 0
            var updated = 0
            for inc in incoming {
                if let i = out.firstIndex(where: { $0.id == inc.id }) {
                    if out[i] != inc {
                        out[i] = inc
                        updated += 1
                    }
                } else if let i = out.firstIndex(where: {
                    $0.kind == inc.kind
                    && $0.displayName == inc.displayName
                    && $0.sshUser == inc.sshUser
                    && $0.sshHost == inc.sshHost
                }) {
                    // Same host by identity tuple — overwrite in place but
                    // keep the existing id so history rows stay joined.
                    var merged = inc
                    merged.id = out[i].id
                    if out[i] != merged {
                        out[i] = merged
                        updated += 1
                    }
                } else {
                    out.append(inc)
                    added += 1
                }
            }
            return MergeResult(nodes: out, added: added, updated: updated, removed: 0)
        }
    }
}
