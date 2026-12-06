import XCTest
@testable import Towertail

final class CompositingFlagTests: XCTestCase {
    func testDisableGPUCompositing() {
        XCTAssertTrue(CompositingFlag.isSoftware("/Applications/Orca.app/Contents/MacOS/Orca --disable-gpu-compositing --foo"))
    }

    func testUseGLDisabled() {
        XCTAssertTrue(CompositingFlag.isSoftware("/a/b --use-gl=disabled"))
    }

    func testPrefixIsNotAMatch() {
        XCTAssertFalse(CompositingFlag.isSoftware("/a/b --use-gl=disabled-x"))
        XCTAssertFalse(CompositingFlag.isSoftware("/a/b --disable-gpu-compositing-extra"))
        XCTAssertFalse(CompositingFlag.isSoftware("/a/b --use-gl=angle"))
    }

    func testNulSeparatedArgs() {
        XCTAssertTrue(CompositingFlag.isSoftware("/a/b\0--use-gl=disabled\0--x"))
    }

    func testArgsFromReaderCount() {
        let owner = ProcSample(pid: 7, name: "x", cmd: nil, user: "u", cpuPct: 1, rss: 1)
        let plain = AppFamily(procs: [owner], owners: [7: "x"])
        XCTAssertFalse(plain.softwareCompositing(7))
        // Owner 9 is not in the sample. Its flag comes from the args reader.
        let family = AppFamily(procs: [owner], owners: [7: "x", 9: "y"], args: [9: "/y --use-gl=disabled"])
        XCTAssertTrue(family.softwareCompositing(9))
        XCTAssertFalse(family.softwareCompositing(7))
    }

    func testFlagInMemberCmd() {
        let procs = [
            ProcSample(pid: 7, ppid: 1, name: "x", cmd: "/x --disable-gpu-compositing", user: "u", cpuPct: 1, rss: 1),
        ]
        XCTAssertTrue(AppFamily(procs: procs, owners: [7: "x"]).softwareCompositing(7))
    }
}
