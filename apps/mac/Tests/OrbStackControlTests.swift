import XCTest
@testable import Towertail

final class OrbStackControlTests: XCTestCase {
    private func control(
        present: Set<String>, run: @escaping OrbStackControl.Runner = { _, _, _ in (Data(), Data(), 0) }
    ) -> OrbStackControl {
        OrbStackControl(home: "/Users/test", isExecutable: { present.contains($0) }, runner: run)
    }

    func testOrbPath() {
        XCTAssertEqual(
            control(present: ["/opt/homebrew/bin/orb", "/Users/test/.orbstack/bin/orb"]).orbPath(),
            "/Users/test/.orbstack/bin/orb")
        XCTAssertEqual(control(present: ["/opt/homebrew/bin/orb"]).orbPath(), "/opt/homebrew/bin/orb")
        XCTAssertEqual(
            control(present: ["/Applications/OrbStack.app/Contents/MacOS/bin/orb"]).orbPath(),
            "/Applications/OrbStack.app/Contents/MacOS/bin/orb")
        XCTAssertNil(control(present: []).orbPath())
        XCTAssertFalse(control(present: []).isInstalled)
    }

    func testRestartWithoutOrbThrows() async {
        do {
            try await control(present: []).restart()
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? OrbStackControl.Failure, .notInstalled)
        }
    }

    func testRestartRunsStopThenStart() async throws {
        let calls = Calls()
        let sut = control(present: ["/opt/homebrew/bin/orb"]) { url, args, _ in
            await calls.add(url.path + " " + args.joined(separator: " "))
            return (Data(), Data(), 0)
        }
        try await sut.restart()
        let seen = await calls.list
        XCTAssertEqual(seen, ["/opt/homebrew/bin/orb stop", "/opt/homebrew/bin/orb start"])
    }

    func testFailedStopSkipsStart() async {
        let calls = Calls()
        let sut = control(present: ["/opt/homebrew/bin/orb"]) { _, args, _ in
            await calls.add(args[0])
            return (Data(), Data("not running\n".utf8), 1)
        }
        do {
            try await sut.restart()
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? OrbStackControl.Failure, .exit(code: 1, stderr: "not running\n"))
            XCTAssertEqual(error.localizedDescription, "not running")
        }
        let seen = await calls.list
        XCTAssertEqual(seen, ["stop"])
    }
}

private actor Calls {
    private(set) var list: [String] = []
    func add(_ s: String) { list.append(s) }
}
