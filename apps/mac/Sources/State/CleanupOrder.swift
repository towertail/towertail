import Foundation

enum CleanupOrderState: String, Codable, Sendable {
    case awaitingSignature = "awaiting_signature"
    case approved, done, refused, expired
    case unknown

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }

    var label: String {
        switch self {
        case .awaitingSignature: return "Waits for a signature"
        case .approved: return "Approved"
        case .done: return "Done"
        case .refused: return "Refused"
        case .expired: return "Expired"
        case .unknown: return "Unknown"
        }
    }

    /// The order can still change.
    var isOpen: Bool { self == .awaitingSignature || self == .approved }
}

/// One approval of an order.
struct CleanupOrderApproval: Codable, Sendable, Equatable {
    var userID: UUID
    var name: String
    var fingerprint: String
    var ts: Date

    enum CodingKeys: String, CodingKey {
        case name, fingerprint, ts
        case userID = "user_id"
    }
}

/// The result of one item on the host (sampler `schema.CleanupItemResult`).
struct CleanupItemResult: Codable, Sendable, Equatable {
    static let deleted = "deleted"
    static let skipped = "skipped"
    static let failed = "failed"

    var id: String
    var state: String
    var freedBytes: Int64
    var reason: String?

    enum CodingKeys: String, CodingKey {
        case id, state, reason
        case freedBytes = "freed_bytes"
    }
}

/// The report of the sampler (sampler `schema.CleanupReport`).
struct CleanupReport: Codable, Sendable, Equatable {
    var v: Int
    var orderID: String
    /// "done" or "refused".
    var state: String
    var code: String?
    var reason: String?
    var approvers: [String]
    var items: [CleanupItemResult]
    var freedBytes: Int64
    var startedTs: String
    var durationMs: Int64

    enum CodingKeys: String, CodingKey {
        case v, state, code, reason, approvers, items
        case orderID = "order_id"
        case freedBytes = "freed_bytes"
        case startedTs = "started_ts"
        case durationMs = "duration_ms"
    }

    init(v: Int = 1, orderID: String, state: String, code: String? = nil, reason: String? = nil,
         approvers: [String] = [], items: [CleanupItemResult] = [], freedBytes: Int64 = 0,
         startedTs: String = "", durationMs: Int64 = 0) {
        self.v = v
        self.orderID = orderID
        self.state = state
        self.code = code
        self.reason = reason
        self.approvers = approvers
        self.items = items
        self.freedBytes = freedBytes
        self.startedTs = startedTs
        self.durationMs = durationMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 0
        orderID = try c.decodeIfPresent(String.self, forKey: .orderID) ?? ""
        state = try c.decode(String.self, forKey: .state)
        code = try c.decodeIfPresent(String.self, forKey: .code)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        approvers = try c.decodeIfPresent([String].self, forKey: .approvers) ?? []
        items = try c.decodeIfPresent([CleanupItemResult].self, forKey: .items) ?? []
        freedBytes = try c.decodeIfPresent(Int64.self, forKey: .freedBytes) ?? 0
        startedTs = try c.decodeIfPresent(String.self, forKey: .startedTs) ?? ""
        durationMs = try c.decodeIfPresent(Int64.self, forKey: .durationMs) ?? 0
    }

    func result(for itemID: String) -> CleanupItemResult? { items.first { $0.id == itemID } }

    /// Why the host refused the order.
    var refusalText: String {
        if let reason, !reason.isEmpty { return reason }
        switch code {
        case "cleanup_off": return "cleanup is off on the host"
        case "runs_as_root": return "the sampler runs as root"
        case "bad_policy": return "the host file of cleanup is bad"
        case "unsupported_os": return "the host OS has no cleanup"
        case "bad_signature": return "the signature is not valid"
        case "unknown_key": return "the host does not trust the key"
        case "too_few_approvers": return "the order has too few approvals"
        case "wrong_host": return "the order is for a different host"
        case "expired": return "the order expired"
        case "replay": return "the host saw this order before"
        case "not_allowed": return "an item is not allowed on the host"
        case "too_large": return "the order is larger than the limit of the host"
        case "busy": return "a different cleanup runs on the host"
        default: return code ?? "no reason"
        }
    }
}

/// The exact object that the approvers sign (sampler `schema.CleanupOrder`).
/// The app does not sign. It keeps the object only to show it.
struct SignedCleanupOrder: Codable, Sendable, Equatable {
    var v: Int
    var id: String
    var planID: String
    var nodeID: String
    var machineID: String
    /// Unix seconds.
    var issuedTs: Int64
    var expiresTs: Int64
    var nonce: String
    var planDigest: String
    var items: [CleanupPlanItem]

