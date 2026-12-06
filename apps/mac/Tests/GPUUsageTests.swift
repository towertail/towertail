import XCTest
@testable import Towertail

final class GPUUsageTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func rec(_ id: UInt64, _ pid: Int32, _ ns: UInt64) -> GPUClientRecord {
        GPUClientRecord(entryID: id, pid: pid, gpuNs: ns)
    }

    private func reading(_ s: TimeInterval, _ clients: [GPUClientRecord]) -> GPUReading {
        GPUReading(at: t0.addingTimeInterval(s), clients: clients)
    }

    func testRecordParsesCreatorPid() {
        let r = GPUClientRecord(
            properties: ["IOUserClientCreator": "pid 421, WindowServer", "AppUsage": [["accumulatedGPUTime": 5]]],
            entryID: 7
        )
        XCTAssertEqual(r?.pid, 421)
        XCTAssertEqual(r?.entryID, 7)
    }

    func testRecordSumsAppUsage() {
        let r = GPUClientRecord(
            properties: [
                "IOUserClientCreator": "pid 9, Google Chrome He",
                "AppUsage": [["accumulatedGPUTime": 1_000, "api": "Metal"], ["accumulatedGPUTime": NSNumber(value: 2_500)]],
            ],
            entryID: 1
        )
        XCTAssertEqual(r?.gpuNs, 3_500)
    }

    func testRecordWithoutCreatorIsNil() {
        XCTAssertNil(GPUClientRecord(properties: ["AppUsage": [["accumulatedGPUTime": 1]]], entryID: 1))
        XCTAssertNil(GPUClientRecord(properties: ["IOUserClientCreator": "kernel_task"], entryID: 1))
        XCTAssertNil(GPUClientRecord(properties: ["IOUserClientCreator": "pid 5, x"], entryID: 1))
    }

    func testPercentsFromTwoReadings() {
        let p = GPUUsage.percents(
            from: reading(0, [rec(1, 10, 0)]), to: reading(2, [rec(1, 10, 1_000_000_000)])
        )
        XCTAssertEqual(p[10] ?? -1, 50, accuracy: 0.001)
    }

    func testNewClientSkipped() {
        let p = GPUUsage.percents(from: reading(0, []), to: reading(1, [rec(1, 10, 500_000_000)]))
        XCTAssertNil(p[10])
    }

    func testMissingClientSkipped() {
        let p = GPUUsage.percents(from: reading(0, [rec(1, 10, 5)]), to: reading(1, []))
        XCTAssertTrue(p.isEmpty)
    }

    func testDecreaseSkipped() {
        let p = GPUUsage.percents(from: reading(0, [rec(1, 10, 900)]), to: reading(1, [rec(1, 10, 100)]))
        XCTAssertNil(p[10])
    }

    func testSumsClientsOfOnePid() {
        let a = reading(0, [rec(1, 10, 0), rec(2, 10, 0), rec(3, 11, 0)])
        let b = reading(1, [rec(1, 10, 100_000_000), rec(2, 10, 200_000_000), rec(3, 11, 50_000_000)])
        let p = GPUUsage.percents(from: a, to: b)
        XCTAssertEqual(p[10] ?? -1, 30, accuracy: 0.001)
        XCTAssertEqual(p[11] ?? -1, 5, accuracy: 0.001)
    }

    func testNoElapsedTimeGivesNothing() {
        let r = reading(0, [rec(1, 10, 1)])
        XCTAssertTrue(GPUUsage.percents(from: r, to: r).isEmpty)
    }
}
