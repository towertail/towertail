import XCTest
@testable import Towertail

final class AppFamilyTests: XCTestCase {
    private func proc(
        _ pid: Int32, _ name: String, ppid: Int32? = nil, cmd: String? = nil, cpu: Double = 1
    ) -> ProcSample {
        ProcSample(pid: pid, ppid: ppid, name: name, cmd: cmd, user: "u", cpuPct: cpu, rss: 1)
    }

    func testRendererRollsUpByPpid() {
        let procs = [
            proc(100, "Slack", ppid: 1),
            proc(101, "Slack Helper (Renderer)", ppid: 100),
            proc(102, "Slack Helper (GPU)", ppid: 101),
        ]
        let f = AppFamily(procs: procs, owners: [100: "Slack"])
        XCTAssertEqual(f.app(of: 101), 100)
        XCTAssertEqual(f.app(of: 102), 100)
        XCTAssertEqual(f.app(of: 100), 100)
        XCTAssertEqual(f.members(of: 100).count, 3)
    }

    func testRollsUpByBundlePath() {
        let procs = [
            proc(200, "Foo", ppid: 1, cmd: "/Applications/Foo.app/Contents/MacOS/Foo"),
            proc(
                201, "Foo Helper", ppid: 1,
                cmd: "/Applications/Foo.app/Contents/Frameworks/Foo Helper.app/Contents/MacOS/Foo Helper --type=utility"
            ),
        ]
        let f = AppFamily(procs: procs, owners: [200: "Foo"])
        XCTAssertEqual(f.app(of: 201), 200)
    }

    func testBundlePathOfOwnerOutsideSampleComesFromArgs() {
        let procs = [
            proc(
                301, "Bar Helper", ppid: 1,
                cmd: "/Applications/Bar.app/Contents/Frameworks/Bar Helper.app/Contents/MacOS/Bar Helper"
            ),
        ]
        let f = AppFamily(procs: procs, owners: [300: "Bar"], args: [300: "/Applications/Bar.app/Contents/MacOS/Bar"])
        XCTAssertEqual(f.app(of: 301), 300)
    }

    func testWebKitXPCStaysAlone() {
        let procs = [
            proc(400, "Safari", ppid: 1, cmd: "/Applications/Safari.app/Contents/MacOS/Safari"),
            proc(
                401, "com.apple.WebKit.WebContent", ppid: 1,
                cmd: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
            ),
        ]
        let f = AppFamily(procs: procs, owners: [400: "Safari"])
        XCTAssertNil(f.app(of: 401))
        XCTAssertEqual(f.members(of: 400).map(\.pid), [400])
    }

    func testPathWithSpacesMatches() {
        let procs = [
            proc(500, "Google Chrome", ppid: 1, cmd: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
            proc(
                501, "Google Chrome Helper", ppid: 1,
                cmd: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
            ),
        ]
        XCTAssertEqual(AppFamily(procs: procs, owners: [500: "Google Chrome"]).app(of: 501), 500)
    }

    func testRoles() {
        let f = AppFamily(procs: [], owners: [:])
        XCTAssertEqual(f.role(of: proc(1, "Google Chrome Helper (GPU)")), .gpu)
        XCTAssertEqual(f.role(of: proc(2, "x", cmd: "/a/x --type=gpu-process")), .gpu)
        XCTAssertEqual(f.role(of: proc(3, "Slack Helper (Renderer)")), .renderer)
        XCTAssertEqual(f.role(of: proc(4, "x", cmd: "/a/x --type=renderer --foo")), .renderer)
        XCTAssertEqual(f.role(of: proc(5, "com.apple.WebKit.WebContent")), .renderer)
        XCTAssertEqual(f.role(of: proc(6, "com.apple.WebKit.GPU")), .gpu)
        XCTAssertEqual(f.role(of: proc(7, "Finder")), .none)
    }

    func testRenderCPUSumsHelpers() {
        let procs = [
            proc(100, "Slack", ppid: 1, cpu: 10),
            proc(101, "Slack Helper (Renderer)", ppid: 100, cpu: 30),
            proc(102, "Slack Helper (GPU)", ppid: 100, cpu: 12),
            proc(103, "Slack Helper", ppid: 100, cpu: 50),
        ]
        let f = AppFamily(procs: procs, owners: [100: "Slack"])
        XCTAssertEqual(f.renderCPU(of: 100), 42, accuracy: 0.001)
        XCTAssertEqual(f.renderCPU(of: 999), 0)
    }

    func testParentLoopEnds() {
        let procs = [proc(10, "a", ppid: 11), proc(11, "b", ppid: 10)]
        XCTAssertNil(AppFamily(procs: procs, owners: [:]).app(of: 10))
    }
}
