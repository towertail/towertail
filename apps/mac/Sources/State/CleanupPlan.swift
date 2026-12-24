import CryptoKit
import Foundation
import Observation

/// The `fp` of a cleanup item (sampler `schema.Fingerprint`).
struct CleanupFingerprint: Codable, Sendable, Equatable {
    var dev: UInt64
    var ino: UInt64
    /// "dir" or "file".
    var kind: String
    var size: Int64
    /// Unix seconds.
    var mtime: Int64
}

/// One item of a cleanup plan (docs/wire.md §3.5). A scan rec item
/// (`recs[].items[]`) has only id, action, path, glob, bytes, fp and
/// params. Then `recID`, `label` and `group` are empty.
struct CleanupPlanItem: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var recID: String
    var label: String
    /// "safe" or "review".
    var group: String
    var kind: String?
    var regen: String?
    var action: String
    /// Absolute.
    var path: String
    var glob: String?
    var bytes: Int64
    var fp: CleanupFingerprint
    var params: [String: Int64]?
    /// Why an order cannot hold the item. Nil: the item can go.
    var blocked: String?

    enum CodingKeys: String, CodingKey {
        case id, label, group, kind, regen, action, path, glob, bytes, fp, params, blocked
        case recID = "rec_id"
    }

    init(id: String, recID: String = "", label: String = "", group: String = "", kind: String? = nil,
         regen: String? = nil, action: String, path: String, glob: String? = nil, bytes: Int64,
         fp: CleanupFingerprint, params: [String: Int64]? = nil, blocked: String? = nil) {
        self.id = id
        self.recID = recID
        self.label = label
        self.group = group
        self.kind = kind
        self.regen = regen
        self.action = action
        self.path = path
        self.glob = glob
        self.bytes = bytes
        self.fp = fp
        self.params = params
        self.blocked = blocked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        recID = try c.decodeIfPresent(String.self, forKey: .recID) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        regen = try c.decodeIfPresent(String.self, forKey: .regen)
        action = try c.decode(String.self, forKey: .action)
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        glob = try c.decodeIfPresent(String.self, forKey: .glob)
        bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
        fp = try c.decode(CleanupFingerprint.self, forKey: .fp)
        params = try c.decodeIfPresent([String: Int64].self, forKey: .params)
        blocked = try c.decodeIfPresent(String.self, forKey: .blocked)
    }

    /// A tool action (Docker, Go cache) runs a fixed command; the path is for display.
    var isToolAction: Bool { !action.hasPrefix("delete_") }

    /// The path text of the row: the glob goes after the folder.
    var displayPath: String {
        if let glob, !glob.isEmpty { return (path.hasSuffix("/") ? path : path + "/") + glob }
        return path
    }
}

/// A rec that the plan leaves out.
struct CleanupPlanSkip: Codable, Sendable, Equatable {
    static let elevated = "elevated"
    static let noItems = "no_items"
    static let review = "review"
    static let notSelected = "not_selected"
    static let badItem = "bad_item"

    var recID: String
    var label: String
    var path: String
    var bytes: Int64
    var reason: String

    enum CodingKeys: String, CodingKey {
        case label, path, bytes, reason
        case recID = "rec_id"
    }

    var reasonText: String {
        switch reason {
        case Self.elevated: return "needs admin rights: a signed order cannot delete it"
        case Self.noItems: return "no plan items from this sampler version"
        case Self.review: return "review item, not chosen"
        case Self.notSelected: return "not selected"
        case Self.badItem: return "the sampler sent a bad item"
        default: return reason
        }
    }
}

enum CleanupPlanState: String, Codable, Sendable {
    case draft, pending, ordered, done, dismissed, expired
    case unknown

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }

    var label: String {
        switch self {
        case .draft: return "Draft"
        case .pending: return "Waits for approval"
        case .ordered: return "Approved"
        case .done: return "Done"
        case .dismissed: return "Dismissed"
        case .expired: return "Expired"
        case .unknown: return "Unknown"
        }
    }
}

