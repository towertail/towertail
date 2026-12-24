import XCTest
@testable import Towertail

enum CleanupRunFixtures {
    static func result(os: String = "linux", host: String = "web-1") -> DiskScanResult {
        DiskScanResult(
            root: "/", os: os, hostname: host, startedTs: "2026-10-15T09:12:00Z",
            scannedBytes: 3_000_000_000,
            tree: DiskNode(n: "/", b: 3_000_000_000),
            recs: [
                DiskRec(id: "a", group: .safe, label: "npm cache", path: "~/.npm/_cacache", bytes: 1_000_000_000,
                        cmd: DiskRecCmd(sh: ["rm -rf ~/.npm/_cacache"], pwsh: ["Remove-Item -Recurse -Force x"])),
                DiskRec(id: "b", group: .review, label: "journal", path: "/var/log/journal", bytes: 2_000_000_000,
                        elevated: true, cmd: DiskRecCmd(sh: ["sudo journalctl --vacuum-size=200M"], pwsh: ["Clear-RecycleBin -Force"])),
            ]
        )
    }

    static let ssh = Node(displayName: "web-1", kind: .ssh, sshUser: "ops", sshHost: "web-1", sshPort: 2222)

    /// Item "b" is an admin item.
    static func plan(os: String = "linux", via: ScanVia = .ssh(user: "ops"), node: Node = ssh,
                     selected: Set<String> = ["a"]) throws -> CleanupRunPlan {
        let script = CleanupScript(result: result(os: os), selected: selected, local: via == .local,
                                   isRoot: node.sshUser == "root")
        return try CleanupRunPlan(script: script, node: node, via: via, hostLabel: "web-1")
    }
}

final class CleanupRunPlanTests: XCTestCase {
    func testOneValueForPreviewAndStdin() throws {
        let plan = try CleanupRunFixtures.plan()
        XCTAssertEqual(try plan.stdin(password: nil), Data(plan.scriptText.utf8))
        XCTAssertEqual(plan.scriptText, plan.script.text)
        XCTAssertTrue(plan.preview.hasSuffix("-p 2222 -- ops@web-1 'sh -s'\n\n" + plan.scriptText))
    }

    func testPasswordIsOnlyInStdin() throws {
        let plan = try CleanupRunFixtures.plan(selected: ["a", "b"])
        XCTAssertTrue(plan.script.needsPassword)
        XCTAssertEqual(try plan.stdin(password: "hunter2"), Data(("hunter2\n" + plan.scriptText).utf8))
        for text in [plan.preview, plan.command.display, plan.command.arguments.joined(separator: " "), "\(plan)"] {
            XCTAssertFalse(text.contains("hunter2"))
        }
        XCTAssertEqual(plan.command.arguments.suffix(3), ["--", "ops@web-1", plan.script.interpreter])
        for password in [nil, "", "a\nb", "a\rb", "a\r\n"] {
            XCTAssertThrowsError(try plan.stdin(password: password)) {
                XCTAssertEqual($0 as? CleanupRunError, .badPassword)
            }
        }
    }

    func testCommandPerVia() throws {
        let local = try CleanupRunFixtures.plan(via: .local, node: .localMac()).command
        XCTAssertEqual(local.executable.path, "/bin/sh")
        XCTAssertEqual(local.arguments, ["-s"])
        XCTAssertNil(local.ssh)
        let localAdmin = try CleanupRunFixtures.plan(via: .local, node: .localMac(), selected: ["b"]).command
        XCTAssertEqual(localAdmin.arguments, ["-c", CleanupScript.passwordShell])

        let ssh = try CleanupRunFixtures.plan().command
        XCTAssertEqual(ssh.executable.path, "/usr/bin/ssh")
        XCTAssertEqual(ssh.arguments.suffix(3), ["--", "ops@web-1", "sh -s"])
        // Remote mode: the server keeps the scan, the Mac runs the script.
        XCTAssertEqual(try CleanupRunFixtures.plan(via: .server).command, ssh)

        let win = try CleanupRunFixtures.plan(os: "windows").command
        XCTAssertTrue(win.arguments.last?.hasPrefix("powershell ") == true)

        func fails(_ e: CleanupRunError, _ make: () throws -> CleanupRunPlan, line: UInt = #line) {
            XCTAssertThrowsError(try make(), line: line) { XCTAssertEqual($0 as? CleanupRunError, e, line: line) }
        }
        fails(.cloudHost) { try CleanupRunFixtures.plan(node: Node(displayName: "c", kind: .cloud)) }
        // An SSH host with a Cloud link deletes only through a signed order.
        var linked = CleanupRunFixtures.ssh
        linked.cloud = CloudLink(enrolledAt: Date())
        fails(.cloudHost) { try CleanupRunFixtures.plan(node: linked) }
        fails(.cloudHost) { try CleanupRunFixtures.plan(via: .local, node: linked) }
        fails(.passwordAuth) {
            try CleanupRunFixtures.plan(node: Node(displayName: "p", kind: .ssh, sshUser: "ops", sshHost: "web-1", authMethod: .password))
        }
        fails(.missingUserOrHost) { try CleanupRunFixtures.plan(node: Node(displayName: "m", kind: .ssh, sshUser: "ops")) }
        fails(.nothingToRun) { try CleanupRunFixtures.plan(selected: []) }
    }

