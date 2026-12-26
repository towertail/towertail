import SQLite3
import XCTest
@testable import Towertail

final class HistoryStoreTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("towertail-history-\(UUID().uuidString).sqlite")
    }

    func testAppendAndLoadRecent() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(url: url)
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<5 {
            store.append(nodeID: id, point: HistoryPoint(
                t: t0.addingTimeInterval(Double(i)),
                cpu: Double(i) / 10.0, mem: 0.2, disk: 0.3, net: 0.05,
                rxMBps: 1.0, txMBps: 0.5
            ))
        }

        let loaded = store.loadRecent(nodeID: id)
        XCTAssertEqual(loaded.count, 5)
        XCTAssertEqual(loaded.first?.cpu ?? -1, 0.0, accuracy: 0.0001)
        XCTAssertEqual(loaded.last?.cpu ?? 0, 0.4, accuracy: 0.0001)
    }

    func testAgentSnapshotsRoundTripAndPrune() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(url: url)
        let id = UUID(), other = UUID()
        let list = try XCTUnwrap(AgentFixtures.sample().agents)
        let now = Date()
        store.appendAgents(nodeID: id, t: now.addingTimeInterval(-3 * 3600), list: list)
        store.appendAgents(nodeID: id, t: now.addingTimeInterval(-60), list: list)
        store.appendAgents(nodeID: other, t: now.addingTimeInterval(-30), list: list)
        // This write prunes the 3 h row.
        store.appendAgents(nodeID: id, t: now, list: list)

        let rows = store.loadRecentAgents(nodeID: id)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.list, list, "the block round-trips with dates and optional keys")
        XCTAssertLessThan(try XCTUnwrap(rows.first).t, try XCTUnwrap(rows.last).t)
        XCTAssertEqual(store.loadRecentAgents(nodeID: other).count, 1)
    }

    func testSeparateNodesDoNotCollide() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(url: url)
        let a = UUID(), b = UUID()
        let t = Date()
        store.append(nodeID: a, point: HistoryPoint(t: t, cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil))
        store.append(nodeID: b, point: HistoryPoint(t: t, cpu: 0.9, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil))

        let la = store.loadRecent(nodeID: a)
        let lb = store.loadRecent(nodeID: b)
        XCTAssertEqual(la.count, 1)
        XCTAssertEqual(lb.count, 1)
        XCTAssertEqual(la.first?.cpu ?? 0, 0.1, accuracy: 0.0001)
        XCTAssertEqual(lb.first?.cpu ?? 0, 0.9, accuracy: 0.0001)
    }

    func testOldSamplesArePruned() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(url: url)
        let live = UUID(), silent = UUID()
        let now = Date()
        func add(_ id: UUID, daysAgo: Double) {
            store.append(nodeID: id, point: HistoryPoint(
                t: now.addingTimeInterval(-daysAgo * 86_400), cpu: daysAgo, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil))
        }
        add(live, daysAgo: 31)
        add(live, daysAgo: 29)
        XCTAssertEqual(store.loadRecent(nodeID: live).count, 2, "a write prunes rows 30 days older than itself")
        add(live, daysAgo: -400)
        add(live, daysAgo: 0)
        XCTAssertEqual(store.loadRecent(nodeID: live).compactMap(\.cpu), [29, 0, -400], "a host clock that is ahead deletes no good rows")

        // A host with no more writes, and a file that is mostly old rows.
        add(silent, daysAgo: 40)
        add(silent, daysAgo: 20)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        sqlite3_busy_timeout(db, 5000)
        XCTAssertEqual(store.loadRecent(nodeID: silent).count, 2)
        let old = "INSERT INTO proc_snapshots VALUES ('\(silent.uuidString)', 1700000000, 0, zeroblob(300 << 20));"
        XCTAssertEqual(sqlite3_exec(db, old, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        store.removeOldRows()
        func size() throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) }
        for _ in 0..<200 where try size() > 1 << 20 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertLessThan(try size(), 1 << 20, "the file system gets the space back")
        XCTAssertEqual(store.loadRecent(nodeID: silent).compactMap(\.cpu), [20])
        XCTAssertEqual(store.loadRecent(nodeID: live).count, 3)
    }

    func testLoadRangeAveragesToMaxPoints() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(url: url)
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<100 {
            store.append(nodeID: id, point: HistoryPoint(
                t: t0.addingTimeInterval(Double(i)), cpu: Double(i) / 100, mem: 0.2, disk: 0.3, net: nil,
                rxMBps: nil, txMBps: nil, score: Double(i), load: 2
            ))
        }

        let pts = store.loadRange(nodeID: id, from: t0, to: t0.addingTimeInterval(100), maxPoints: 10)
        XCTAssertEqual(pts.count, 10)
        XCTAssertEqual(pts[0].cpu ?? -1, 0.045, accuracy: 0.001)
        XCTAssertEqual(pts[9].score ?? -1, 94.5, accuracy: 0.01)
        XCTAssertEqual(pts[3].load ?? -1, 2, accuracy: 0.0001)
        XCTAssertEqual(pts.map(\.t), pts.map(\.t).sorted())

        let half = store.loadRange(nodeID: id, from: t0.addingTimeInterval(50), to: t0.addingTimeInterval(100), maxPoints: 5)
        XCTAssertEqual(half.count, 5)
        XCTAssertGreaterThan(half[0].t, t0.addingTimeInterval(49))
        XCTAssertTrue(store.loadRange(nodeID: id, from: t0, to: t0, maxPoints: 5).isEmpty)
        XCTAssertTrue(store.loadRange(nodeID: UUID(), from: t0, to: t0.addingTimeInterval(100), maxPoints: 5).isEmpty)
    }

    func testRecentKeepsScoreAndLoad() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(url: url)
        let id = UUID()
        store.append(nodeID: id, point: HistoryPoint(
            t: Date(), cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil, score: 77, load: 1.25
        ))
        let p = try XCTUnwrap(store.loadRecent(nodeID: id).first)
        XCTAssertEqual(p.score, 77)
        XCTAssertEqual(p.load, 1.25)
    }

    func testMigrationAddsScoreAndLoadColumns() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        // A store of an older version: no procs, health_score or load_1 column.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let old = """
        CREATE TABLE samples (
            node_id TEXT NOT NULL, ts REAL NOT NULL,
            cpu REAL, mem REAL, disk REAL, net REAL, rx_mbps REAL, tx_mbps REAL
        );
        INSERT INTO samples VALUES ('\(UUID().uuidString)', 1700000000, 0.5, 0.5, 0.5, 0, 0, 0);
        """
        XCTAssertEqual(sqlite3_exec(db, old, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let store = HistoryStore(url: url)
        let id = UUID()
        store.append(nodeID: id, point: HistoryPoint(
            t: Date(), cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil, score: 60, load: 3
        ))
        let p = try XCTUnwrap(store.loadRecent(nodeID: id).first)
        XCTAssertEqual(p.score, 60)
        XCTAssertEqual(p.load, 3)
    }

    // MARK: NFS

    func testNFSColumns() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(url: url)
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        store.append(nodeID: id, point: HistoryPoint(
            t: t0, cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil, nfsMounts: 1408, nfsResets: 1402))
        store.append(nodeID: id, point: HistoryPoint(
            t: t0.addingTimeInterval(1), cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil, nfsMounts: 6))

        let rows = store.loadRecent(nodeID: id)
        XCTAssertEqual(rows.first?.nfsMounts, 1408)
        XCTAssertEqual(rows.first?.nfsResets, 1402)
        XCTAssertEqual(rows.last?.nfsMounts, 6)
        XCTAssertNil(rows.last?.nfsResets, "no log gives no reset value")

        let range = store.loadRange(nodeID: id, from: t0, to: t0.addingTimeInterval(10), maxPoints: 1)
        XCTAssertEqual(range.first?.nfsMounts ?? 0, 707, accuracy: 0.01)
        XCTAssertEqual(range.first?.nfsResets, 1402)
    }

    func testNFSColumnsAddedToOldDatabase() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        sqlite3_open(url.path, &db)
        sqlite3_exec(db, """
            CREATE TABLE samples (node_id TEXT NOT NULL, ts REAL NOT NULL, cpu REAL, mem REAL,
                                  disk REAL, net REAL, rx_mbps REAL, tx_mbps REAL);
            """, nil, nil, nil)
        sqlite3_close(db)
        let store = HistoryStore(url: url)
        let id = UUID()
        store.append(nodeID: id, point: HistoryPoint(
            t: Date(), cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil, nfsMounts: 5))
        XCTAssertEqual(store.loadRecent(nodeID: id).first?.nfsMounts, 5)
    }

    func testNFSSpanBeforePanic() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(url: url)
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        func add(_ sec: Double, _ mounts: Double?) {
            store.append(nodeID: id, point: HistoryPoint(
                t: t0.addingTimeInterval(sec), cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil, nfsMounts: mounts))
        }
        add(0, 0)
        for s in stride(from: 30.0, through: 300, by: 30) { add(s, 1400) }
        add(330, 20)
        let panic = t0.addingTimeInterval(400)

        let span = try XCTUnwrap(store.nfsSpan(nodeID: id, before: panic, warn: 100))
        XCTAssertEqual(span.start, t0.addingTimeInterval(30))
        XCTAssertEqual(span.end, t0.addingTimeInterval(300))
        XCTAssertNil(store.nfsSpan(nodeID: id, before: t0.addingTimeInterval(1200), warn: 100), "ended more than 10 min before")
        XCTAssertNil(store.nfsSpan(nodeID: id, before: panic, warn: 2000))
        XCTAssertNil(store.nfsSpan(nodeID: UUID(), before: panic, warn: 100))
    }
}

final class SettingsMigrationTests: XCTestCase {
    func testLegacyPollingFieldMigratesToBothKinds() throws {
        let legacyJSON = """
        {
            "nodes": [],
            "thresholds": {
                "cpuWarn": 0.75, "cpuCritical": 0.9,
                "memWarn": 0.75, "memCritical": 0.9,
                "diskWarn": 0.85, "diskCritical": 0.95
            },
            "pollingIntervalSeconds": 7,
            "cardDensity": "a",
            "notificationsEnabled": false,
            "notifyWarn": true,
            "notifyCritical": true,
            "notifyDebounceSeconds": 60,
            "launchAtLogin": false
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(PersistedSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.localPollingIntervalSeconds, 7)
        XCTAssertEqual(decoded.sshPollingIntervalSeconds, 7)
    }

    func testNewFieldsTakePrecedenceOverLegacy() throws {
        let json = """
        {
            "nodes": [],
            "thresholds": {
                "cpuWarn": 0.75, "cpuCritical": 0.9,
                "memWarn": 0.75, "memCritical": 0.9,
                "diskWarn": 0.85, "diskCritical": 0.95
            },
            "pollingIntervalSeconds": 7,
            "localPollingIntervalSeconds": 2,
            "sshPollingIntervalSeconds": 10,
            "cardDensity": "a",
            "notificationsEnabled": false,
            "notifyWarn": true,
            "notifyCritical": true,
            "notifyDebounceSeconds": 60,
            "launchAtLogin": false
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(PersistedSettings.self, from: json)
        XCTAssertEqual(decoded.localPollingIntervalSeconds, 2)
        XCTAssertEqual(decoded.sshPollingIntervalSeconds, 10)
    }

    private func autoUpdateFile(_ extra: String) -> Data {
        """
        {
            "nodes": [],
            "thresholds": {
                "cpuWarn": 0.75, "cpuCritical": 0.9,
                "memWarn": 0.75, "memCritical": 0.9,
                "diskWarn": 0.85, "diskCritical": 0.95
            },
            "cardDensity": "a",
            "notificationsEnabled": false,
            "notifyWarn": true,
            "notifyCritical": true,
            "notifyDebounceSeconds": 60,
            \(extra)
            "launchAtLogin": false
        }
        """.data(using: .utf8)!
    }

    func testAutoUpdateIsOnByDefault() {
        XCTAssertTrue(PersistedSettings.defaults.autoUpdateSamplersEnabled)
        XCTAssertFalse(PersistedSettings.defaults.autoUpdateSamplersChosen)
    }

    func testOldAutoUpdateOffWithoutChoiceLoadsOn() throws {
        let data = autoUpdateFile("\"autoUpdateSamplersEnabled\": false,")
        let decoded = try JSONDecoder().decode(PersistedSettings.self, from: data)
        XCTAssertTrue(decoded.autoUpdateSamplersEnabled)
        XCTAssertFalse(decoded.autoUpdateSamplersChosen)
    }

    func testChosenAutoUpdateOffStaysOff() throws {
        let data = autoUpdateFile("\"autoUpdateSamplersEnabled\": false, \"autoUpdateSamplersChosen\": true,")
        let decoded = try JSONDecoder().decode(PersistedSettings.self, from: data)
        XCTAssertFalse(decoded.autoUpdateSamplersEnabled)
        XCTAssertTrue(decoded.autoUpdateSamplersChosen)
    }

    @MainActor
    func testToggleOffIsKeptOnDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tt-autoupdate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        var old = PersistedSettings.defaults
        old.autoUpdateSamplersEnabled = false
        XCTAssertTrue(SettingsPersistence.save(old, to: url))
        let settings = ServerSettings(url: url)
        XCTAssertTrue(settings.autoUpdateSamplersEnabled)

        settings.autoUpdateSamplersEnabled = false
        settings.autoUpdateSamplersChosen = true
        settings.persist()
        XCTAssertFalse(ServerSettings(url: url).autoUpdateSamplersEnabled)
    }

    func testImportWithoutChoiceTurnsAutoUpdateOn() {
        var source = PersistedSettings.defaults
        source.autoUpdateSamplersEnabled = false
        var export = SettingsExport.from(source)
        export.general.autoUpdateSamplersChosen = nil
        var base = PersistedSettings.defaults
        base.autoUpdateSamplersEnabled = false
        base.autoUpdateSamplersChosen = true
        let (merged, _) = SettingsTransfer.apply(export, to: base, selection: .allDefaults)
        XCTAssertTrue(merged.autoUpdateSamplersEnabled)
        XCTAssertFalse(merged.autoUpdateSamplersChosen)

        source.autoUpdateSamplersChosen = true
        let (kept, _) = SettingsTransfer.apply(SettingsExport.from(source), to: PersistedSettings.defaults, selection: .allDefaults)
        XCTAssertFalse(kept.autoUpdateSamplersEnabled)
        XCTAssertTrue(kept.autoUpdateSamplersChosen)
    }
}
