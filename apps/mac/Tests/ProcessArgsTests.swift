import XCTest
@testable import Towertail

final class ProcessArgsTests: XCTestCase {
    func testParsesProcArgs2Layout() {
        var buf: [UInt8] = []
        var argc: Int32 = 2
        withUnsafeBytes(of: &argc) { buf += $0 }
        buf += Array("/Applications/Foo.app/Contents/MacOS/Foo".utf8) + [0, 0, 0]
        buf += Array("Foo".utf8) + [0]
        buf += Array("--use-gl=disabled".utf8) + [0]
        buf += Array("PATH=/usr/bin".utf8) + [0]
        XCTAssertEqual(
            SysctlProcessArgs.parse(buf), "/Applications/Foo.app/Contents/MacOS/Foo Foo --use-gl=disabled"
        )
    }

    func testShortBufferIsNil() {
        XCTAssertNil(SysctlProcessArgs.parse([1, 0]))
    }

    func testReadsOwnArgs() {
        let s = SysctlProcessArgs().args(of: getpid())
        XCTAssertNotNil(s)
        XCTAssertFalse(s?.isEmpty ?? true)
    }

    func testGonePidIsNil() {
        XCTAssertNil(SysctlProcessArgs().args(of: 999_999))
    }
}
