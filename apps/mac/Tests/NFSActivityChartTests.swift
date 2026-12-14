import XCTest
@testable import Towertail

final class NFSActivityChartTests: XCTestCase {
    /// A time on a 30 min grid.
    private let t0 = Date(timeIntervalSince1970: Double(1_800_000_000 / 1800 * 1800))

    private func points(_ v: Double, from: TimeInterval, to: TimeInterval, every: TimeInterval = 30) -> [MetricPoint] {
        stride(from: from, to: to, by: every).map { MetricPoint(t: t0.addingTimeInterval($0), v: v) }
    }

    func testBuckets() {
        let window = t0...t0.addingTimeInterval(3 * 1800 - 1)
        let mounts = points(1400, from: 0, to: 1800) + points(1400, from: 3600, to: 5400)
        let out = NFSBucket.buckets(mounts: mounts, resets: points(700, from: 0, to: 1800), window: window)
        XCTAssertEqual(out.count, 3)
        XCTAssertEqual(out[0].mounts, 700, accuracy: 0.5)
        XCTAssertEqual(out[0].resets, 350, accuracy: 0.5)
        XCTAssertEqual(out[1].mounts, 0)
        XCTAssertEqual(out[1].resets, 0)
        XCTAssertEqual(out[2].mounts, 700, accuracy: 0.5)
        XCTAssertEqual(out.map(\.start), [0, 1800, 3600].map { t0.addingTimeInterval($0) })
    }

    func testLimitsToNewestBuckets() {
        let window = t0...t0.addingTimeInterval(40 * 1800 - 1)
        let out = NFSBucket.buckets(mounts: points(60, from: 0, to: 40 * 1800, every: 60), resets: [], window: window)
        XCTAssertEqual(out.count, NFSBucket.limit)
        XCTAssertEqual(out.last?.start, t0.addingTimeInterval(39 * 1800))
        XCTAssertEqual(out.first?.mounts ?? 0, 30, accuracy: 0.5)
    }

    func testNoPointsGivesZeroBuckets() {
        let out = NFSBucket.buckets(mounts: [], resets: [], window: t0...t0.addingTimeInterval(3600))
        XCTAssertFalse(out.isEmpty)
        XCTAssertTrue(out.allSatisfy { $0.mounts == 0 && $0.resets == 0 })
    }

    func testPanicLinkFromCloudAlerts() throws {
        let node = UUID()
        let panic = t0.addingTimeInterval(6 * 3600)
        func alert(_ metric: String, start: TimeInterval, end: TimeInterval?) throws -> CloudAlert {
            try CloudAlertFixtures.decode([CloudAlertFixtures.alert(
                node: node, metric: metric, tint: "critical", value: 1, start: t0.addingTimeInterval(start),
                end: end.map { t0.addingTimeInterval($0) })])[0]
        }
        let open = try alert("nfs/OrbStack", start: 0, end: nil)
        let link = NFSPanicLink.cloud(alerts: [try alert("cpu", start: 0, end: nil), open], panic: panic)
        XCTAssertEqual(link?.source, "OrbStack")
        XCTAssertEqual(link?.lead ?? 0, 6 * 3600, accuracy: 1)
        XCTAssertTrue(link?.text(isNFS: true).contains("(OrbStack) was open for 6h before the crash") ?? false)

        let closedLong = try alert("nfs/OrbStack", start: 0, end: 3600)
        XCTAssertNil(NFSPanicLink.cloud(alerts: [closedLong], panic: panic))
        let closedJust = try alert("nfs/OrbStack", start: 0, end: 6 * 3600 - 300)
        XCTAssertNotNil(NFSPanicLink.cloud(alerts: [closedJust], panic: panic))
        let after = try alert("nfs/OrbStack", start: 6 * 3600 + 60, end: nil)
        XCTAssertNil(NFSPanicLink.cloud(alerts: [after], panic: panic))
    }

    func testPanicLinkFromLocalSpan() {
        let panic = t0.addingTimeInterval(3600)
        let span = DateInterval(start: t0, end: t0.addingTimeInterval(3500))
        XCTAssertEqual(NFSPanicLink.local(span: span, panic: panic)?.lead, 3600)
        XCTAssertNil(NFSPanicLink.local(span: nil, panic: panic))
    }
}
