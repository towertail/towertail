import XCTest
@testable import Towertail

final class CleanupScriptTests: XCTestCase {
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
        let s = CleanupScript(result: sample(), selected: ["b", "a"])
        let text = s.text
        XCTAssertEqual(s.totalBytes, 3_000_000_000)
        XCTAssertTrue(s.needsPassword)
        XCTAssertEqual(s.interpreter, #"sh -c 'IFS= read -r TT_PW; eval "$(cat)"'"#)
        XCTAssertTrue(text.hasPrefix("# Towertail runs this script on web-1 over SSH.\n# 2 items, 3.0 GB. Scanned "))
        XCTAssertTrue(text.contains("set -u\n" + #"[ "$(hostname)" = 'web-1' ] || { echo 'wrong host: this script is for web-1'; exit 1; }"#))
        XCTAssertTrue(text.contains("sudo true || exit 77\nrc=0\necho '[1/2] npm cache'\nrm -rf ~/.npm/_cacache || rc=1\n"))
        XCTAssertTrue(text.contains("echo '[2/2] journal'\nsudo journalctl --vacuum-size=200M || rc=1\n"))
        XCTAssertTrue(text.hasSuffix("exit \"$rc\"\n"))
        XCTAssertFalse(text.contains("Remove-Item"))
        try assertBashParses(text)
    }

    func testNoPasswordWithoutAdminItemsOrAsRoot() {
        for s in [CleanupScript(result: sample(), selected: ["a"], local: true),
                  CleanupScript(result: sample(), selected: ["a", "b"], isRoot: true)] {
            XCTAssertFalse(s.needsPassword)
            XCTAssertEqual(s.interpreter, "sh -s")
            XCTAssertFalse(s.text.contains("TT_PW"))
        }
        XCTAssertTrue(CleanupScript(result: sample(), selected: ["a"], local: true)
            .text.hasPrefix("# Towertail runs this script on this Mac.\n"))
    }

    func testBashSyntaxOfFixtureScripts() throws {
        for os in ["linux", "darwin"] {
            let r = try ScanFixtures.result(os)
            let s = CleanupScript(result: r, selected: Set(r.recs.map(\.id)))
            XCTAssertEqual(s.chosen.count, r.recs.count)
            try assertBashParses(s.text)
        }
    }

    func testPowerShellScript() throws {
        let s = CleanupScript(result: sample(os: "windows", host: "DESKTOP-7"), selected: ["a", "b"])
        let text = s.text
        XCTAssertFalse(s.needsPassword)
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s.interpreter, #"powershell -NoProfile -NonInteractive -Command "[Console]::In.ReadToEnd() | Invoke-Expression""#)
        XCTAssertFalse(s.interpreter.contains("$"))
        XCTAssertTrue(text.contains("# Lines marked admin need an elevated PowerShell."))
        XCTAssertTrue(text.contains("  if ([System.Net.Dns]::GetHostName() -ne 'DESKTOP-7') { Write-Host 'wrong host: this script is for DESKTOP-7'; exit 1 }\n  $Error.Clear()\n"))
        XCTAssertTrue(text.contains("  Write-Output '[1/2] npm cache'\n  Remove-Item -Recurse -Force"))
        XCTAssertTrue(text.contains("  Write-Output '[2/2] journal'\n  Clear-RecycleBin -Force\n"))
        XCTAssertTrue(text.hasSuffix("  if ($Error.Count -gt 0) { exit 1 }; exit 0\n}\n"))
        XCTAssertFalse(text.contains("rm -rf"))
        let block = try XCTUnwrap(text.range(of: "& {")).lowerBound
        XCTAssertFalse(text[block...].contains("\n\n"))
    }

    func testQuotesHostWithQuote() throws {
        let text = CleanupScript(result: sample(host: "o'brien"), selected: ["a"]).text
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
        let s = CleanupScript(result: home(os: "linux"), selected: [], mine: ["/home/dev/it's mine", "/opt", "/gone"])
        XCTAssertEqual(s.mine.map(\.path), ["/home/dev/it's mine", "/opt"])
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s.totalBytes, 3_000)
        let text = s.text
        XCTAssertTrue(text.contains("echo '[1/2] ~/it'\\''s mine'\nrm -rf -- \"$HOME\"/'it'\\''s mine' || rc=1\n"))
        XCTAssertTrue(text.contains("echo '[2/2] /opt'\nrm -rf -- '/opt' || rc=1\n"))
        try assertBashParses(text)
    }

    func testUserItemsInPowerShell() {
        let text = CleanupScript(result: home(os: "windows"), selected: [], mine: ["C:\\Users\\dev\\it's mine"]).text
        XCTAssertTrue(text.contains("  Remove-Item -LiteralPath 'C:\\Users\\dev\\it''s mine' -Recurse -Force"))
        XCTAssertFalse(text.contains("admin"))
    }

    func testProgressMarkerParse() {
        XCTAssertEqual(CleanupScript.progress(in: "[2/5] npm cache")?.done, 2)
        XCTAssertEqual(CleanupScript.progress(in: "[2/5] npm cache")?.total, 5)
        XCTAssertNil(CleanupScript.progress(in: "wrong host: this script is for web-1"))
        XCTAssertNil(CleanupScript.progress(in: "[x/5] npm cache"))
        XCTAssertNil(CleanupScript.progress(in: "[2/5]npm cache"))
        XCTAssertNil(CleanupScript.progress(in: "[2/5]"))
    }

    /// Real files in a temporary folder. `sudo` is a fake that reads the
    /// password from stdin and writes its arguments to `sudo.log`.
    func testRunScriptRunsLocally() throws {
        let host = try Self.sh(["-c", "/bin/hostname"], input: "").out.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sudo = dir.appendingPathComponent("sudo")
        try Data("""
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(dir.path)/sudo.log'
        shift 4
        IFS= read -r pw
        [ "$pw" = "s3cr't \\$x" ] || exit 1
        exec "$@"
        """.utf8).write(to: sudo)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sudo.path)
        let plain = dir.appendingPathComponent("plain"), admin = dir.appendingPathComponent("admin")
        let read = dir.appendingPathComponent("stdin")
        for f in [plain, admin] { try Data("x".utf8).write(to: f) }
        let exists = { FileManager.default.fileExists(atPath: $0) }
        func script(_ hostname: String) -> CleanupScript {
            let q = CleanupScript.shQuote
            let result = DiskScanResult(
                root: "/", os: "darwin", hostname: hostname, startedTs: "2026-10-15T09:12:00Z",
                scannedBytes: 2, tree: DiskNode(n: "/", b: 2),
                recs: [
                    DiskRec(id: "a", group: .safe, label: "plain", path: plain.path, bytes: 1,
                            cmd: DiskRecCmd(sh: ["rm -rf -- " + q(plain.path)])),
                    DiskRec(id: "b", group: .safe, label: "admin", path: admin.path, bytes: 1, elevated: true,
                            cmd: DiskRecCmd(sh: ["sudo rm -rf -- " + q(admin.path), "sudo cat > " + q(read.path)])),
                ])
            return CleanupScript(result: result, selected: ["a", "b"], local: true)
        }
        func run(_ s: CleanupScript, password: String) throws -> (code: Int32, out: String) {
            try Self.sh(["-c", CleanupScript.passwordShell], input: "\(password)\n\(s.text)",
                        path: "\(dir.path):/usr/bin:/bin")
        }

        let wrongHost = try run(script(host + "-other"), password: "s3cr't $x")
        XCTAssertEqual(wrongHost.code, 1)
        XCTAssertTrue(wrongHost.out.contains("wrong host: this script is for"))

        let bad = try run(script(host), password: "nope")
        XCTAssertEqual(bad.code, 77)
        XCTAssertTrue(exists(plain.path) && exists(admin.path), "a bad password deletes nothing")

        let good = try run(script(host), password: "s3cr't $x")
        XCTAssertEqual(good.code, 0, good.out)
        XCTAssertTrue(good.out.contains("[1/2] plain\n[2/2] admin"))
        XCTAssertFalse(exists(plain.path) || exists(admin.path))
        XCTAssertEqual(try Data(contentsOf: read), Data(), "the deleted command gets no stdin")
        XCTAssertFalse(try String(contentsOf: dir.appendingPathComponent("sudo.log"), encoding: .utf8).contains("s3cr"))
    }

    private static func sh(_ args: [String], input: String, path: String = "/usr/bin:/bin") throws
        -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = args
        p.environment = ["PATH": path]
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
