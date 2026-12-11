import Foundation
import Observation

/// `GET /v1/nodes/{id}/daily-scan` (docs/wire.md §3.1, "Daily scan").
struct DailyScanState: Codable, Sendable, Equatable {
    /// The setting that applies: the host, else the org, else the built-in rule.
    var on: Bool
    /// `on` with a plan that permits it and disk scans on.
    var effective: Bool
    /// The host setting. Nil follows the org.
    var setting: Bool?
    /// The org setting. Nil follows the built-in rule (`incremental`).
    var orgDefault: Bool?
    var hourUtc: Int
    var planOk: Bool
    var scansAllowed: Bool
    var incremental: Bool
    var last: DiskScanJob?
    var next: Date?
    var hint: DailyScanHint?

    enum CodingKeys: String, CodingKey {
        case on, effective, setting, incremental, last, next, hint
        case orgDefault = "org_default"
        case hourUtc = "hour_utc"
        case planOk = "plan_ok"
        case scansAllowed = "scans_allowed"
    }

    /// The value of "Follow org".
    var orgValue: Bool { orgDefault ?? incremental }
}

/// Why the server suggests the daily scan.
struct DailyScanHint: Codable, Sendable, Equatable {
    static let diskFull = "disk_full"
    static let fillsSoon = "fills_soon"
    static let fastGrowth = "fast_growth"

    var reasons: [String]
    var mount: String
    var usedRatio: Double
    var growth24h: Int64
    var daysToFull: Double?

    enum CodingKeys: String, CodingKey {
        case reasons, mount
        case usedRatio = "used_ratio"
        case growth24h = "growth_24h"
        case daysToFull = "days_to_full"
    }
}

enum DailyScanError: Error, LocalizedError, Equatable {
    case planLimit
    case scansOff
    /// The server has no disk scans (503).
    case unavailable
    case forbidden(String)

    var errorDescription: String? {
        switch self {
        case .planLimit: return "Daily scans need a paid plan."
        case .scansOff: return "Disk scans are off for this host."
        case .unavailable: return "This server has no disk scans."
        case .forbidden(let msg): return msg
        }
    }
}

/// The daily scan routes of the server. `RemoteClient` is the real one.
@MainActor
protocol DailyScanAPI: AnyObject {
    func dailyScan(nodeId: UUID) async throws -> DailyScanState
    /// `on` nil follows the org. `hourUtc` nil keeps the stored hour.
    func setDailyScan(nodeId: UUID, on: Bool?, hourUtc: Int?) async throws -> DailyScanState
    func dailyScanHint(nodeId: UUID, never: Bool) async throws
}

/// The daily scan state of one remote host, for the low-disk card and the switch.
@Observable
@MainActor
final class DailyScanModel {
    /// The daily scan runs at this local hour of the Mac.
    static let localHour = 3

    let nodeID: UUID
    @ObservationIgnored private let api: any DailyScanAPI
    @ObservationIgnored let now: () -> Date
    @ObservationIgnored let timeZone: TimeZone

    private(set) var state: DailyScanState?
    private(set) var busy = false
    /// True after a turn-on from the card. The card then shows the next run.
    private(set) var turnedOn = false
    /// The text of the last failed action, for the toast.
    var error: String?

    init(nodeID: UUID, api: any DailyScanAPI, now: @escaping () -> Date = Date.init, timeZone: TimeZone = .current) {
        self.nodeID = nodeID
        self.api = api
        self.now = now
        self.timeZone = timeZone
    }

    var showsCard: Bool { state != nil && (turnedOn || state?.hint != nil) }

    func load() async {
        do {
            state = try await api.dailyScan(nodeId: nodeID)
        } catch DailyScanError.unavailable {
            state = nil
        } catch {
            Logger.shared.warn("daily scan: load failed: \(error)", category: "cloud")
        }
    }

    /// Sends `on: true` and the UTC hour of 03:00 local time. When disk
    /// scans are off, `allowScans` turns them on first.
    func turnOn(allowScans: (() async throws -> Void)? = nil) async {
        let fromCard = state?.hint != nil
        await run {
            if self.state?.scansAllowed == false, let allowScans { try await allowScans() }
            let hour = Self.utcHour(ofLocal: Self.localHour, at: self.now(), in: self.timeZone)
            self.state = try await self.api.setDailyScan(nodeId: self.nodeID, on: true, hourUtc: hour)
            self.turnedOn = fromCard
        }
    }

    /// Off (false) or "Follow org" (nil). Use `turnOn` for on.
    func setOn(_ on: Bool?) async {
        await run {
            self.state = try await self.api.setDailyScan(nodeId: self.nodeID, on: on, hourUtc: nil)
        }
    }

    /// Hides the card for 30 days.
    func notNow() async { await dismiss(never: false) }

    /// Hides the card for good.
    func never() async { await dismiss(never: true) }

    func closeConfirmation() { turnedOn = false }

    private func dismiss(never: Bool) async {
        await run {
            try await self.api.dailyScanHint(nodeId: self.nodeID, never: never)
            self.state?.hint = nil
        }
    }

    private func run(_ action: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            try await action()
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// The UTC hour of the next `hour`:00 in `tz`. A zone with a half-hour
    /// offset rounds down to the full hour.
    static func utcHour(ofLocal hour: Int, at now: Date, in tz: TimeZone) -> Int {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = tz
        let next = local.nextDate(after: now, matching: DateComponents(hour: hour, minute: 0, second: 0),
                                  matchingPolicy: .nextTime) ?? now
        return utcCalendar.component(.hour, from: next)
    }

    /// The next time of `hourUtc`:00 UTC.
    static func nextSlot(hourUtc: Int, after now: Date) -> Date {
        utcCalendar.nextDate(after: now, matching: DateComponents(hour: hourUtc, minute: 0, second: 0),
                             matchingPolicy: .nextTime) ?? now
    }

    private static let utcCalendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
}
