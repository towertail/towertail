import Foundation
import SwiftUI

/// The disk routes of a server and the stream frames of its jobs, plans
/// and orders. The server keeps the scans, the diff, the daily scan and the
/// cleanup plans.
@MainActor
struct DiskCloud {
    let client: RemoteClient
    let scanJobs: DiskScanJobFeed
    let planFeed: CleanupPlanFeed

    /// The web app, where an admin signs cleanup orders.
    var webURL: URL { CloudAccount.dashboardURL(for: client.config.endpoint) }
}

/// What the popover and the full view need to fill the series of a Cloud host.
@MainActor
protocol CloudHistoryLoader: AnyObject {
    /// Fills the 30 min card series of the hosts.
    func backfillCards(_ ids: [UUID]) async
    /// The series of a window. Throws the client error.
    func window(host: UUID, metrics: [String], window: ClosedRange<Date>, step: Duration) async throws -> RemoteHistoryResponse
    func disks(host: UUID, window: ClosedRange<Date>) async throws -> RemoteDiskHistory
    func processesAt(host: UUID, bucket: ProcBucket, by: ProcSort) async throws -> RemoteProcessSnapshot
    /// The stored snapshot of a bucket. It sends no request.
    func cachedProcessesAt(host: UUID, bucket: ProcBucket, by: ProcSort) async -> RemoteProcessSnapshot?
    func offenders(host: UUID, window: ClosedRange<Date>, by: ProcSort) async throws -> RemoteOffenders
    func process(host: UUID, key: String, window: ClosedRange<Date>, step: Duration) async throws -> RemoteProcessDetail
    /// The detail of one AI session. It asks the sampler through a job and waits for the result.
    func agentDetail(host: UUID, key: AgentKey) async throws -> AgentDetail
}

@MainActor
private struct BackendEnvironmentKey: @preconcurrency EnvironmentKey {
    static let defaultValue: LocalBackend? = nil
}

extension EnvironmentValues {
    var backend: LocalBackend? {
        get { self[BackendEnvironmentKey.self] }
        set { self[BackendEnvironmentKey.self] = newValue }
    }
}

/// Reports what is on screen, so Cloud sends data for it. Nil when the app
/// has no Cloud stream.
@MainActor
private struct ViewLeaseEnvironmentKey: @preconcurrency EnvironmentKey {
    static let defaultValue: ViewLeaseController? = nil
}

extension EnvironmentValues {
    var viewLease: ViewLeaseController? {
        get { self[ViewLeaseEnvironmentKey.self] }
        set { self[ViewLeaseEnvironmentKey.self] = newValue }
    }
}
