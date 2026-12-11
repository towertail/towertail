import XCTest
@testable import Towertail

/// The plan digest must give the same bytes as `pkg/cleanup` of the sampler.
final class CleanupDigestTests: XCTestCase {
    private struct Vectors: Decodable {
        struct Vector: Decodable {
            let name: String
            let node_id: UUID
            let job_id: UUID
            let items: [CleanupPlanItem]
            let canonical_hex: String
            let digest: String
        }
        let version: Int
        let vectors: [Vector]
    }

    /// The fixture of the pinned sampler release (scripts/fetch-samplers.sh).
    private func vectors() throws -> Vectors {
        let url = ScanFixtures.repoRoot.appendingPathComponent("dist/samplers/cleanup-digest-v1.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing \(url.path); run scripts/fetch-samplers.sh")
        }
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    func testVectors() throws {
        let v = try vectors()
        XCTAssertEqual(v.version, 1)
        XCTAssertFalse(v.vectors.isEmpty)
        for t in v.vectors {
            XCTAssertEqual(hex(CleanupDigest.form(nodeID: t.node_id, jobID: t.job_id, items: t.items)),
                           t.canonical_hex, t.name)
            XCTAssertEqual(CleanupDigest.plan(nodeID: t.node_id, jobID: t.job_id, items: t.items), t.digest, t.name)
        }
    }

    func testOrderFree() {
        let items = FakeCleanupPlanAPI.sampleItems()
        let a = CleanupDigest.plan(nodeID: FakeCleanupPlanAPI.nodeID, jobID: FakeCleanupPlanAPI.jobID, items: items)
        let b = CleanupDigest.plan(nodeID: FakeCleanupPlanAPI.nodeID, jobID: FakeCleanupPlanAPI.jobID,
                                   items: items.reversed())
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.count, 64)
        XCTAssertEqual(a, a.lowercased())
    }

    func testChangesOnField() {
        let base = FakeCleanupPlanAPI.sampleItems()
        func digest(_ items: [CleanupPlanItem]) -> String {
            CleanupDigest.plan(nodeID: FakeCleanupPlanAPI.nodeID, jobID: FakeCleanupPlanAPI.jobID, items: items)
        }
        let d0 = digest(base)
        let changes: [(String, (inout CleanupPlanItem) -> Void)] = [
            ("path", { $0.path += "x" }),
            ("bytes", { $0.bytes += 1 }),
            ("action", { $0.action = "delete_contents" }),
            ("dev", { $0.fp.dev += 1 }),
            ("ino", { $0.fp.ino += 1 }),
            ("kind", { $0.fp.kind = "file" }),
            ("size", { $0.fp.size += 1 }),
            ("mtime", { $0.fp.mtime += 1 }),
            ("glob", { $0.glob = "*.zip" }),
            ("params", { $0.params = ["unused_days": 7] }),
        ]
        for (name, change) in changes {
            var items = base
            change(&items[0])
            XCTAssertNotEqual(digest(items), d0, name)
        }
        var labels = base
        labels[0].label = "other"
        labels[0].blocked = "why"
        XCTAssertEqual(digest(labels), d0, "label and blocked are not in the digest")
        XCTAssertNotEqual(CleanupDigest.plan(nodeID: UUID(), jobID: FakeCleanupPlanAPI.jobID, items: base), d0)
    }

    func testNetstringUsesByteLength() {
        let item = CleanupPlanItem(id: "a", action: "delete_tree", path: "/x,y:z\nü", bytes: 1,
                                   fp: CleanupFingerprint(dev: 1, ino: 2, kind: "dir", size: 0, mtime: -3))
        let form = String(decoding: CleanupDigest.form(nodeID: FakeCleanupPlanAPI.nodeID,
                                                       jobID: FakeCleanupPlanAPI.jobID, items: [item]), as: UTF8.self)
        XCTAssertTrue(form.contains("9:/x,y:z\nü,"), "ü is two bytes")
        XCTAssertTrue(form.contains("2:-3,"))
        XCTAssertTrue(form.hasSuffix("1:0,"), "an item with no params ends with the count 0")
    }

    func testSortIsByteOrder() {
        let fp = CleanupFingerprint(dev: 0, ino: 0, kind: "dir", size: 0, mtime: 0)
        let upper = CleanupPlanItem(id: "B/1", action: "delete_tree", path: "/b", bytes: 0, fp: fp)
        let lower = CleanupPlanItem(id: "a/1", action: "delete_tree", path: "/a", bytes: 0, fp: fp)
        let form = String(decoding: CleanupDigest.form(nodeID: FakeCleanupPlanAPI.nodeID,
                                                       jobID: FakeCleanupPlanAPI.jobID, items: [lower, upper]), as: UTF8.self)
        let b = try? XCTUnwrap(form.range(of: "3:B/1,"))
        let a = try? XCTUnwrap(form.range(of: "3:a/1,"))
        XCTAssertLessThan(b!.lowerBound, a!.lowerBound, "B (0x42) sorts before a (0x61)")
    }
}
