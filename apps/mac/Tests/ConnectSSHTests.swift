import XCTest
@testable import Towertail

@MainActor
final class ConnectSSHTests: XCTestCase {
    private let cloud = Node(displayName: "build-7", kind: .cloud, cloud: CloudLink(enrolledAt: Date()))

    private final class Saved {
        var nodes: [Node] = []
        var passwords: [String?] = []
    }

    private func session(machineID: String?) -> FakeSamplerSession {
        let session = FakeSamplerSession()
        let id = machineID.map { ",\"machine_id\":\"\($0)\"" } ?? ""
        session.reply("--once", """
            {"v":1,"ts":"2026-04-20T12:00:00.000Z",
             "host":{"name":"h","os":"linux","arch":"arm64","kernel":"6.6","uptime_s":1,"sampler":"1.0.0+abc"\(id)},
             "cpu":{"pct":1.0,"load_1":0,"load_5":0,"load_15":0,"cores":4},
             "mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"errors":[]}
            """)
        session.reply("hostname", "build-7.local\n")
        return session
    }

    private func model(_ session: FakeSamplerSession, expected: String?, saved: Saved) -> ConnectSSHModel {
        let model = ConnectSSHModel(node: cloud, cloudMachineID: { expected }, save: { node, password in
            saved.nodes.append(node)
            saved.passwords.append(password)
        }, connect: { _, _, onTrust in
            onTrust("SHA256:abc")
            return session
        })
        model.address.user = "ubuntu"
        return model
    }

    func testSameComputerIsSaved() async throws {
        let saved = Saved()
        let model = model(session(machineID: "m1"), expected: "m1", saved: saved)
        model.address.authMethod = .password
        model.address.password = "secret"

        let node = await model.submit()

        XCTAssertEqual(node?.id, cloud.id)
        XCTAssertEqual(node?.userAtHost, "ubuntu@build-7")
        XCTAssertEqual(node?.knownHostFingerprint, "SHA256:abc")
        XCTAssertEqual(node?.isCloud, true)
        XCTAssertEqual(saved.nodes, [try XCTUnwrap(node)])
        XCTAssertEqual(saved.passwords, ["secret"])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(node), as: UTF8.self).contains("secret"))
    }

    func testDifferentComputerSavesNothing() async {
        let saved = Saved()
        let model = model(session(machineID: "m2"), expected: "m1", saved: saved)

        let node = await model.submit()

        XCTAssertNil(node)
        XCTAssertEqual(model.error?.reason, "This is a different computer")
        XCTAssertNil(model.hostNameToConfirm)
        XCTAssertTrue(saved.nodes.isEmpty)
    }

    func testUnknownMachineIDAsksWithTheHostName() async {
        for (cloudID, hostID) in [(nil, "m1"), ("m1", nil)] as [(String?, String?)] {
            let saved = Saved()
            let model = model(session(machineID: hostID), expected: cloudID, saved: saved)

            let node = await model.submit()
            XCTAssertNil(node)
            XCTAssertEqual(model.hostNameToConfirm, "build-7.local")
            XCTAssertTrue(saved.nodes.isEmpty)

            XCTAssertEqual(model.confirm()?.userAtHost, "ubuntu@build-7")
            XCTAssertEqual(saved.nodes.count, 1)
        }
    }

    func testNewAddressDropsTheSavedHostKey() {
        var node = Node(displayName: "web", kind: .ssh, sshUser: "u", sshHost: "a", knownHostFingerprint: "SHA256:old")
        var address = SSHAddress(node: node)
        address.user = "root"
        XCTAssertEqual(address.applied(to: node).knownHostFingerprint, "SHA256:old")
        address.host = "b"
        node = address.applied(to: node)
        XCTAssertNil(node.knownHostFingerprint)
    }
}