/// A disk cleanup plan (docs/wire.md §3.5). A plan deletes nothing. A
/// draft has no id, created, expires and updated time.
struct CleanupPlan: Codable, Sendable, Equatable {
    var id: UUID?
    var nodeID: UUID
    var jobID: UUID
    var state: CleanupPlanState
    /// "user", "ai" or "rules". Nil for a draft.
    var source: String?
    var requestedBy: UUID?
    var client: String?
    var note: String?
    var digest: String
    var totalBytes: Int64
    var items: [CleanupPlanItem]
    var skipped: [CleanupPlanSkip]
    var scanFinishedTs: Date
    var createdTs: Date?
    var expiresTs: Date?
    var updatedTs: Date?
    var dismissedBy: UUID?
    var orderID: UUID?

    enum CodingKeys: String, CodingKey {
        case id, state, source, client, note, digest, items, skipped
        case nodeID = "node_id"
        case jobID = "job_id"
        case requestedBy = "requested_by"
        case totalBytes = "total_bytes"
        case scanFinishedTs = "scan_finished_ts"
        case createdTs = "created_ts"
        case expiresTs = "expires_ts"
        case updatedTs = "updated_ts"
        case dismissedBy = "dismissed_by"
        case orderID = "order_id"
    }

    init(id: UUID? = nil, nodeID: UUID, jobID: UUID, state: CleanupPlanState, source: String? = nil,
         requestedBy: UUID? = nil, client: String? = nil, note: String? = nil, digest: String,
         totalBytes: Int64, items: [CleanupPlanItem], skipped: [CleanupPlanSkip] = [],
         scanFinishedTs: Date, createdTs: Date? = nil, expiresTs: Date? = nil, updatedTs: Date? = nil,
         dismissedBy: UUID? = nil, orderID: UUID? = nil) {
        self.id = id
        self.nodeID = nodeID
        self.jobID = jobID
        self.state = state
        self.source = source
        self.requestedBy = requestedBy
        self.client = client
        self.note = note
        self.digest = digest
        self.totalBytes = totalBytes
        self.items = items
        self.skipped = skipped
        self.scanFinishedTs = scanFinishedTs
        self.createdTs = createdTs
        self.expiresTs = expiresTs
        self.updatedTs = updatedTs
        self.dismissedBy = dismissedBy
        self.orderID = orderID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id)
        nodeID = try c.decode(UUID.self, forKey: .nodeID)
        jobID = try c.decode(UUID.self, forKey: .jobID)
        state = try c.decode(CleanupPlanState.self, forKey: .state)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        requestedBy = try c.decodeIfPresent(UUID.self, forKey: .requestedBy)
        client = try c.decodeIfPresent(String.self, forKey: .client)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        digest = try c.decodeIfPresent(String.self, forKey: .digest) ?? ""
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes) ?? 0
        items = try c.decodeIfPresent([CleanupPlanItem].self, forKey: .items) ?? []
        skipped = try c.decodeIfPresent([CleanupPlanSkip].self, forKey: .skipped) ?? []
        scanFinishedTs = try c.decode(Date.self, forKey: .scanFinishedTs)
        createdTs = try c.decodeIfPresent(Date.self, forKey: .createdTs)
        expiresTs = try c.decodeIfPresent(Date.self, forKey: .expiresTs)
        updatedTs = try c.decodeIfPresent(Date.self, forKey: .updatedTs)
        dismissedBy = try c.decodeIfPresent(UUID.self, forKey: .dismissedBy)
        orderID = try c.decodeIfPresent(UUID.self, forKey: .orderID)
    }

    var sourceText: String {
        switch source {
        case "ai": return "the AI"
        case "rules": return "the daily scan"
        default: return "a user"
        }
    }
}

/// The reply of `POST /v1/nodes/{id}/cleanup-plans`.
struct CleanupPlanReply: Codable, Sendable, Equatable {
    var plan: CleanupPlan
    /// A pending plan with the same digest was there already.
    var same: Bool
}

/// The plan digest of the sampler (`pkg/cleanup.PlanDigest`): SHA-256 over
/// netstrings, lowercase hex. The server checks it on a request, and the
/// sampler checks it before it deletes.
enum CleanupDigest {
    static let tag = "towertail-cleanup-plan-v1"

