import XCTest
@testable import Towertail

@MainActor
final class CleanupPlansModelTests: XCTestCase {
    private func model(_ api: FakeCleanupPlanAPI, feed: CleanupPlanFeed? = nil) -> CleanupPlansModel {
        CleanupPlansModel(nodeID: FakeCleanupPlanAPI.nodeID, api: api, feed: feed)
    }

    func testLoadListsPlans() async {
        let api = FakeCleanupPlanAPI(plans: [FakeCleanupPlanAPI.samplePlan(state: .pending),
                                             FakeCleanupPlanAPI.samplePlan(state: .dismissed)])
        let m = model(api)
        await m.load()
        XCTAssertTrue(m.loaded)
        XCTAssertTrue(m.available)
        XCTAssertEqual(m.plans.count, 2)
        XCTAssertEqual(m.pending.count, 1)
    }

    func testFreeOrgShowsPlanLimit() async {
        let api = FakeCleanupPlanAPI()
        api.listError = CleanupPlanError.planLimit
        let m = model(api)
        await m.load()
        XCTAssertTrue(m.planLimit)
        XCTAssertTrue(m.available)
        XCTAssertTrue(m.plans.isEmpty)
    }

    func testServerWithoutPlansHidesTheList() async {
        let api = FakeCleanupPlanAPI()
        api.listError = CleanupPlanError.unavailable
        let m = model(api)
        await m.load()
        XCTAssertFalse(m.available)
    }

    func testDraftChoosesSafeItemsOnly() async throws {
        let api = FakeCleanupPlanAPI(draft: FakeCleanupPlanAPI.samplePlan())
        let m = model(api)
        await m.newDraft()
        XCTAssertEqual(api.draftCalls.count, 1)
        XCTAssertNil(api.draftCalls[0].jobID, "the newest full scan")
        XCTAssertTrue(api.draftCalls[0].review, "review items are in the draft, not chosen")
        let r = try XCTUnwrap(m.review)
        XCTAssertTrue(r.isDraft)
        XCTAssertTrue(r.digestMatches)
        XCTAssertEqual(Set(r.selectedItems.map(\.id)), ["xcode-derived-data/1", "go-build-cache/1", "npm-cache/1"])
        XCTAssertEqual(r.totalBytes, Int64(24.1e9) + Int64(6.3e9) + Int64(1.4e9))
        XCTAssertEqual(r.blockedCount, 1)
    }

    func testToggleChangesTheTotalAndBlockedStaysOff() async throws {
        let api = FakeCleanupPlanAPI(draft: FakeCleanupPlanAPI.samplePlan())
        let m = model(api)
        await m.newDraft()
        let before = try XCTUnwrap(m.review).totalBytes
        m.toggle("npm-cache/1")
        XCTAssertEqual(m.review?.totalBytes, before - Int64(1.4e9))
        m.toggle("docker-images/1")
        XCTAssertEqual(m.review?.totalBytes, before - Int64(1.4e9) + Int64(21.7e9))
        m.toggle("ollama-models/1")
        XCTAssertFalse(m.review?.selectedItems.contains { $0.id == "ollama-models/1" } ?? true)
    }

    func testAskForApprovalSendsTheItemsAndTheLocalDigest() async throws {
        let api = FakeCleanupPlanAPI(draft: FakeCleanupPlanAPI.samplePlan())
        let m = model(api)
        await m.newDraft()
        m.toggle("npm-cache/1")
        let chosen = try XCTUnwrap(m.review).selectedItems
        await m.requestApproval()
        XCTAssertNil(m.error)
        XCTAssertEqual(api.requests.count, 1)
        XCTAssertEqual(api.requests[0].itemIDs, ["go-build-cache/1", "xcode-derived-data/1"])
        XCTAssertEqual(api.requests[0].jobID, FakeCleanupPlanAPI.jobID)
        XCTAssertEqual(api.requests[0].digest, CleanupDigest.plan(nodeID: FakeCleanupPlanAPI.nodeID,
                                                                 jobID: FakeCleanupPlanAPI.jobID, items: chosen))
        XCTAssertEqual(m.review?.plan.state, .pending, "the sheet shows the stored plan")
        XCTAssertEqual(m.plans.first?.state, .pending)
        XCTAssertNotNil(m.requested)

        // The same items again give the same plan.
        await m.newDraft()
        m.toggle("npm-cache/1")
        await m.requestApproval()
        XCTAssertEqual(m.plans.count, 1)
        XCTAssertEqual(m.requested, "The same plan waits for approval already.")
    }