    enum CodingKeys: String, CodingKey {
        case v, id, nonce, items
        case planID = "plan_id"
        case nodeID = "node_id"
        case machineID = "machine_id"
        case issuedTs = "issued_ts"
        case expiresTs = "expires_ts"
        case planDigest = "plan_digest"
    }
}

/// A signed cleanup order (docs/wire.md §3.6). The app shows its state.
/// It does not make, sign or approve an order.
struct CleanupOrder: Codable, Sendable, Equatable, Identifiable {
    var id: UUID
    var nodeID: UUID
    var planID: UUID
    var state: CleanupOrderState
    var reason: String?
    var items: [CleanupPlanItem]
    var totalBytes: Int64
    var hash: String
    var nonce: String
    var issuedTs: Date
    var expiresTs: Date
    var createdBy: UUID?
    var required: Int
    var approvals: [CleanupOrderApproval]
    var report: CleanupReport?
    var order: SignedCleanupOrder?

    enum CodingKeys: String, CodingKey {
        case id, state, reason, items, hash, nonce, required, approvals, report, order
        case nodeID = "node_id"
        case planID = "plan_id"
        case totalBytes = "total_bytes"
        case issuedTs = "issued_ts"
        case expiresTs = "expires_ts"
        case createdBy = "created_by"
    }

    init(id: UUID = UUID(), nodeID: UUID, planID: UUID, state: CleanupOrderState, reason: String? = nil,
         items: [CleanupPlanItem], totalBytes: Int64? = nil, hash: String = "", nonce: String = "",
         issuedTs: Date, expiresTs: Date? = nil, createdBy: UUID? = nil, required: Int = 1,
         approvals: [CleanupOrderApproval] = [], report: CleanupReport? = nil, order: SignedCleanupOrder? = nil) {
        self.id = id
        self.nodeID = nodeID
        self.planID = planID
        self.state = state
        self.reason = reason
        self.items = items
        self.totalBytes = totalBytes ?? items.reduce(0) { $0 + $1.bytes }
        self.hash = hash
        self.nonce = nonce
        self.issuedTs = issuedTs
        self.expiresTs = expiresTs ?? issuedTs.addingTimeInterval(15 * 60)
        self.createdBy = createdBy
        self.required = required
        self.approvals = approvals
        self.report = report
        self.order = order
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        nodeID = try c.decode(UUID.self, forKey: .nodeID)
        planID = try c.decode(UUID.self, forKey: .planID)
        state = try c.decode(CleanupOrderState.self, forKey: .state)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        items = try c.decodeIfPresent([CleanupPlanItem].self, forKey: .items) ?? []
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes) ?? 0
        hash = try c.decodeIfPresent(String.self, forKey: .hash) ?? ""
        nonce = try c.decodeIfPresent(String.self, forKey: .nonce) ?? ""
        issuedTs = try c.decode(Date.self, forKey: .issuedTs)
        expiresTs = try c.decode(Date.self, forKey: .expiresTs)
        createdBy = try c.decodeIfPresent(UUID.self, forKey: .createdBy)
        required = try c.decodeIfPresent(Int.self, forKey: .required) ?? 1
        approvals = try c.decodeIfPresent([CleanupOrderApproval].self, forKey: .approvals) ?? []
        report = try c.decodeIfPresent(CleanupReport.self, forKey: .report)
        order = try c.decodeIfPresent(SignedCleanupOrder.self, forKey: .order)
    }

    /// One sentence about the state, for the plan sheet.
    func statusText(now: Date) -> String {
        switch state {
        case .awaitingSignature:
            return "Waits for a passkey signature. The order expires \(CleanupPlanText.left(expiresTs, now: now))."
        case .approved:
            let by = approvals.map(\.name).filter { !$0.isEmpty }
            let who = by.isEmpty ? "" : " by \(by.joined(separator: ", "))"
            return "Approved\(who). Waits for the host."
        case .done:
            let freed = report?.freedBytes ?? 0
            return "Done. The host freed \(DiskSize.text(freed)) of \(DiskSize.text(totalBytes))."
        case .refused:
            return "The host refused the order: \(report?.refusalText ?? reason ?? "no reason"). Nothing is deleted."
        case .expired:
            let why = reason.flatMap { $0.isEmpty ? nil : $0 } ?? "no one signed it in 15 min"
            return "Expired: \(why)."
        case .unknown:
            return "The order has a state that this app does not know."
        }
    }

    /// "3 deleted · 1 skipped" for a done order. Empty when there is no report.
    var resultCounts: String {
        guard let items = report?.items, !items.isEmpty else { return "" }
        let order = [CleanupItemResult.deleted, CleanupItemResult.skipped, CleanupItemResult.failed]
        return order.compactMap { s in
            let n = items.filter { $0.state == s }.count
            return n > 0 ? "\(n) \(s)" : nil
        }.joined(separator: " · ")
    }
}