    static func plan(nodeID: UUID, jobID: UUID, items: [CleanupPlanItem]) -> String {
        SHA256.hash(data: form(nodeID: nodeID, jobID: jobID, items: items))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// The canonical bytes: the tag, the ids (lowercase), the item count,
    /// then each item sorted by id in byte order.
    static func form(nodeID: UUID, jobID: UUID, items: [CleanupPlanItem]) -> Data {
        var e = Netstrings()
        e.string(tag)
        e.string(nodeID.uuidString.lowercased())
        e.string(jobID.uuidString.lowercased())
        e.int(Int64(items.count))
        for it in items.sorted(by: { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }) {
            e.item(it)
        }
        return e.data
    }

    private struct Netstrings {
        var data = Data()

        mutating func string(_ s: String) {
            let b = Data(s.utf8)
            data.append(contentsOf: "\(b.count):".utf8)
            data.append(b)
            data.append(UInt8(ascii: ","))
        }

        mutating func int(_ v: Int64) { string(String(v)) }
        mutating func uint(_ v: UInt64) { string(String(v)) }

        mutating func item(_ it: CleanupPlanItem) {
            string(it.id)
            string(it.action)
            string(it.path)
            string(it.glob ?? "")
            int(it.bytes)
            uint(it.fp.dev)
            uint(it.fp.ino)
            string(it.fp.kind)
            int(it.fp.size)
            int(it.fp.mtime)
            let params = it.params ?? [:]
            let names = params.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            int(Int64(names.count))
            for k in names {
                string(k)
                int(params[k] ?? 0)
            }
        }
    }
}

enum CleanupPlanError: Error, LocalizedError, Equatable {
    /// 402: the plan of the org has no disk care.
    case planLimit
    /// 503: the server has no cleanup plans.
    case unavailable
    case noScan
    case changed
    case tooMany
    case notPending
    case noItems
    case forbidden(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .planLimit: return "Cleanup plans need a paid plan (Solo or Team)."
        case .unavailable: return "This server has no cleanup plans."
        case .noScan: return "The host has no finished full disk scan. Scan it first."
        case .changed: return "The scan changed. Make the plan again."
        case .tooMany: return "This host has too many plans that wait for approval. Dismiss one first."
        case .notPending: return "This plan does not wait for approval now."
        case .noItems: return "The scan has no items for a plan."
        case .forbidden(let msg), .server(let msg): return msg
        }
    }
}

/// The cleanup plan routes of the server. `RemoteClient` is the real one.
@MainActor
protocol CleanupPlanAPI: AnyObject {
    /// Newest first.
    func cleanupPlans(nodeID: UUID) async throws -> [CleanupPlan]
    func cleanupPlan(id: UUID) async throws -> CleanupPlan
    /// A draft from the newest finished full scan. The server stores nothing.
    func cleanupDraft(nodeID: UUID, jobID: UUID?, itemIDs: [String]?, review: Bool) async throws -> CleanupPlan
    func requestCleanupPlan(nodeID: UUID, jobID: UUID, itemIDs: [String], digest: String) async throws -> CleanupPlanReply
    func dismissCleanupPlan(id: UUID) async throws -> CleanupPlan
    /// A signed order (docs/wire.md §3.6). The app only reads it.
    func cleanupOrder(id: UUID) async throws -> CleanupOrder
    func cleanupPolicy(nodeID: UUID) async throws -> CleanupPolicy
    func setAllowCleanup(nodeID: UUID, allow: Bool) async throws
}

/// `cleanup_plan_updated` and `cleanup_order_updated` frames of the stream, for each node.
@MainActor
final class CleanupPlanFeed {
    private let plans = NodeStreams<CleanupPlan>()
    private let orders = NodeStreams<CleanupOrder>()

    func subscribe(nodeID: UUID) -> AsyncStream<CleanupPlan> { plans.subscribe(nodeID) }
    func subscribeOrders(nodeID: UUID) -> AsyncStream<CleanupOrder> { orders.subscribe(nodeID) }
    func publish(_ plan: CleanupPlan) { plans.publish(plan, node: plan.nodeID) }
    func publish(_ order: CleanupOrder) { orders.publish(order, node: order.nodeID) }

    @MainActor
    private final class NodeStreams<T: Sendable> {
        private var subs: [UUID: (node: UUID, cont: AsyncStream<T>.Continuation)] = [:]

        func subscribe(_ nodeID: UUID) -> AsyncStream<T> {
            let key = UUID()
            let (stream, cont) = AsyncStream<T>.makeStream()
            subs[key] = (nodeID, cont)
            cont.onTermination = { [weak self] _ in
                Task { @MainActor in self?.subs[key] = nil }
            }
            return stream
        }

        func publish(_ value: T, node: UUID) {
            for sub in subs.values where sub.node == node { sub.cont.yield(value) }
        }
    }
}