    func testDigestMismatchShowsNoButtonAndSendsNothing() async throws {
        var draft = FakeCleanupPlanAPI.samplePlan()
        draft.digest = String(repeating: "0", count: 64)
        let api = FakeCleanupPlanAPI(draft: draft)
        let m = model(api)
        await m.newDraft()
        let r = try XCTUnwrap(m.review)
        XCTAssertFalse(r.digestMatches)
        XCTAssertFalse(r.canRequest)
        await m.requestApproval()
        XCTAssertTrue(api.requests.isEmpty)
    }

    func testNoItemsChosenCannotRequest() async throws {
        let api = FakeCleanupPlanAPI(draft: FakeCleanupPlanAPI.samplePlan())
        let m = model(api)
        await m.newDraft()
        for id in try XCTUnwrap(m.review).selectedItems.map(\.id) { m.toggle(id) }
        XCTAssertEqual(m.review?.canRequest, false)
    }

    func testDraftErrorShowsText() async {
        let api = FakeCleanupPlanAPI()
        api.draftError = CleanupPlanError.noScan
        let m = model(api)
        await m.newDraft()
        XCTAssertNil(m.review)
        XCTAssertEqual(m.error, CleanupPlanError.noScan.errorDescription)
    }

    func testStoredPlanIsReadOnly() throws {
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let m = model(FakeCleanupPlanAPI(plans: [pending]))
        m.show(pending)
        let r = try XCTUnwrap(m.review)
        XCTAssertFalse(r.isDraft)
        XCTAssertFalse(r.canRequest)
        let item = r.plan.items[0]
        XCTAssertFalse(r.canToggle(item))
        m.toggle(item.id)
        XCTAssertEqual(m.review, r)
        XCTAssertEqual(r.selectedItems.count, 5, "a stored plan shows all items that are not blocked")
    }

    func testDismiss() async throws {
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let api = FakeCleanupPlanAPI(plans: [pending])
        let m = model(api)
        await m.load()
        m.show(pending)
        await m.dismiss(pending)
        XCTAssertEqual(api.dismissed, [try XCTUnwrap(pending.id)])
        XCTAssertEqual(m.plans.first?.state, .dismissed)
        XCTAssertEqual(m.review?.plan.state, .dismissed)
        await m.dismiss(try XCTUnwrap(m.plans.first))
        XCTAssertEqual(m.error, CleanupPlanError.notPending.errorDescription)
    }

    func testStreamFrameUpdatesTheList() async throws {
        let feed = CleanupPlanFeed()
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let m = model(FakeCleanupPlanAPI(plans: [pending]), feed: feed)
        await m.load()
        m.show(pending)
        let watch = Task { await m.watch() }
        defer { watch.cancel() }
        var expired = pending
        expired.state = .expired
        var fresh = FakeCleanupPlanAPI.samplePlan(state: .pending)
        fresh.source = "ai"
        var otherNode = FakeCleanupPlanAPI.samplePlan(state: .pending)
        otherNode.nodeID = UUID()
        try await waitFor {
            feed.publish(expired)
            return m.plans.first?.state == .expired
        }
        feed.publish(otherNode)
        feed.publish(fresh)
        try await waitFor { m.plans.count == 2 }
        XCTAssertEqual(m.plans.first?.source, "ai", "a new plan goes first")
        XCTAssertEqual(m.review?.plan.state, .expired, "the open sheet follows the frame")
    }
}