/// The policy of the sampler (sampler `schema.CleanupPolicyReport`).
struct CleanupPolicyReport: Codable, Sendable, Equatable {
    struct Approver: Codable, Sendable, Equatable {
        var name: String
        var fingerprint: String
    }

    var v: Int
    var enabled: Bool
    var os: String
    var runsAsRoot: Bool
    var error: String?
    var allow: [String]
    var actions: [String]
    var maxBytesPerOrder: Int64
    var minApprovers: Int
    var approvers: [Approver]
    /// The host accepts stops from the web. An older sampler never does.
    var stopEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case v, enabled, os, error, allow, actions, approvers
        case stopEnabled = "stop_enabled"
        case runsAsRoot = "runs_as_root"
        case maxBytesPerOrder = "max_bytes_per_order"
        case minApprovers = "min_approvers"
    }

    init(v: Int = 1, enabled: Bool, os: String = "darwin", runsAsRoot: Bool = false, error: String? = nil,
         allow: [String] = [], actions: [String] = [], maxBytesPerOrder: Int64 = 0, minApprovers: Int = 1,
         approvers: [Approver] = [], stopEnabled: Bool = false) {
        self.v = v
        self.enabled = enabled
        self.os = os
        self.runsAsRoot = runsAsRoot
        self.error = error
        self.allow = allow
        self.actions = actions
        self.maxBytesPerOrder = maxBytesPerOrder
        self.minApprovers = minApprovers
        self.approvers = approvers
        self.stopEnabled = stopEnabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 0
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        os = try c.decodeIfPresent(String.self, forKey: .os) ?? ""
        runsAsRoot = try c.decodeIfPresent(Bool.self, forKey: .runsAsRoot) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error)
        allow = try c.decodeIfPresent([String].self, forKey: .allow) ?? []
        actions = try c.decodeIfPresent([String].self, forKey: .actions) ?? []
        maxBytesPerOrder = try c.decodeIfPresent(Int64.self, forKey: .maxBytesPerOrder) ?? 0
        minApprovers = try c.decodeIfPresent(Int.self, forKey: .minApprovers) ?? 1
        approvers = try c.decodeIfPresent([Approver].self, forKey: .approvers) ?? []
        stopEnabled = try c.decodeIfPresent(Bool.self, forKey: .stopEnabled) ?? false
    }
}

/// The reply of `GET /v1/nodes/{id}/cleanup-policy`.
struct CleanupPolicy: Codable, Sendable, Equatable {
    /// False when the sampler of the node sent no policy.
    var reported: Bool
    /// The node switch "Allow cleanup" of the server.
    var allowCleanup: Bool
    var policy: CleanupPolicyReport?
    var updatedTs: Date?

    enum CodingKeys: String, CodingKey {
        case reported, policy
        case allowCleanup = "allow_cleanup"
        case updatedTs = "updated_ts"
    }

    /// What stops an order on this host. Nil: nothing.
    var block: CleanupPolicyBlock? {
        var reason: String?
        var canSetUp = true
        if !reported || policy == nil {
            reason = "the host sent no cleanup policy"
        } else if let p = policy {
            if let e = p.error, !e.isEmpty {
                reason = "the host file of cleanup is bad (\(e))"
            } else if p.runsAsRoot {
                reason = "the sampler runs as root, and cleanup does not run as root"
                canSetUp = false
            } else if !p.enabled {
                reason = "cleanup is off in the host file"
            } else if p.approvers.isEmpty {
                reason = "the host trusts no approver key"
            }
        }
        if reason == nil && allowCleanup { return nil }
        return CleanupPolicyBlock(hostReason: reason, canSetUp: canSetUp, needsAdmin: !allowCleanup)
    }
}

/// Why the host cannot run an order now, and what to do.
struct CleanupPolicyBlock: Equatable, Sendable {
    /// The problem on the host. Nil: the host is ready.
    var hostReason: String?
    /// The setup of the app can repair it.
    var canSetUp = true
    /// An admin must turn on "Allow cleanup" for the host in the web settings.
    var needsAdmin: Bool

    var headline: String {
        "Cleanup is off for this host" + (hostReason.map { ": \($0)." } ?? ".")
    }

    static let adminText = "An admin must turn on \u{201C}Allow cleanup\u{201D} for the host in the web settings."
}
