import XCTest
@testable import Towertail

final class LocalSnapshotTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func series(_ items: [ProcSample]) -> ProcSeries {
        var s = ProcSeries()
        s.append(ProcSeries.Snapshot(t: t0, items: items))
        return s
    }

    func testRowCarriesGPUPct() {
        let items = [
            ProcSample(pid: 1, name: "WindowServer", cmd: nil, user: "u", cpuPct: 40, rss: 1, threads: 1, startTS: nil, gpuPct: 18.4),
            ProcSample(pid: 2, name: "vim", cmd: nil, user: "u", cpuPct: 1, rss: 1, threads: 1, startTS: nil),
        ]
        let rows = LocalSnapshot(series: series(items), at: nil, sort: .cpu).rows
        XCTAssertEqual(rows.first { $0.ref.pid == 1 }?.gpuPct, 18.4)
        XCTAssertNil(rows.first { $0.ref.pid == 2 }?.gpuPct)
    }
}
