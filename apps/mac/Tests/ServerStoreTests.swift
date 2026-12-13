import XCTest
@testable import Towertail

@MainActor
final class ServerStoreTests: XCTestCase {
    func testStaleLimit() {
        XCTAssertEqual(ServerStore.staleLimit(pollSeconds: 2), 30)
        XCTAssertEqual(ServerStore.staleLimit(pollSeconds: 5), 30)
        XCTAssertEqual(ServerStore.staleLimit(pollSeconds: 10), 30)
        XCTAssertEqual(ServerStore.staleLimit(pollSeconds: 30), 90)
    }

    func testCheckStaleSkipsDisabledNode() {
        var node = Node(displayName: "h", kind: .ssh, sshUser: "u", sshHost: "h")
        node.enabled = false
        let store = ServerStore(nodeLookup: { _ in node })
        let vm = ServerViewModel(id: node.id, hostname: "h", dnsName: "h", osArch: "x", kind: .ssh)
        vm.everConnected = true
        store.register(vm)
        store.checkStale(now: Date().addingTimeInterval(3600), pollSeconds: { _ in 10 })
        XCTAssertNil(vm.noDataSince)
    }

    func testCloudHostSkipsLocalRules() {
        let cloud = Node(displayName: "c", kind: .cloud)
        let ssh = Node(displayName: "s", kind: .ssh, sshUser: "u", sshHost: "s")
        let store = ServerStore(nodeLookup: { $0 == cloud.id ? cloud : ssh })
        let notifier = ThresholdNotifier(settings: ServerSettings())
        store.notifier = notifier
        for node in [cloud, ssh] {
            store.register(ServerViewModel(id: node.id, hostname: node.displayName, dnsName: node.displayName, osArch: "x", kind: node.kind))
            store.ingest(makeSample(cpuPct: 99, memFrac: 0.1, diskFrac: 0.1), for: node.id)
        }
        XCTAssertFalse(notifier.lastTint.keys.contains { $0.hostId == cloud.id })
        XCTAssertTrue(notifier.lastTint.keys.contains { $0.hostId == ssh.id })
    }

    func testCloudHostIsNotSeededFromSQLite() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tt-seed-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let history = HistoryStore(url: url)
        let cloud = Node(displayName: "c", kind: .ssh, sshUser: "u", sshHost: "c", cloud: CloudLink(enrolledAt: Date()))
        let ssh = Node(displayName: "s", kind: .ssh, sshUser: "u", sshHost: "s")
        let now = Date()
        for id in [cloud.id, ssh.id] {
            history.append(nodeID: id, point: HistoryPoint(t: now.addingTimeInterval(-60), cpu: 0.5, mem: 0.2, disk: 0.3, net: 0, rxMBps: 0, txMBps: 0))
        }
        let store = ServerStore(history: history, nodeLookup: { $0 == cloud.id ? cloud : ssh })
        let cloudVM = ServerViewModel(id: cloud.id, hostname: "c", dnsName: "c", osArch: "x", kind: .ssh)
        let sshVM = ServerViewModel(id: ssh.id, hostname: "s", dnsName: "s", osArch: "x", kind: .ssh)
        store.register(cloudVM)
        store.register(sshVM)
        XCTAssertTrue(cloudVM.cpu.snapshot().isEmpty, "a Cloud host takes no old SQLite rows")
        XCTAssertEqual(sshVM.cpu.snapshot().count, 1)
        XCTAssertTrue(store.loadRange(for: cloud.id, from: now.addingTimeInterval(-600), to: now, maxPoints: 10).isEmpty)
        XCTAssertFalse(store.loadRange(for: ssh.id, from: now.addingTimeInterval(-600), to: now, maxPoints: 10).isEmpty)

        store.ingest(makeSample(cpuPct: 10, memFrac: 0.1, diskFrac: 0.1), for: cloud.id)
        XCTAssertEqual(history.loadRecent(nodeID: cloud.id).count, 1, "a cloud sample writes no local row")
    }
}
