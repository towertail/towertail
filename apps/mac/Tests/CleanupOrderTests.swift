import XCTest
@testable import Towertail

/// Signed cleanup orders as the app shows them (docs/wire.md §3.6, §4).
/// The app reads orders. It does not make or sign them.
@MainActor
final class CleanupOrderTests: XCTestCase {
    static let nodeID = "6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4"
    static let planID = "0b8f6a52-2d55-4b1e-9b0e-2c6f3f0a7d11"

    static let doneJSON = #"""
    {"id":"9a4c1e70-3b2d-4f8e-a1c6-5d7e8f9a0b1c","node_id":"6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4",
     "plan_id":"0b8f6a52-2d55-4b1e-9b0e-2c6f3f0a7d11","state":"done",
     "items":[{"id":"xcode-derived-data/1","rec_id":"xcode-derived-data","label":"Xcode DerivedData","group":"safe",
       "action":"delete_tree","path":"/Users/dev/Library/Developer/Xcode/DerivedData","bytes":3000000000,
       "fp":{"dev":16777230,"ino":1001,"kind":"dir","size":0,"mtime":1790000000}},
      {"id":"go-build-cache/1","rec_id":"go-build-cache","label":"Go build cache","group":"safe",
       "action":"delete_tree","path":"/Users/dev/Library/Caches/go-build","bytes":1000000000,
       "fp":{"dev":16777230,"ino":1002,"kind":"dir","size":0,"mtime":1790000000}}],
     "total_bytes":4000000000,"hash":"7c1e2a90d4b3f6e1a8c5b2d9e0f7a6c3b4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9",
     "nonce":"q1w2e3r4t5y6u7i8o9p0aa","issued_ts":"2026-12-11T09:28:00.25Z","expires_ts":"2026-12-11T09:43:00.25Z",
     "created_by":"5d1f0c4e-8f0b-4a8e-9a4e-0f1c2d3e4f50","required":1,
     "approvals":[{"user_id":"5d1f0c4e-8f0b-4a8e-9a4e-0f1c2d3e4f50","name":"fritz MacBook",
       "fingerprint":"SHA256:Qm4xZ0a9sKe","ts":"2026-12-11T09:29:10Z"}],
     "report":{"v":1,"order_id":"9a4c1e70-3b2d-4f8e-a1c6-5d7e8f9a0b1c","state":"done","approvers":["SHA256:Qm4xZ0a9sKe"],
       "items":[{"id":"xcode-derived-data/1","state":"deleted","freed_bytes":2900000000},
                {"id":"go-build-cache/1","state":"skipped","freed_bytes":0,"reason":"the folder changed since the scan"}],
       "freed_bytes":2900000000,"started_ts":"2026-12-11T09:30:00Z","duration_ms":4200},
     "order":{"v":1,"id":"9a4c1e70-3b2d-4f8e-a1c6-5d7e8f9a0b1c","plan_id":"0b8f6a52-2d55-4b1e-9b0e-2c6f3f0a7d11",
       "node_id":"6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4","machine_id":"m-1","issued_ts":1797000480,"expires_ts":1797001380,
       "nonce":"q1w2e3r4t5y6u7i8o9p0aa","plan_digest":"2878ed0ce58ea99879e97424d0201eaf7ec506bf1a55d3c92c2541dc1389d787",
       "items":[{"id":"xcode-derived-data/1","action":"delete_tree","path":"/Users/dev/Library/Developer/Xcode/DerivedData",
         "bytes":3000000000,"fp":{"dev":16777230,"ino":1001,"kind":"dir","size":0,"mtime":1790000000}}]}}
    """#

    private func decode(_ json: String) throws -> CleanupOrder {
        try SampleCodec.decoder().decode(CleanupOrder.self, from: Data(json.utf8))
    }

    // MARK: Decoding

    func testDoneOrderDecodes() throws {
        let o = try decode(Self.doneJSON)
        XCTAssertEqual(o.state, .done)
        XCTAssertEqual(o.planID, UUID(uuidString: Self.planID))
        XCTAssertEqual(o.items.count, 2)
        XCTAssertEqual(o.totalBytes, 4_000_000_000)
        XCTAssertEqual(o.expiresTs.timeIntervalSince(o.issuedTs), 15 * 60, accuracy: 0.001)
        XCTAssertEqual(o.approvals.first?.name, "fritz MacBook")
        XCTAssertEqual(o.report?.freedBytes, 2_900_000_000)
        XCTAssertEqual(o.report?.result(for: "go-build-cache/1")?.state, CleanupItemResult.skipped)
        XCTAssertEqual(o.order?.issuedTs, 1_797_000_480)
        XCTAssertEqual(o.order?.items.first?.fp.ino, 1001)
        XCTAssertEqual(o.order?.items.first?.label, "", "a signed item has no label")
        XCTAssertEqual(o.resultCounts, "1 deleted · 1 skipped")
        XCTAssertEqual(o.statusText(now: o.issuedTs), "Done. The host freed \(DiskSize.text(2_900_000_000)) of \(DiskSize.text(4_000_000_000)).")
    }

    func testGoNullListsAndUnknownStateDecode() throws {
        let json = #"""
        {"id":"9a4c1e70-3b2d-4f8e-a1c6-5d7e8f9a0b1c","node_id":"6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4",
         "plan_id":"0b8f6a52-2d55-4b1e-9b0e-2c6f3f0a7d11","state":"queued","items":null,"total_bytes":0,"hash":"",
         "nonce":"","issued_ts":"2026-12-11T09:28:00Z","expires_ts":"2026-12-11T09:43:00Z",
         "created_by":"5d1f0c4e-8f0b-4a8e-9a4e-0f1c2d3e4f50","required":1,"approvals":null,
         "order":{"v":1,"id":"x","plan_id":"y","node_id":"z","machine_id":"m","issued_ts":1,"expires_ts":2,
           "nonce":"n","plan_digest":"d","items":[]}}
        """#
        let o = try decode(json)
        XCTAssertEqual(o.state, .unknown)
        XCTAssertEqual(o.items, [])
        XCTAssertEqual(o.approvals, [])
        XCTAssertNil(o.report)
    }

    func testStreamFrameDecodes() throws {
        let frame = #"{"type":"cleanup_order_updated","nodeId":"\#(Self.nodeID)","order":\#(Self.doneJSON)}"#
        guard case .cleanupOrder(let o) = StreamMessage.decode(frame) else { return XCTFail("not a cleanup order") }
        XCTAssertEqual(o.state, .done)
        XCTAssertEqual(o.nodeID, UUID(uuidString: Self.nodeID))
        guard case .other = StreamMessage.decode(#"{"type":"cleanup_order_updated","order":{}}"#) else {
            return XCTFail("a bad order is other")
        }
    }

    func testRefusalAndExpiryTexts() throws {
        var o = try decode(Self.doneJSON)
        o.state = .refused
        o.report = CleanupReport(orderID: "x", state: "refused", code: "unknown_key")
        XCTAssertEqual(o.statusText(now: o.issuedTs),
                       "The host refused the order: the host does not trust the key. Nothing is deleted.")
        o.report?.reason = "the order is not for this host"
        XCTAssertTrue(o.statusText(now: o.issuedTs).contains("the order is not for this host"), "the reason of the host wins")
        o.state = .expired
        o.reason = nil
        XCTAssertEqual(o.statusText(now: o.issuedTs), "Expired: no one signed it in 15 min.")
        o.reason = "the host did not answer"
        XCTAssertEqual(o.statusText(now: o.issuedTs), "Expired: the host did not answer.")
        o.state = .awaitingSignature
        XCTAssertEqual(o.statusText(now: o.issuedTs.addingTimeInterval(180)),
                       "Waits for a passkey signature. The order expires in 12 min.")
        o.state = .approved
        XCTAssertEqual(o.statusText(now: o.issuedTs), "Approved by fritz MacBook. Waits for the host.")
    }

    // MARK: Policy

    func testPolicyDecodes() throws {
        let json = #"""
        {"reported":true,"allow_cleanup":true,"updated_ts":"2026-12-11T09:00:00Z",
         "policy":{"v":1,"enabled":true,"os":"darwin","runs_as_root":false,"allow":["/Users/dev/Library/Caches"],
           "actions":["delete_tree"],"max_bytes_per_order":100000000000,"min_approvers":1,
           "approvers":[{"name":"fritz MacBook","fingerprint":"SHA256:Qm4x"}]}}
        """#
        let p = try SampleCodec.decoder().decode(CleanupPolicy.self, from: Data(json.utf8))
        XCTAssertTrue(p.allowCleanup)
        XCTAssertEqual(p.policy?.approvers.first?.fingerprint, "SHA256:Qm4x")
        XCTAssertNil(p.block)

        let none = try SampleCodec.decoder().decode(CleanupPolicy.self, from: Data(#"{"reported":false,"allow_cleanup":false}"#.utf8))
        XCTAssertEqual(none.block, CleanupPolicyBlock(hostReason: "the host sent no cleanup policy",
                                                      command: CleanupPolicy.initCommand, needsAdmin: true))
    }

    func testPolicyBlocks() {
        func block(_ report: CleanupPolicyReport, allow: Bool = true) -> CleanupPolicyBlock? {
            CleanupPolicy(reported: true, allowCleanup: allow, policy: report).block
        }
        let fp = [CleanupPolicyReport.Approver(name: "mac", fingerprint: "SHA256:x")]
        XCTAssertEqual(block(.init(enabled: false, approvers: fp))?.command, CleanupPolicy.initCommand)
        XCTAssertEqual(block(.init(enabled: false, approvers: fp))?.hostReason, "cleanup is off in the host file")
        XCTAssertEqual(block(.init(enabled: true, error: "mode 0644", approvers: fp))?.command, CleanupPolicy.initCommand)
        let root = block(.init(enabled: true, runsAsRoot: true, approvers: fp))
        XCTAssertNotNil(root?.hostReason)
        XCTAssertNil(root?.command, "no command helps a sampler that runs as root")
        XCTAssertEqual(block(.init(enabled: true))?.command, CleanupPolicy.trustCommand)
        let admin = block(.init(enabled: true, approvers: fp), allow: false)
        XCTAssertEqual(admin, CleanupPolicyBlock(hostReason: nil, command: nil, needsAdmin: true))
        XCTAssertEqual(admin?.headline, "Cleanup is off for this host.")
        XCTAssertNil(block(.init(enabled: true, approvers: fp)))
    }

    // MARK: Model

    private func model(_ api: FakeCleanupPlanAPI, feed: CleanupPlanFeed? = nil,
                       web: URL? = URL(string: "https://app.towertail.com")) -> CleanupPlansModel {
        CleanupPlansModel(nodeID: FakeCleanupPlanAPI.nodeID, api: api, feed: feed, webURL: web)
    }

    func testApproveOpensTheWebPage() async throws {
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let m = model(FakeCleanupPlanAPI(plans: [pending]))
        await m.load()
        XCTAssertNotNil(m.policy)
        let id = try XCTUnwrap(pending.id).uuidString.lowercased()
        XCTAssertEqual(m.approveURL(pending)?.absoluteString,
                       "https://app.towertail.com/hosts/\(FakeCleanupPlanAPI.nodeID.uuidString.lowercased())/cleanup/\(id)?approve=1")
        XCTAssertTrue(m.canApprove(pending))
        XCTAssertFalse(m.canApprove(FakeCleanupPlanAPI.samplePlan(state: .done)))
        XCTAssertFalse(m.canApprove(FakeCleanupPlanAPI.samplePlan()), "a draft has no page")

        let sub = model(FakeCleanupPlanAPI(plans: [pending]), web: URL(string: "https://example.com/towertail/"))
        XCTAssertEqual(sub.approveURL(pending)?.path,
                       "/towertail/hosts/\(FakeCleanupPlanAPI.nodeID.uuidString.lowercased())/cleanup/\(id)")
    }

    func testNoApproveWithoutSignedOrders() async {
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let api = FakeCleanupPlanAPI(plans: [pending])
        api.policy = nil
        let m = model(api)
        await m.load()
        XCTAssertTrue(m.available, "a server with no signed orders keeps the plan list")
        XCTAssertNil(m.policy)
        XCTAssertFalse(m.canApprove(pending))
        XCTAssertFalse(model(api, web: nil).canApprove(pending))
    }

    func testNoApproveWhileTheHostRuns() async throws {
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let m = model(FakeCleanupPlanAPI(plans: [pending]))
        await m.load()
        m.apply(FakeCleanupPlanAPI.sampleOrder(pending, state: .awaitingSignature))
        XCTAssertTrue(m.canApprove(pending), "an unsigned order can be signed in the web")
        m.apply(FakeCleanupPlanAPI.sampleOrder(pending, state: .approved))
        XCTAssertFalse(m.canApprove(pending))
        m.apply(FakeCleanupPlanAPI.sampleOrder(pending, state: .refused))
        XCTAssertTrue(m.canApprove(pending), "after a refusal the plan can get a new order")
    }

    func testRefreshLoadsTheOrderOfThePlan() async throws {
        var ordered = FakeCleanupPlanAPI.samplePlan(state: .ordered)
        let done = FakeCleanupPlanAPI.sampleOrder(ordered, state: .done)
        ordered.orderID = done.id
        let api = FakeCleanupPlanAPI(plans: [ordered])
        api.orders = [done]
        let m = model(api)
        await m.load()
        m.show(ordered)
        await m.refresh(for: ordered)
        XCTAssertEqual(api.orderCalls, [done.id])
        XCTAssertEqual(m.order(for: ordered), done)
        XCTAssertEqual(CleanupPlanText.when(ordered, order: done, now: Date()), "freed \(DiskSize.text(done.report!.freedBytes))")
    }

    func testOlderOrderDoesNotReplaceANewer() throws {
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let m = model(FakeCleanupPlanAPI(plans: [pending]))
        let now = Date()
        let new = FakeCleanupPlanAPI.sampleOrder(pending, state: .awaitingSignature, now: now)
        let old = FakeCleanupPlanAPI.sampleOrder(pending, state: .expired, now: now.addingTimeInterval(-3_600))
        m.apply(new)
        m.apply(old)
        XCTAssertEqual(m.order(for: pending)?.id, new.id)
        var other = new
        other.nodeID = UUID()
        other.id = UUID()
        m.apply(other)
        XCTAssertEqual(m.order(for: pending)?.id, new.id, "an order of a different node is ignored")
    }

    func testOrderFrameUpdatesTheSheet() async throws {
        let feed = CleanupPlanFeed()
        let pending = FakeCleanupPlanAPI.samplePlan(state: .pending)
        let m = model(FakeCleanupPlanAPI(plans: [pending]), feed: feed)
        await m.load()
        m.show(pending)
        let watch = Task { await m.watch() }
        defer { watch.cancel() }
        var order = FakeCleanupPlanAPI.sampleOrder(pending, state: .approved)
        try await waitFor {
            feed.publish(order)
            return m.order(for: pending)?.state == .approved
        }
        order.state = .done
        feed.publish(order)
        try await waitFor { m.order(for: pending)?.state == .done }
        var plan = pending
        plan.state = .done
        feed.publish(plan)
        try await waitFor { m.review?.plan.state == .done }
    }
}