    func testScriptNotInArguments() throws {
        for os in ["linux", "windows"] {
            let plan = try CleanupRunFixtures.plan(os: os)
            let lines = plan.scriptText.split(separator: "\n").map(String.init)
            for arg in plan.command.arguments {
                XCTAssertFalse(lines.contains { arg.contains($0) }, arg)
            }
            XCTAssertFalse(plan.command.display.contains("hostname"))
            XCTAssertFalse(plan.command.display.contains("GetHostName"))
        }
    }
}

final class CleanupLogTests: XCTestCase {
    func testSplitsLinesAndMarksStderr() {
        var log = CleanupLog(cap: 1024)
        log.append(Data("[1/2] np".utf8), isError: false)
        log.append(Data("rm: denied\n".utf8), isError: true)
        log.append(Data("m cache\n[2/2] go".utf8), isError: false)
        XCTAssertEqual(log.lines, [
            .init(isError: true, text: "rm: denied"),
            .init(isError: false, text: "[1/2] npm cache"),
        ])
        log.flush()
        XCTAssertEqual(log.lines.last, .init(isError: false, text: "[2/2] go"))
    }

    func testCapKeepsTailAndCountsCut() {
        var log = CleanupLog(cap: 1024)
        for i in 0..<100 {
            log.append(Data(String(format: "line %03d %@\n", i, String(repeating: "x", count: 40)).utf8), isError: i % 2 == 1)
        }
        let size = log.lines.reduce(0) { $0 + $1.text.utf8.count + 1 }
        XCTAssertLessThanOrEqual(size, 1024)
        XCTAssertTrue(log.lines.last?.text.hasPrefix("line 099") == true)
        XCTAssertGreaterThan(log.cutBytes, 0)
        XCTAssertEqual(log.cutBytes + size, 100 * 50)
    }
}

@MainActor
final class CleanupRunnerTests: XCTestCase {
    func testSuccessMovesProgressAndFinishes() async throws {
        let fake = FakeCleanupProcess()
        let runner = CleanupRunner(process: fake)
        // Windows keeps the admin item, so both items run.
        let plan = try CleanupRunFixtures.plan(os: "windows", selected: ["a", "b"])
        var finished: CleanupRunOutcome?
        runner.start(plan) { finished = $0 }
        try await waitFor { fake.runCount == 1 }
        XCTAssertEqual(fake.lastStdin, Data(plan.scriptText.utf8))
        fake.out("[1/2] a\n")
        try await waitFor { if case .running(_, 1, 2) = runner.state { return true }; return false }
        XCTAssertEqual(runner.current, "a")
        fake.out("[2/2] b\n")
        try await waitFor { if case .running(_, 2, 2) = runner.state { return true }; return false }
        fake.exit(0)
        try await waitFor { finished != nil }
        let o = try XCTUnwrap(runner.outcome)
        XCTAssertEqual(o, finished)
        XCTAssertTrue(o.succeeded)
        XCTAssertTrue(o.ranOnHost)
        XCTAssertEqual(o.done, 2)
        XCTAssertEqual(runner.log.lines.map(\.text), ["[1/2] a", "[2/2] b"])
    }

    func testSSHFailureIsNotRanOnHost() async throws {
        let runner = CleanupRunner(process: FakeCleanupProcess(preset: [
            .stderr(Data("ops@web-1: Permission denied (publickey).\n".utf8)), .exit(255),
        ]))
        runner.start(try CleanupRunFixtures.plan()) { _ in }
        try await waitFor { runner.outcome != nil }
        let o = try XCTUnwrap(runner.outcome)
        XCTAssertEqual(o.end, .exited(255))
        XCTAssertFalse(o.ranOnHost)
        XCTAssertFalse(o.succeeded)
        XCTAssertEqual(runner.log.lines, [.init(isError: true, text: "ops@web-1: Permission denied (publickey).")])
        let report = CleanupRunSheet.report(o, plan: try CleanupRunFixtures.plan(), folders: nil, timeout: 900)
        XCTAssertEqual(report.title, "Could not connect over SSH")
    }

