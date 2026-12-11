import XCTest
@testable import Towertail

/// The cleanup plan JSON of the server (docs/wire.md §3.5, §4).
@MainActor
final class CleanupPlanDecodingTests: XCTestCase {
    static let pendingJSON = #"""
    {"id":"0b8f6a52-2d55-4b1e-9b0e-2c6f3f0a7d11","node_id":"6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4",
     "job_id":"b2e4d6f8-1a3c-4e5f-8a9b-0c1d2e3f4a5b","state":"pending","source":"ai",
     "requested_by":"5d1f0c4e-8f0b-4a8e-9a4e-0f1c2d3e4f50","client":"api","note":"disk is 92% full",
     "digest":"2878ed0ce58ea99879e97424d0201eaf7ec506bf1a55d3c92c2541dc1389d787","total_bytes":3000000000,
     "items":[{"id":"xcode-derived-data/1","rec_id":"xcode-derived-data","label":"Xcode DerivedData","group":"safe",
       "kind":"build_output","regen":"yes","action":"delete_tree",
       "path":"/Users/dev/Library/Developer/Xcode/DerivedData","bytes":3000000000,
       "fp":{"dev":16777230,"ino":1001,"kind":"dir","size":0,"mtime":1790000000}}],
     "skipped":[{"rec_id":"apt-archives","label":"apt archives","path":"/var/cache/apt/archives","bytes":500000000,"reason":"elevated"}],
     "scan_finished_ts":"2026-12-11T09:12:03.123456789Z","created_ts":"2026-12-11T09:20:00.5Z",
     "expires_ts":"2026-12-18T09:20:00.5Z","updated_ts":"2026-12-11T09:20:00.5Z"}
    """#

    func testPendingPlanDecodes() throws {
        let p = try SampleCodec.decoder().decode(CleanupPlan.self, from: Data(Self.pendingJSON.utf8))
        XCTAssertEqual(p.state, .pending)
        XCTAssertEqual(p.source, "ai")
        XCTAssertEqual(p.sourceText, "the AI")
        XCTAssertNotNil(p.id)
        XCTAssertEqual(p.items.count, 1)
        XCTAssertEqual(p.items[0].recID, "xcode-derived-data")
        XCTAssertEqual(p.items[0].group, "safe")
        XCTAssertEqual(p.items[0].fp.ino, 1001)
        XCTAssertNil(p.items[0].blocked)
        XCTAssertEqual(p.skipped.first?.reason, CleanupPlanSkip.elevated)
        XCTAssertEqual(p.totalBytes, 3_000_000_000)
        let created = try XCTUnwrap(p.createdTs)
        XCTAssertEqual(try XCTUnwrap(p.expiresTs).timeIntervalSince(created), 7 * 86_400, accuracy: 0.001)
        // The digest of the server is the digest of the sampler vector "one folder".
        XCTAssertEqual(CleanupDigest.plan(nodeID: p.nodeID, jobID: p.jobID, items: p.items), p.digest)
        XCTAssertTrue(CleanupPlanReview(plan: p).digestMatches)
    }

    func testDraftHasNoIDAndTimes() throws {
        let json = #"""
        {"node_id":"6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4","job_id":"b2e4d6f8-1a3c-4e5f-8a9b-0c1d2e3f4a5b",
         "state":"draft","digest":"ab","total_bytes":0,"items":[],"skipped":null,"scan_finished_ts":"2026-12-11T09:12:03Z"}
        """#
        let p = try SampleCodec.decoder().decode(CleanupPlan.self, from: Data(json.utf8))
        XCTAssertEqual(p.state, .draft)
        XCTAssertNil(p.id)
        XCTAssertNil(p.createdTs)
        XCTAssertNil(p.expiresTs)
        XCTAssertNil(p.source)
        XCTAssertEqual(p.skipped, [])
    }

    func testUnknownStateDecodes() throws {
        let json = Self.pendingJSON.replacingOccurrences(of: #""state":"pending""#, with: #""state":"queued""#)
        let p = try SampleCodec.decoder().decode(CleanupPlan.self, from: Data(json.utf8))
        XCTAssertEqual(p.state, .unknown)
    }

    func testReplyDecodes() throws {
        let json = #"{"plan":\#(Self.pendingJSON),"same":true}"#
        let r = try SampleCodec.decoder().decode(CleanupPlanReply.self, from: Data(json.utf8))
        XCTAssertTrue(r.same)
        XCTAssertEqual(r.plan.state, .pending)
    }

    func testStreamFrameDecodes() throws {
        let frame = #"{"type":"cleanup_plan_updated","nodeId":"6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4","plan":\#(Self.pendingJSON)}"#
        guard case .cleanupPlan(let p) = StreamMessage.decode(frame) else { return XCTFail("not a cleanup plan") }
        XCTAssertEqual(p.nodeID, UUID(uuidString: "6f1c2a7e-4b8d-4c3e-9a51-0d2b7e9f13a4"))
        XCTAssertEqual(p.state, .pending)
        guard case .other = StreamMessage.decode(#"{"type":"cleanup_plan_updated","plan":{}}"#) else {
            return XCTFail("a bad plan is other")
        }
    }

    func testFeedSendsOnlyTheNode() async throws {
        let feed = CleanupPlanFeed()
        let plan = try SampleCodec.decoder().decode(CleanupPlan.self, from: Data(Self.pendingJSON.utf8))
        var other = plan
        other.nodeID = UUID()
        var it = feed.subscribe(nodeID: plan.nodeID).makeAsyncIterator()
        feed.publish(other)
        feed.publish(plan)
        let got = await it.next()
        XCTAssertEqual(got, plan)
    }
}
