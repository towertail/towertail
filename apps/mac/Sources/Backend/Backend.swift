import Foundation
import SwiftUI

/// Selects which backend implementation wires up at app launch. Hardcoded
/// to `.local` today. The mode toggle ships with the actual remote server
/// in Phase 3 of `docs/PLAN.md`.
enum BackendMode: Sendable {
    case local
    case remote
}

/// Single seam the UI goes through for both data-in (observable stores)
/// and actions-out (mutations). `LocalBackend` wraps today's in-process
/// collector/notifier/node stack. `RemoteBackend` (stub) will eventually
/// be a thin HTTP/WebSocket client.
@MainActor
protocol Backend: AnyObject {
    // Observable state surfaces the UI injects via @Environment.
    var servers: ServerStore { get }
    var nodes: NodeStore { get }
    var clientSettings: ClientSettings { get }
    var serverSettings: ServerSettings { get }
    /// Kept on the protocol so server cards can show an "updating…"
    /// indicator without a separate injection. Remote mode returns an
    /// idle stub — the real server pushes the binaries there.
    var samplerUpdater: SamplerUpdateCoordinator { get }

    // Lifecycle.
    func start()
    func stop()

    // Node CRUD. `async throws` so Remote implementations can fail on
    // network errors — Local is effectively infallible today.
    func addNode(_ node: Node) async throws
    func addNodes(_ nodes: [Node]) async throws
    func updateNode(_ node: Node) async throws
    func removeNode(id: UUID) async throws
    func setNodeEnabled(id: UUID, enabled: Bool) async throws
    func setNodeSnooze(id: UUID, until: Date?) async throws
    func setNodeFavorite(id: UUID, favorite: Bool) async throws

    // ServerSettings live here in Local mode and on the server in Remote
    // mode. ClientSettings are always local — mutate them directly on
    // the @Observable.
    func updateServerSettings(_ settings: ServerSettings) async throws

    /// Asks the collector to drop any cached pacer state for `id` and
    /// start fresh on its next tick. Used by the Preferences "Test"
    /// button: after a successful test on a host whose pacer halted on
    /// a permanent error, the user expects polling to resume without
    /// having to disable+re-enable the node. Remote mode forwards this
    /// to the server; Local mode pokes the in-process collector.
    func respawnPacer(id: UUID) async

    /// Last disk scan results of each node.
    var diskScans: DiskScanStore { get }

    /// Scanner for the Usage sub-tab of DISK.
    func diskScanner(for node: Node) -> any DiskScanner

    /// The server that keeps the disk data of the node: the server in
    /// remote mode, Cloud for a Cloud host. Nil when the app keeps the data.
    func diskCloud(for node: Node) -> DiskCloud?

    /// Loads Cloud history over REST. Nil when no Cloud account is signed in. The name is not
    /// `history`, because `LocalBackend` has a `HistoryStore` with that name.
    var cloudHistory: (any CloudHistoryLoader)? { get }
}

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
    /// Asks the sampler to stop a session and all processes under it. The server gives no result.
    func stopTree(host: UUID, target: TreeStopTarget) async throws
}

/// SwiftUI environment key for the active backend. Views that mutate
/// state (e.g. ServersPane's add/remove buttons) read this and route
/// calls through `backend.addNode(...)` etc. instead of poking
/// `NodeStore` directly. Default is a lazily-constructed `LocalBackend`
/// for Previews / tests that forget to inject; production App code
/// always supplies the real one from `AppEnvironment`.
@MainActor
private struct BackendEnvironmentKey: @preconcurrency EnvironmentKey {
    static let defaultValue: (any Backend)? = nil
}

extension EnvironmentValues {
    var backend: (any Backend)? {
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
