import XCTest
@testable import Towertail

final class CleanupScriptTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_792_000_000)

    private func sample(os: String = "linux", host: String = "web-1") -> DiskScanResult {
        DiskScanResult(
            root: "/", os: os, hostname: host, startedTs: "2026-10-15T09:12:00Z",
            scannedBytes: 3_000_000_000,
            tree: DiskNode(n: "/", b: 3_000_000_000),
            recs: [
                DiskRec(id: "a", group: .safe, label: "npm cache", path: "~/.npm/_cacache", bytes: 1_000_000_000,
                        cmd: DiskRecCmd(sh: ["rm -rf ~/.npm/_cacache"], pwsh: ["Remove-Item -Recurse -Force \"$env:LOCALAPPDATA\\npm-cache\""])),
                DiskRec(id: "b", group: .review, label: "journal", path: "/var/log/journal", bytes: 2_000_000_000,
                        elevated: true,
                        cmd: DiskRecCmd(sh: ["sudo journalctl --vacuum-size=200M"], pwsh: ["Clear-RecycleBin -Force"])),
            ]
        )
    }

    func testBashScriptHasGuardAndSelectedCommandsInOrder() throws {
        let s = CleanupScript(result: sample(), selected: ["b", "a"], now: now)
        let text = s.text
        XCTAssertEqual(s.totalBytes, 3_000_000_000)
        XCTAssertEqual(s.shellLabel, "bash · Linux")
        XCTAssertTrue(text.hasPrefix("# Towertail cleanup for web-1"))
        XCTAssertTrue(text.contains("set -u\n"))
        XCTAssertTrue(text.contains(#"[ "$(hostname)" = 'web-1' ] || { echo 'wrong host: this script is for web-1'; exit 1; }"#))
        XCTAssertTrue(text.contains("# sudo lines ask for your password."))
        let a = try XCTUnwrap(text.range(of: "rm -rf ~/.npm/_cacache"))
        let b = try XCTUnwrap(text.range(of: "sudo journalctl"))
        let guardLine = try XCTUnwrap(text.range(of: "hostname"))
        XCTAssertLessThan(guardLine.lowerBound, a.lowerBound)
        XCTAssertLessThan(a.lowerBound, b.lowerBound)
        XCTAssertFalse(text.contains("Remove-Item"))
        try assertBashParses(text)
    }

    func testBashSyntaxOfFixtureScripts() throws {
        for os in ["linux", "darwin"] {
            let r = try ScanFixtures.result(os)
            let s = CleanupScript(result: r, selected: Set(r.recs.map(\.id)), now: now)
            XCTAssertEqual(s.chosen.count, r.recs.count)
            try assertBashParses(s.text)
        }
    }

    func testPowerShellScript() {
        let s = CleanupScript(result: sample(os: "windows", host: "DESKTOP-7"), selected: ["a", "b"], now: now)
        let text = s.text
        XCTAssertEqual(s.shellLabel, "PowerShell · Windows")
        XCTAssertTrue(text.contains("if ([System.Net.Dns]::GetHostName() -ne 'DESKTOP-7') { Write-Host 'wrong host: this script is for DESKTOP-7'; return }"))
        XCTAssertTrue(text.contains("# Lines marked admin need an elevated PowerShell."))
        XCTAssertTrue(text.contains("  Remove-Item -Recurse -Force"))
        XCTAssertFalse(text.contains("set -u"))
        XCTAssertFalse(text.contains("rm -rf"))
        XCTAssertTrue(text.hasSuffix("}\n"))
    }

    func testNoElevationNoteWithoutElevatedItems() {
        let text = CleanupScript(result: sample(), selected: ["a"], now: now).text
        XCTAssertFalse(text.contains("sudo lines"))
        XCTAssertTrue(text.contains("# 1 item · 1.0 GB."))
    }

    func testEmptySelection() throws {
        let s = CleanupScript(result: sample(), selected: [], now: now)
        XCTAssertEqual(s.totalBytes, 0)
        XCTAssertTrue(s.text.contains("# Select items above to build the script."))
        XCTAssertFalse(s.text.contains("hostname"))
        try assertBashParses(s.text)
    }

    func testQuotesHostWithQuote() throws {
        let text = CleanupScript(result: sample(host: "o'brien"), selected: ["a"], now: now).text
        XCTAssertTrue(text.contains(#"= 'o'\''brien' ]"#))
        try assertBashParses(text)
    }

    private func home(os: String) -> DiskScanResult {
        let win = os == "windows"
        let root = win ? "C:\\Users\\dev" : "/home/dev"
        return DiskScanResult(
            root: win ? "C:\\" : "/", os: os, hostname: "web-1", home: root, startedTs: "2026-10-15T09:12:00Z",
            scannedBytes: 3_000,
            tree: DiskNode(n: win ? "C:\\" : "/", b: 3_000, c: [
                DiskNode(n: win ? "Users\\dev" : "home/dev", b: 2_000, c: [
                    DiskNode(n: "it's mine", b: 2_000, f: true),
                ]),
                DiskNode(n: "opt", b: 1_000),
            ])
        )
    }

    func testUserItemsInBash() throws {
        let s = CleanupScript(result: home(os: "linux"), selected: [],
                              mine: ["/home/dev/it's mine", "/opt", "/gone"], now: now)
        XCTAssertEqual(s.mine.map(\.path), ["/home/dev/it's mine", "/opt"])
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s.totalBytes, 3_000)
        let text = s.text
        XCTAssertTrue(text.contains("# 2 items · "))
        XCTAssertTrue(text.contains(#"rm -rf -- "$HOME"/'it'\''s mine'"#))
        XCTAssertTrue(text.contains("# Added by you · 1 KB · may need sudo\nrm -rf -- '/opt'"))
        XCTAssertTrue(text.contains("# sudo lines ask for your password."))
        try assertBashParses(text)
    }

    func testUserItemsInPowerShell() {
        let text = CleanupScript(result: home(os: "windows"), selected: [],
                                 mine: ["C:\\Users\\dev\\it's mine"], now: now).text
        XCTAssertTrue(text.contains("  Remove-Item -LiteralPath 'C:\\Users\\dev\\it''s mine' -Recurse -Force"))
        XCTAssertFalse(text.contains("admin"))
    }

    // MARK: Run mode

    func testCopyModeUnchanged() throws {
        var fixtures = [sample(), sample(os: "windows"), home(os: "linux"), home(os: "windows")]
        for os in ["linux", "darwin", "windows"] { fixtures.append(try ScanFixtures.result(os)) }
        for r in fixtures {
            let ids = Set(r.recs.map(\.id))
            let mine = r.isWindows ? ["C:\\Users\\dev\\it's mine"] : ["/home/dev/it's mine", "/opt"]
            XCTAssertEqual(CleanupScript(result: r, selected: ids, mine: mine, mode: .copy, now: now).text,
                           CleanupScript(result: r, selected: ids, mine: mine, now: now).text)
        }
    }

    func testRunModeBashSkipsSudoAndReportsExit() throws {
        let s = CleanupScript(result: sample(), selected: ["a", "b"], mode: .run(local: false), now: now)
        XCTAssertEqual(s.skipped.map(\.id), ["b"])
        XCTAssertEqual(s.runnable.map(\.id), ["a"])
        let text = s.text
        XCTAssertTrue(text.hasPrefix("# Towertail runs this script on web-1 over SSH.\n"))
        XCTAssertTrue(text.contains("# Skipped, needs sudo: journal · 2.0 GB\n"))
        XCTAssertFalse(text.contains("sudo journalctl"))
        XCTAssertTrue(text.contains("set -u\n" + #"[ "$(hostname)" = 'web-1' ] || { echo 'wrong host: this script is for web-1'; exit 1; }"#))
        XCTAssertTrue(text.contains("rc=0\necho '[1/1] npm cache'\nrm -rf ~/.npm/_cacache || rc=1\n"))
        XCTAssertTrue(text.hasSuffix("exit \"$rc\"\n"))
        try assertBashParses(text)
        XCTAssertTrue(CleanupScript(result: sample(), selected: ["a"], mode: .run(local: true), now: now)
            .text.hasPrefix("# Towertail runs this script on this Mac.\n"))
    }

    func testRunModeBashCountsOnlyRunnable() {
        let run = CleanupScript(result: sample(), selected: ["a", "b"], mode: .run(local: false), now: now)
        XCTAssertEqual(run.count, 1)
        XCTAssertEqual(run.totalBytes, 1_000_000_000)
        let copy = CleanupScript(result: sample(), selected: ["a", "b"], now: now)
        XCTAssertEqual(copy.count, 2)
        XCTAssertEqual(copy.totalBytes, 3_000_000_000)
        XCTAssertTrue(copy.skipped.isEmpty)
    }

    func testRunModePowerShellKeepsAdminAndExitsOnWrongHost() throws {
        let s = CleanupScript(result: sample(os: "windows", host: "DESKTOP-7"), selected: ["a", "b"],
                              mode: .run(local: false), now: now)
        XCTAssertTrue(s.skipped.isEmpty)
        XCTAssertEqual(s.count, 2)
        let text = s.text
        XCTAssertTrue(text.contains("  if ([System.Net.Dns]::GetHostName() -ne 'DESKTOP-7') { Write-Host 'wrong host: this script is for DESKTOP-7'; exit 1 }\n  $Error.Clear()\n"))
        XCTAssertFalse(text.contains("return"))
        XCTAssertTrue(text.contains("  Write-Output '[1/2] npm cache'\n"))
        XCTAssertTrue(text.contains("  Write-Output '[2/2] journal'\n  Clear-RecycleBin -Force\n"))
        XCTAssertTrue(text.hasSuffix("  if ($Error.Count -gt 0) { exit 1 }; exit 0\n}\n"))
        let block = try XCTUnwrap(text.range(of: "& {")).lowerBound
        XCTAssertFalse(text[block...].contains("\n\n"))
        XCTAssertEqual(s.interpreter, #"powershell -NoProfile -NonInteractive -Command "[Console]::In.ReadToEnd() | Invoke-Expression""#)
        XCTAssertFalse(s.interpreter.contains("$"))
        XCTAssertEqual(CleanupScript(result: sample(), selected: ["a"], mode: .run(local: false)).interpreter, "sh -s")
    }

    func testRunModeUserItems() throws {
        let s = CleanupScript(result: home(os: "linux"), selected: [], mine: ["/home/dev/it's mine", "/opt"],
                              mode: .run(local: false), now: now)
        XCTAssertEqual(s.count, 2)
        let text = s.text
        XCTAssertTrue(text.contains("echo '[1/2] ~/it'\\''s mine'\nrm -rf -- \"$HOME\"/'it'\\''s mine' || rc=1\n"))
        XCTAssertTrue(text.contains("echo '[2/2] /opt'\nrm -rf -- '/opt' || rc=1\n"))
        try assertBashParses(text)
    }

    func testProgressMarkerParse() {
        XCTAssertEqual(CleanupScript.progress(in: "[2/5] npm cache")?.done, 2)
        XCTAssertEqual(CleanupScript.progress(in: "[2/5] npm cache")?.total, 5)
        XCTAssertNil(CleanupScript.progress(in: "wrong host: this script is for web-1"))
        XCTAssertNil(CleanupScript.progress(in: "[x/5] npm cache"))
        XCTAssertNil(CleanupScript.progress(in: "[2/5]npm cache"))
        XCTAssertNil(CleanupScript.progress(in: "[2/5]"))
    }

    func testRunScriptRunsLocally() throws {
        let host = try Self.sh("/bin/hostname", input: "").out.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = ["a", "b"].map { dir.appendingPathComponent($0) }
        for f in files { try Data("x".utf8).write(to: f) }
        func result(_ hostname: String) -> DiskScanResult {
            DiskScanResult(root: "/", os: "darwin", hostname: hostname, startedTs: "2026-10-15T09:12:00Z",
                           scannedBytes: 2, tree: DiskNode(n: "/", b: 2),
                           recs: files.enumerated().map { i, f in
                               DiskRec(id: "r\(i)", group: .safe, label: f.lastPathComponent, path: f.path, bytes: 1,
                                       cmd: DiskRecCmd(sh: ["rm -rf -- " + CleanupScript.shQuote(f.path)]))
                           })
        }

        let wrong = CleanupScript(result: result(host + "-other"), selected: ["r0", "r1"], mode: .run(local: true))
        let w = try Self.sh("/bin/sh", ["-s"], input: wrong.text)
        XCTAssertEqual(w.code, 1)
        XCTAssertTrue(w.out.contains("wrong host: this script is for"))
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        let right = CleanupScript(result: result(host), selected: ["r0", "r1"], mode: .run(local: true))
        let r = try Self.sh("/bin/sh", ["-s"], input: right.text)
        XCTAssertEqual(r.code, 0, r.out)
        XCTAssertTrue(r.out.contains("[1/2] a\n[2/2] b"))
        XCTAssertFalse(files.contains { FileManager.default.fileExists(atPath: $0.path) })
    }

    private static func sh(_ exe: String, _ args: [String] = [], input: String) throws -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        try p.run()
        inPipe.fileHandleForWriting.write(Data(input.utf8))
        try inPipe.fileHandleForWriting.close()
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: out, as: UTF8.self))
    }

    private func assertBashParses(_ script: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tt-cleanup-\(UUID().uuidString).sh")
        try script.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-n", url.path]
        let err = Pipe()
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(p.terminationStatus, 0, "bash -n: \(msg)", file: file, line: line)
    }
}