    func testSudoPassword() async throws {
        let fake = FakeCleanupProcess(preset: [.stderr(Data("Sorry, try again.\n".utf8)), .exit(77)])
        let runner = CleanupRunner(process: fake)
        let plan = try CleanupRunFixtures.plan(selected: ["a", "b"])

        runner.start(plan, password: "a\nb") { _ in }
        XCTAssertEqual(runner.outcome?.end, .failed("Enter a password with no line break."))
        XCTAssertEqual(fake.runCount, 0)

        runner.reset()
        runner.start(plan, password: "wrong") { _ in }
        try await waitFor { runner.outcome != nil }
        XCTAssertEqual(fake.lastStdin, Data(("wrong\n" + plan.scriptText).utf8))
        let report = CleanupRunSheet.report(try XCTUnwrap(runner.outcome), plan: plan, folders: nil, timeout: 900)
        XCTAssertEqual(report.note, "The password is not correct. Nothing was deleted.")
    }

    func testWrongHost() async throws {
        let runner = CleanupRunner(process: FakeCleanupProcess(preset: [
            .stdout(Data("wrong host: this script is for web-1\n".utf8)), .exit(1),
        ]))
        runner.start(try CleanupRunFixtures.plan()) { _ in }
        try await waitFor { runner.outcome != nil }
        let o = try XCTUnwrap(runner.outcome)
        XCTAssertTrue(o.wrongHost)
        XCTAssertFalse(o.ranOnHost)
        XCTAssertFalse(o.succeeded)
    }

    func testCancelStopsStream() async throws {
        let fake = FakeCleanupProcess()
        let runner = CleanupRunner(process: fake)
        runner.start(try CleanupRunFixtures.plan()) { _ in }
        try await waitFor { fake.runCount == 1 }
        fake.out("[1/3] a\n")
        try await waitFor { if case .running(_, 1, _) = runner.state { return true }; return false }
        runner.cancel()
        XCTAssertEqual(runner.outcome?.end, .cancelled)
        XCTAssertEqual(runner.outcome?.done, 1)
        try await waitFor { fake.endCount == 1 }
        // A late exit does not change the outcome.
        fake.exit(0)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(runner.outcome?.end, .cancelled)
    }

    func testTimeout() async throws {
        let fake = FakeCleanupProcess()
        let runner = CleanupRunner(process: fake, timeout: 0.1)
        runner.start(try CleanupRunFixtures.plan()) { _ in }
        try await waitFor { runner.outcome != nil }
        XCTAssertEqual(runner.outcome?.end, .timedOut)
        try await waitFor { fake.endCount == 1 }
    }

    func testSecondStartWhileRunningIsIgnored() async throws {
        let fake = FakeCleanupProcess()
        let runner = CleanupRunner(process: fake)
        let first = try CleanupRunFixtures.plan()
        runner.start(first) { _ in }
        runner.start(try CleanupRunFixtures.plan(os: "windows")) { _ in }
        XCTAssertEqual(runner.plan, first)
        try await waitFor { fake.runCount == 1 }
        XCTAssertEqual(fake.runCount, 1)
        runner.reset()
        XCTAssertEqual(runner.plan, first, "reset does nothing while the run is active")
        runner.cancel()
        runner.reset()
        XCTAssertNil(runner.plan)
        XCTAssertEqual(runner.state, .idle)
    }
}

final class SystemCleanupProcessTests: XCTestCase {
    private let sh = CleanupCommandFixture.local

    func testFeedsStdinAndStreams() async throws {
        var events: [CleanupRunEvent] = []
        for try await e in SystemCleanupProcess().run(sh, stdin: Data("echo out; echo err >&2; exit 3\n".utf8)) {
            events.append(e)
        }
        XCTAssertTrue(events.contains(.stdout(Data("out\n".utf8))))
        XCTAssertTrue(events.contains(.stderr(Data("err\n".utf8))))
        XCTAssertEqual(events.last, .exit(3))
    }

    func testTerminateOnStreamEnd() async throws {
        let marker = "tt-cleanup-\(UUID().uuidString)"
        let stream = SystemCleanupProcess().run(sh, stdin: Data("echo \(marker); exec sleep 30\n".utf8))
        let consumer = Task {
            for try await _ in stream {}
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        consumer.cancel()
        let end = Date().addingTimeInterval(4)
        while Date() < end, Self.pgrep("sleep 30") { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(Self.pgrep("sleep 30"), "the process still runs after 4 s")
    }

    /// True when a child of this test process runs `pattern`.
    private static func pgrep(_ pattern: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", String(getpid()), "-f", pattern]
        p.standardOutput = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

enum CleanupCommandFixture {
    static var local: CleanupCommand {
        try! CleanupCommand(node: .localMac(), via: .local,
                            script: CleanupScript(result: CleanupRunFixtures.result(), selected: ["a"], local: true))
    }
}
