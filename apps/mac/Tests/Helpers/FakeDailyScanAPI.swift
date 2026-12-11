import Foundation
@testable import Towertail

/// A scripted daily scan server. It acts as the real one for the hint and the setting.
@MainActor
final class FakeDailyScanAPI: DailyScanAPI {
    var state: DailyScanState
    var putError: Error?
    var getError: Error?
    private(set) var puts: [(on: Bool?, hourUtc: Int?)] = []
    private(set) var hints: [Bool] = []

    init(state: DailyScanState) { self.state = state }

    func dailyScan(nodeId: UUID) async throws -> DailyScanState {
        if let getError { throw getError }
        return state
    }

    func setDailyScan(nodeId: UUID, on: Bool?, hourUtc: Int?) async throws -> DailyScanState {
        puts.append((on, hourUtc))
        if let putError { throw putError }
        state.setting = on
        if let hourUtc { state.hourUtc = hourUtc }
        state.on = on ?? state.orgValue
        state.effective = state.on && state.planOk && state.scansAllowed
        state.next = state.effective ? DailyScanModel.nextSlot(hourUtc: state.hourUtc, after: Date()) : nil
        if state.effective { state.hint = nil }
        return state
    }

    func dailyScanHint(nodeId: UUID, never: Bool) async throws {
        hints.append(never)
        state.hint = nil
    }

    static func lowDisk(planOk: Bool = true, scansAllowed: Bool = true) -> DailyScanState {
        DailyScanState(
            on: false, effective: false, setting: nil, orgDefault: nil, hourUtc: 3,
            planOk: planOk, scansAllowed: scansAllowed, incremental: true, last: nil, next: nil,
            hint: DailyScanHint(reasons: [DailyScanHint.diskFull, DailyScanHint.fastGrowth], mount: "/",
                                usedRatio: 0.92, growth24h: 20_400_000_000, daysToFull: 4.2))
    }
}
