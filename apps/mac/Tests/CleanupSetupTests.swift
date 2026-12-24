import XCTest
@testable import Towertail

/// The setup runs the real installer and lifecycle. Only the SSH session is fake.
@MainActor
final class CleanupSetupTests: XCTestCase {
    private let node = Node(displayName: "mini", kind: .ssh, sshUser: "fritz", sshHost: "mini",
                            cloud: CloudLink(enrolledAt: Date()))
    private var session = FakeSamplerSession()
    private var installer: CloudInstaller!
    private var opened: [URL] = []
    private var allowed = 0

    override func setUp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-setup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("settings.json")
        session = FakeSamplerSession()
        installer = CloudInstaller(
            client: { nil }, nodes: NodeStore(nodes: [node], url: url), settings: ServerSettings(url: url),
            firstSample: { _, _ in nil }, connect: { [session] _ in session })
        reply(trusted: false)
        session.reply("cleanup pair start", #"{"code":"ABC234","expires_ts":"2026-12-24T12:00:00Z"}"#)
        session.reply("cleanup pair wait", #"{"state":"ready","name":"mac","user":"f","fingerprint":"SHA256:Qm4x"}"#)
        session.reply("cleanup pair drop", "{}")
    }

    private func reply(trusted: Bool) {
        let approvers = trusted ? #"[{"name":"mac","fingerprint":"SHA256:Qm4x"}]"# : "[]"
        let report = #"{"v":1,"enabled":true,"approvers":\#(approvers)}"#
        session.reply("cleanup set", report)
        session.reply("cleanup pair accept", report)
    }

    private func model(_ goal: CleanupSetupModel.Goal, recs: [DiskRec] = [],
                       allow: [String] = []) -> CleanupSetupModel {
        CleanupSetupModel(
            node: node, goal: goal, recs: recs, policy: CleanupPolicyReport(enabled: false, allow: allow),
            installer: installer, webURL: URL(string: "https://app.towertail.com")!,
            allowOnServer: { self.allowed += 1 }, open: { self.opened.append($0) })
    }

    /// The sampler commands, without the path of the binary.
    private var commands: [String] {
        session.commands.compactMap { line in
            line.range(of: "towertail-sampler ").map { String(line[$0.upperBound...]) }
        }
    }

    private func rec(_ path: String, group: DiskRecGroup = .safe, elevated: Bool = false) -> DiskRec {
        DiskRec(id: path, group: group, label: path, path: path, bytes: 10, elevated: elevated, cmd: DiskRecCmd())
    }

    func testFoldersComeFromTheHostFileAndTheLastScan() {
        let m = model(.cleanup, recs: [
            rec("~/.gradle"), rec("~/Library/Caches", group: .review), rec("/var/apt", elevated: true),
            rec("Docker images"), rec("/data"),
        ], allow: ["/data"])
        XCTAssertEqual(m.folders.map(\.path), ["/data", "~/.gradle", "~/Library/Caches"])
        XCTAssertEqual(m.folders.map(\.on), [true, true, false])
        XCTAssertEqual(m.folders.first?.bytes, 10)
    }

    func testSetupWritesTheFileThenTrustsTheKeyOnTheyMatch() async {
        let m = model(.cleanup, recs: [rec("~/caches"), rec("/data/it's here")])
        XCTAssertEqual(commands, [], "nothing runs before the approval")

        await m.action.approve()
        XCTAssertEqual(commands, [
            #"cleanup set --enable --allow '~/caches' --allow '/data/it'\''s here'"#,
            "stop", "start", "cleanup pair start",
        ])
        XCTAssertEqual(opened.map(\.absoluteString), ["https://app.towertail.com/cleanup/pair/ABC234"])

        await m.waitForKey()
        XCTAssertEqual(m.pairing, .compare(opened[0], fingerprint: "SHA256:Qm4x"))
        XCTAssertEqual(allowed, 0)

        await m.accept()
        XCTAssertEqual(commands.suffix(3), ["cleanup pair accept SHA256:Qm4x", "stop", "start"])
        XCTAssertEqual(m.pairing, .done(needsAdmin: false))
        XCTAssertEqual(allowed, 1)
        XCTAssertFalse(commands.contains { $0.contains("--stop") })
    }

    func testDifferentNeverPinsTheKey() async {
        let m = model(.cleanup, recs: [rec("~/caches")])
        await m.action.approve()
        await m.waitForKey()

        await m.reject()
        await m.accept()

        XCTAssertEqual(m.pairing, .rejected)
        XCTAssertEqual(commands.last, "cleanup pair drop")
        XCTAssertFalse(commands.contains { $0.hasPrefix("cleanup pair accept") })
        XCTAssertEqual(allowed, 0)
    }

    func testABadCodeOpensNoPage() async {
        for code in ["abc234", "ABC10O", "ABC234/../x", "ABC2345"] {
            session.reply("cleanup pair start", #"{"code":"\#(code)"}"#)
            let m = model(.cleanup, recs: [rec("~/caches")])
            await m.action.approve()
            guard case .failed = m.action.phase else { return XCTFail("\(code): \(m.action.phase)") }
        }
        XCTAssertEqual(opened, [])
    }

    func testWebStopsSendOnlyTheStopSwitch() async {
        reply(trusted: true)
        let m = model(.webStop)

        await m.action.approve()

        XCTAssertEqual(commands, ["cleanup set", "cleanup set --stop", "stop", "start"],
                       "a trusted passkey needs no pairing")
        XCTAssertEqual(m.pairing, .done(needsAdmin: false))
        XCTAssertEqual(allowed, 0)
    }

    func testWebStopsPairBeforeTheSwitch() async {
        let m = model(.webStop)
        await m.action.approve()
        await m.waitForKey()
        XCTAssertFalse(commands.contains { $0.contains("--stop") }, "no passkey yet")

        await m.accept()

        XCTAssertEqual(commands.suffix(3), ["cleanup set --stop", "stop", "start"])
        XCTAssertFalse(commands.contains { $0.contains("--enable") })
    }

    func testAClosedSheetDropsAnOpenPairing() async {
        let m = model(.cleanup, recs: [rec("~/caches")])
        await m.action.approve()
        await m.cancel()
        XCTAssertEqual(commands.last, "cleanup pair drop")
    }
}
