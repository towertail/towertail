import Foundation
@testable import Towertail

/// A scripted cleanup plan server. It builds the plan of a request from
/// the draft and the item ids, as the real one does.
@MainActor
final class FakeCleanupPlanAPI: CleanupPlanAPI {
    var plans: [CleanupPlan]
    var draft: CleanupPlan?
    var listError: Error?
    var draftError: Error?
    var requestError: Error?
    var now = Date()
    private(set) var draftCalls: [(jobID: UUID?, itemIDs: [String]?, review: Bool)] = []
    private(set) var requests: [(jobID: UUID, itemIDs: [String], digest: String)] = []
    private(set) var dismissed: [UUID] = []

    init(plans: [CleanupPlan] = [], draft: CleanupPlan? = nil) {
        self.plans = plans
        self.draft = draft
    }

    func cleanupPlans(nodeID: UUID) async throws -> [CleanupPlan] {
        if let listError { throw listError }
        return plans
    }

    func cleanupPlan(id: UUID) async throws -> CleanupPlan {
        guard let p = plans.first(where: { $0.id == id }) else { throw CleanupPlanError.server("not found") }
        return p
    }

    func cleanupDraft(nodeID: UUID, jobID: UUID?, itemIDs: [String]?, review: Bool) async throws -> CleanupPlan {
        draftCalls.append((jobID, itemIDs, review))
        if let draftError { throw draftError }
        guard let draft else { throw CleanupPlanError.noScan }
        return draft
    }

    func requestCleanupPlan(nodeID: UUID, jobID: UUID, itemIDs: [String], digest: String) async throws -> CleanupPlanReply {
        requests.append((jobID, itemIDs, digest))
        if let requestError { throw requestError }
        guard var p = draft else { throw CleanupPlanError.noScan }
        p.items = p.items.filter { itemIDs.contains($0.id) }
        p.digest = CleanupDigest.plan(nodeID: p.nodeID, jobID: p.jobID, items: p.items)
        guard p.digest == digest else { throw CleanupPlanError.changed }
        if let same = plans.first(where: { $0.state == .pending && $0.digest == digest }) {
            return CleanupPlanReply(plan: same, same: true)
        }
        p.id = UUID()
        p.state = .pending
        p.source = "user"
        p.client = "mac"
        p.totalBytes = p.items.reduce(0) { $0 + $1.bytes }
        p.createdTs = now
        p.expiresTs = now.addingTimeInterval(7 * 86_400)
        p.updatedTs = now
        plans.insert(p, at: 0)
        return CleanupPlanReply(plan: p, same: false)
    }

    func dismissCleanupPlan(id: UUID) async throws -> CleanupPlan {
        guard let i = plans.firstIndex(where: { $0.id == id }) else { throw CleanupPlanError.server("not found") }
        guard plans[i].state == .pending else { throw CleanupPlanError.notPending }
        dismissed.append(id)
        plans[i].state = .dismissed
        plans[i].updatedTs = now
        return plans[i]
    }

    // MARK: Sample data (the design artifact "Approved disk cleanup")

    nonisolated static let nodeID = UUID(uuidString: "6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4")!
    nonisolated static let jobID = UUID(uuidString: "b2e4d6f8-1a3c-4e5f-8a9b-0c1d2e3f4a5b")!

    nonisolated static func item(_ id: String, _ label: String, group: String, action: String = "delete_tree",
                     path: String, glob: String? = nil, gb: Double, kind: String? = nil,
                     params: [String: Int64]? = nil, blocked: String? = nil) -> CleanupPlanItem {
        CleanupPlanItem(
            id: id, recID: String(id.split(separator: "/").first ?? ""), label: label, group: group, kind: kind,
            regen: "yes", action: action, path: path, glob: glob, bytes: Int64(gb * 1e9),
            fp: CleanupFingerprint(dev: 16_777_230, ino: id.utf8.reduce(1_000) { $0 &* 31 &+ UInt64($1) } % 100_000, kind: "dir", size: 0,
                                   mtime: 1_790_000_000),
            params: params, blocked: blocked)
    }

    nonisolated static func sampleItems() -> [CleanupPlanItem] {
        [
            item("xcode-derived-data/1", "Xcode DerivedData", group: "safe",
                 path: "/Users/dev/Library/Developer/Xcode/DerivedData", gb: 24.1, kind: "build_output"),
            item("docker-images/1", "Docker images unused 7 days", group: "review", action: "docker_prune_images",
                 path: "/Users/dev/Library/Containers/com.docker.docker/Data/vms/0/data", gb: 21.7, kind: "images",
                 params: ["until_hours": 168]),
            item("go-build-cache/1", "Go build cache", group: "safe",
                 path: "/Users/dev/Library/Caches/go-build", gb: 6.3, kind: "cache"),
            item("npm-cache/1", "npm cache", group: "safe", path: "/Users/dev/.npm/_cacache", gb: 1.4, kind: "cache"),
            item("installers/1", "Installers in Downloads", group: "review", action: "delete_glob",
                 path: "/Users/dev/Downloads", glob: "*.dmg", gb: 3.1, kind: "installer"),
            item("ollama-models/1", "Ollama models", group: "review", path: "/Users/dev/.ollama/models", gb: 41.2,
                 kind: "models", blocked: "not in an allowed folder on this host"),
        ]
    }

    nonisolated static func samplePlan(state: CleanupPlanState = .draft, items: [CleanupPlanItem] = sampleItems(),
                           now: Date = Date()) -> CleanupPlan {
        var p = CleanupPlan(
            nodeID: nodeID, jobID: jobID, state: state,
            digest: CleanupDigest.plan(nodeID: nodeID, jobID: jobID, items: items),
            totalBytes: items.reduce(0) { $0 + $1.bytes }, items: items,
            skipped: [CleanupPlanSkip(recID: "apt-archives", label: "Homebrew downloads", path: "~/Library/Caches/Homebrew",
                                      bytes: 900_000_000, reason: CleanupPlanSkip.elevated)],
            scanFinishedTs: now.addingTimeInterval(-3_000))
        if state != .draft {
            p.id = UUID()
            p.source = "user"
            p.createdTs = now.addingTimeInterval(-2 * 3_600)
            p.expiresTs = p.createdTs?.addingTimeInterval(7 * 86_400)
            p.updatedTs = p.createdTs
        }
        return p
    }
}