/// The plan of the sheet and the items that the user chose.
struct CleanupPlanReview: Equatable {
    var plan: CleanupPlan
    /// Item ids. Only a draft can change them.
    private(set) var selected: Set<String>

    /// A draft starts with the safe items that are not blocked. A stored
    /// plan shows its items as they are.
    init(plan: CleanupPlan) {
        self.plan = plan
        selected = Set(plan.items.filter {
            $0.blocked == nil && (plan.state != .draft || $0.group != DiskRecGroup.review.rawValue)
        }.map(\.id))
    }

    var isDraft: Bool { plan.state == .draft }

    func canToggle(_ item: CleanupPlanItem) -> Bool { isDraft && item.blocked == nil }

    func isOn(_ item: CleanupPlanItem) -> Bool { item.blocked == nil && selected.contains(item.id) }

    mutating func toggle(_ id: String) {
        guard let item = plan.items.first(where: { $0.id == id }), canToggle(item) else { return }
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    var selectedItems: [CleanupPlanItem] { plan.items.filter { isOn($0) } }
    var totalBytes: Int64 { selectedItems.reduce(0) { $0 + $1.bytes } }
    var blockedCount: Int { plan.items.filter { $0.blocked != nil }.count }

    /// The digest of the server is the digest of the items that the app shows.
    var digestMatches: Bool {
        CleanupDigest.plan(nodeID: plan.nodeID, jobID: plan.jobID, items: plan.items) == plan.digest.lowercased()
    }

    /// The digest of the chosen items. The server builds the same plan from the item ids.
    var requestDigest: String {
        CleanupDigest.plan(nodeID: plan.nodeID, jobID: plan.jobID, items: selectedItems)
    }

    var canRequest: Bool { isDraft && digestMatches && !selectedItems.isEmpty }
}

/// The cleanup plans of one remote host: the list in the Usage tab and the plan sheet.
@Observable
@MainActor
final class CleanupPlansModel {
    let nodeID: UUID
    @ObservationIgnored let api: any CleanupPlanAPI
    @ObservationIgnored private let feed: CleanupPlanFeed?
    @ObservationIgnored let now: () -> Date
    /// The web app. An admin approves an order there with a passkey.
    @ObservationIgnored let webURL: URL?

    /// Newest first.
    private(set) var plans: [CleanupPlan] = []
    private(set) var loaded = false
    /// False after a 503: the list hides.
    private(set) var available = true
    /// True after a 402: the list shows one line.
    private(set) var planLimit = false
    private(set) var busy = false
    /// The plan of the open sheet. Nil: no sheet.
    var review: CleanupPlanReview?
    /// The text of the last failed action, for the sheet or the toast.
    var error: String?
    /// The scan of an old sampler gives no items for a plan.
    private(set) var needsNewSampler = false
    /// The text after a request, in the sheet.
    private(set) var requested: String?
    /// The newest order of each plan, by plan id.
    private(set) var orders: [UUID: CleanupOrder] = [:]
    /// The cleanup policy of the host. Nil until it loads, or when the
    /// server has no signed orders.
    private(set) var policy: CleanupPolicy?

    init(nodeID: UUID, api: any CleanupPlanAPI, feed: CleanupPlanFeed? = nil, webURL: URL? = nil,
         now: @escaping () -> Date = Date.init) {
        self.nodeID = nodeID
        self.api = api
        self.feed = feed
        self.webURL = webURL
        self.now = now
    }

    var pending: [CleanupPlan] { plans.filter { $0.state == .pending } }

    func load() async {
        do {
            plans = try await api.cleanupPlans(nodeID: nodeID)
            available = true
            planLimit = false
        } catch CleanupPlanError.unavailable {
            available = false
        } catch CleanupPlanError.planLimit {
            planLimit = true
            plans = []
        } catch {
            Logger.shared.warn("cleanup plans: load failed: \(error)", category: "cloud")
        }
        loaded = true
        if available && !planLimit { await loadPolicy() }
    }

    /// A server with no signed orders (503) or a failed call leaves `policy` nil.
    func loadPolicy() async {
        do {
            policy = try await api.cleanupPolicy(nodeID: nodeID)
        } catch {
            policy = nil
            Logger.shared.debug("cleanup plans: no cleanup policy: \(error)", category: "cloud")
        }
    }

    /// Gets the order of a plan that has one, and the policy again.
    func refresh(for plan: CleanupPlan) async {
        await loadPolicy()
        guard let orderID = plan.orderID else { return }
        do {
            apply(try await api.cleanupOrder(id: orderID))
        } catch {
            Logger.shared.warn("cleanup plans: order load failed: \(error)", category: "cloud")
        }
    }

    /// Reads the frames of the stream until the task ends.
    func watch() async {
        guard let feed else { return }
        let plans = feed.subscribe(nodeID: nodeID)
        let orders = feed.subscribeOrders(nodeID: nodeID)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in for await plan in plans { self.apply(plan) } }
            group.addTask { @MainActor in for await order in orders { self.apply(order) } }
        }
    }

    /// Keeps the newest order of its plan.
    func apply(_ order: CleanupOrder) {
        guard order.nodeID == nodeID else { return }
        if let old = orders[order.planID], old.id != order.id, old.issuedTs > order.issuedTs { return }
        orders[order.planID] = order
    }

    func order(for plan: CleanupPlan) -> CleanupOrder? { plan.id.flatMap { orders[$0] } }

    /// The web page that makes and signs the order:
    /// `<web>/hosts/<node>/cleanup/<plan>?approve=1`.
    func approveURL(_ plan: CleanupPlan) -> URL? {
        guard let webURL, let id = plan.id,
              var parts = URLComponents(url: webURL, resolvingAgainstBaseURL: false) else { return nil }
        let base = parts.path.hasSuffix("/") ? String(parts.path.dropLast()) : parts.path
        parts.path = base + "/hosts/\(nodeID.uuidString.lowercased())/cleanup/\(id.uuidString.lowercased())"
        parts.queryItems = [URLQueryItem(name: "approve", value: "1")]
        return parts.url
    }

    /// "Approve in browser" shows for a pending plan when the server has
    /// signed orders and no order of the plan waits for the host.
    func canApprove(_ plan: CleanupPlan) -> Bool {
        guard plan.state == .pending, policy != nil, approveURL(plan) != nil else { return false }
        return order(for: plan)?.state != .approved
    }

    /// Puts a new or changed plan into the list and into the open sheet.
    func apply(_ plan: CleanupPlan) {
        guard plan.nodeID == nodeID, let id = plan.id else { return }
        if let i = plans.firstIndex(where: { $0.id == id }) {
            plans[i] = plan
        } else {
            plans.insert(plan, at: 0)
        }
        if review?.plan.id == id { review?.plan = plan }
    }

    /// Opens the sheet with a draft from the newest full scan. Review items
    /// are in the draft, but not chosen.
    func newDraft() async {
        requested = nil
        await run {
            let draft = try await self.api.cleanupDraft(nodeID: self.nodeID, jobID: nil, itemIDs: nil, review: true)
            self.review = CleanupPlanReview(plan: draft)
        }
    }

    func show(_ plan: CleanupPlan) {
        requested = nil
        error = nil
        review = CleanupPlanReview(plan: plan)
    }

    func close() {
        review = nil
        requested = nil
        error = nil
    }

    func toggle(_ itemID: String) { review?.toggle(itemID) }

    /// "Ask for approval": stores a pending plan of the chosen items. It approves nothing.
    func requestApproval() async {
        guard let r = review, r.canRequest else { return }
        await run {
            let reply = try await self.api.requestCleanupPlan(
                nodeID: self.nodeID, jobID: r.plan.jobID,
                itemIDs: r.selectedItems.map(\.id).sorted(), digest: r.requestDigest)
            self.apply(reply.plan)
            self.review = CleanupPlanReview(plan: reply.plan)
            self.requested = reply.same
                ? "The same plan waits for approval already."
                : "Asked for approval. An admin approves the plan on a device."
        }
    }

    func dismiss(_ plan: CleanupPlan) async {
        guard let id = plan.id else { return }
        await run {
            self.apply(try await self.api.dismissCleanupPlan(id: id))
        }
    }

    private func run(_ action: () async throws -> Void) async {
        busy = true
        error = nil
        needsNewSampler = false
        defer { busy = false }
        do {
            try await action()
        } catch CleanupPlanError.planLimit {
            planLimit = true
            error = CleanupPlanError.planLimit.errorDescription
        } catch CleanupPlanError.noItems {
            needsNewSampler = true
            error = CleanupPlanError.noItems.errorDescription
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
