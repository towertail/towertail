import SQLite3
import XCTest
@testable import Towertail

@MainActor
final class HealthStatusTests: XCTestCase {
    private let defaults = MetricThresholds.defaults

    private func sample(health: HealthInfo?, disks: [DiskSample]? = nil, procs: ProcList? = nil) -> Sample {
        Sample(
            v: 1, ts: Date(),
            host: HostInfo(name: "h", os: "linux", arch: "amd64", kernel: "6.6", uptimeS: 1, sampler: "x", machineID: nil),
            cpu: CPUInfo(pct: 10, load1: 0, load5: 0, load15: 0, cores: 4),
            mem: MemInfo(used: 1, total: 10),
            swap: MemInfo(used: 0, total: 0),
            disks: disks,
            procs: procs,
            health: health,
            errors: []
        )
    }

    // MARK: decoding

    func testDecodesHealthSkippedAndInodes() throws {
        let json = """
        {
          "v": 1, "ts": "2026-09-29T10:00:00.000Z",
          "host": { "name": "top", "os": "linux", "arch": "amd64", "kernel": "7.0", "uptime_s": 1, "sampler": "x" },
          "cpu": { "pct": 1, "load_1": 0, "load_5": 0, "load_15": 0, "cores": 8 },
          "mem": { "used": 1, "total": 2 }, "swap": { "used": 0, "total": 0 },
          "disks": [ { "mount": "/", "fs": "ext4", "used": 1, "total": 2, "inodes_used": 90, "inodes_total": 100 } ],
          "procs": { "root": false, "top_n": 20, "total": 34983, "visible": 0, "skipped": true, "items": [] },
          "health": {
            "procs": 34983, "zombies": 33817,
            "zombie_parents": [ { "pid": 2661215, "name": "firebolt", "count": 33817 } ],
            "pids_used": 35500, "pids_max": 232541,
            "files_used": 8928, "files_max": 9223372036854775807,
            "psi": { "cpu_some": 0.01, "mem_some": 0, "mem_full": 0, "io_some": 72.7, "io_full": 66.5 }
          },
          "errors": []
        }
        """.data(using: .utf8)!
        let s = try SampleCodec.decoder().decode(Sample.self, from: json)
        XCTAssertEqual(s.procs?.skipped, true)
        XCTAssertEqual(s.disks?.first?.inodesUsed, 90)
        XCTAssertEqual(s.health?.procs, 34983)
        XCTAssertEqual(s.health?.zombieParents?.first?.name, "firebolt")
        XCTAssertEqual(s.health?.filesMax, Int64.max)
        XCTAssertEqual(s.health?.psi?.ioFull ?? 0, 66.5, accuracy: 0.001)
        XCTAssertNil(s.health?.memPressure)
    }

    func testOldSampleWithoutHealthDecodes() throws {
        let json = """
        {
          "v": 1, "ts": "2026-09-29T10:00:00.000Z",
          "host": { "name": "h", "os": "linux", "arch": "amd64", "kernel": "7.0", "uptime_s": 1, "sampler": "x" },
          "cpu": { "pct": 1, "load_1": 0, "load_5": 0, "load_15": 0, "cores": 8 },
          "mem": { "used": 1, "total": 2 }, "swap": { "used": 0, "total": 0 },
          "disks": [ { "mount": "/", "fs": "ext4", "used": 1, "total": 2 } ],
          "procs": { "root": false, "top_n": 20, "total": 3, "visible": 3, "items": [] },
          "errors": []
        }
        """.data(using: .utf8)!
        let s = try SampleCodec.decoder().decode(Sample.self, from: json)
        XCTAssertNil(s.health)
        XCTAssertNil(s.procs?.skipped)
        XCTAssertNil(s.disks?.first?.inodesTotal)
    }

    // MARK: rules

    func testQuietHostIsNominal() {
        let h = HealthStatus(info: HealthInfo(procs: 300, zombies: 0), disks: nil, thresholds: defaults)
        XCTAssertEqual(h.tint, .nominal)
        XCTAssertTrue(h.reasons.isEmpty)
        XCTAssertNil(h.summary)
    }

    func testProcessAndZombieLevels() {
        let warn = HealthStatus(info: HealthInfo(procs: 5000, zombies: 200), disks: nil, thresholds: defaults)
        XCTAssertEqual(warn.tint(of: .procs), .warn)
        XCTAssertEqual(warn.tint(of: .zombies), .warn)

        let crit = HealthStatus(
            info: HealthInfo(procs: 34983, zombies: 33817,
                             zombieParents: [ZombieParent(pid: 1, name: "firebolt", count: 33817)]),
            disks: nil, thresholds: defaults)
        XCTAssertEqual(crit.tint, .critical)
        XCTAssertTrue(crit.reasons.contains { $0.signal == .zombies && $0.text.hasSuffix("zombies (firebolt)") })
    }

    func testFixedLimitRules() {
        let info = HealthInfo(
            procs: 10,
            pidsUsed: 95, pidsMax: 100,
            filesUsed: 81, filesMax: 100,
            psi: PSIInfo(cpuSome: 99, memSome: 12, memFull: 1, ioSome: 70, ioFull: 25)
        )
        let disks = [DiskSample(mount: "/data", fs: "ext4", used: 1, total: 2, inodesUsed: 96, inodesTotal: 100)]
        let h = HealthStatus(info: info, disks: disks, thresholds: defaults)
        XCTAssertEqual(h.tint(of: .pids), .critical)
        XCTAssertEqual(h.tint(of: .files), .warn)
        XCTAssertEqual(h.tint(of: .memPressure), .warn)
        XCTAssertEqual(h.tint(of: .ioPressure), .warn)
        XCTAssertEqual(h.tint(of: .inodes), .critical)
        XCTAssertTrue(h.reasons.contains { $0.text == "Inodes 96% on /data" })
        // CPU pressure never sets a tint on its own.
        XCTAssertFalse(h.reasons.contains { $0.text.contains("CPU") })
    }

    func testMemFullIsCriticalAndMacPressureLevels() {
        let linux = HealthStatus(
            info: HealthInfo(procs: 1, psi: PSIInfo(cpuSome: 0, memSome: 50, memFull: 25, ioSome: 0, ioFull: 0)),
            disks: nil, thresholds: defaults)
        XCTAssertEqual(linux.tint(of: .memPressure), .critical)
        XCTAssertEqual(linux.reasons.filter { $0.signal == .memPressure }.count, 1)
    }

    func testCriticalReasonsComeFirstAndSummary() {
        let info = HealthInfo(procs: 6000, pidsUsed: 95, pidsMax: 100)
        let h = HealthStatus(info: info, disks: nil, thresholds: defaults)
        XCTAssertEqual(h.reasons.map(\.tint), [.critical, .warn])
        XCTAssertEqual(h.summary, "PIDs 95% of limit +1 more")
    }

    func testCustomProcessThresholds() {
        var t = defaults
        t.procsWarn = 100
        t.procsCritical = 200
        let h = HealthStatus(info: HealthInfo(procs: 150), disks: nil, thresholds: t)
        XCTAssertEqual(h.tint(of: .procs), .warn)
    }

    // MARK: view model

    func testHealthDrivesHostStateAndSkippedTable() {
        let vm = ServerViewModel(hostname: "h", dnsName: "h", osArch: "x")
        vm.ingest(sample(health: HealthInfo(procs: 300, zombies: 0)))
        XCTAssertEqual(vm.state, .online)
        XCTAssertEqual(vm.procCount.latest?.v, 300)

        let skipped = ProcList(root: false, topN: 20, total: 34983, visible: 0, skipped: true, items: [])
        vm.ingest(sample(health: HealthInfo(procs: 34983, zombies: 33817), procs: skipped))
        XCTAssertEqual(vm.state, .critical)
        XCTAssertEqual(vm.tint(for: .health), .critical)
        XCTAssertEqual(vm.procsSkippedTotal, 34983)
        XCTAssertNil(vm.procs.latest, "skipped samples must not add an empty snapshot")
    }

    func testProcCountFallsBackToProcsTotal() {
        let vm = ServerViewModel(hostname: "h", dnsName: "h", osArch: "x")
        let procs = ProcList(root: false, topN: 20, total: 42, visible: 42, items: [])
        let point = vm.ingest(sample(health: nil, procs: procs))
        XCTAssertEqual(point.procs, 42)
        XCTAssertEqual(vm.health.tint, .nominal)
    }

    // MARK: thresholds

    func testMissingThresholdKeysLoadDefaults() throws {
        let base = #""cpuWarn": 0.7, "cpuCritical": 0.9, "memWarn": 0.7, "memCritical": 0.9, "diskWarn": 0.8, "diskCritical": 0.9"#
        let cases: [(name: String, json: String, check: (Data, String) throws -> Void)] = [
            ("health keys", "{ \(base) }", { json, msg in
                let m = try JSONDecoder().decode(MetricThresholds.self, from: json)
                XCTAssertEqual(m.procsWarn, 5000, msg)
                XCTAssertEqual(m.procsCritical, 20000, msg)
                XCTAssertEqual(m.zombiesWarn, 200, msg)
                XCTAssertEqual(m.zombiesCritical, 2000, msg)
                let p = try JSONDecoder().decode(PersistedThresholds.self, from: json)
                XCTAssertEqual(MetricThresholds(p), m, msg)
            }),
            ("health limits", "{ \(base), \"health\": { \"inodes\": { \"warn\": 0.5, \"critical\": 0.7 } } }", { json, msg in
                let m = try JSONDecoder().decode(MetricThresholds.self, from: json)
                XCTAssertEqual(m.health.inodes, ThresholdPair(warn: 0.5, critical: 0.7), msg)
                XCTAssertEqual(m.health.pids, HealthLimits.defaults.pids, msg)
            }),
            ("mac key", #"{"pids":{"warn":0.5,"critical":0.6},"memPressure":{"warn":11,"critical":22}}"#, { json, msg in
                let h = try JSONDecoder().decode(HealthLimits.self, from: json)
                XCTAssertEqual(h.macMemPressure, ThresholdPair(warn: 80, critical: 90), msg)
                XCTAssertEqual(h.pids, ThresholdPair(warn: 0.5, critical: 0.6), msg)
                XCTAssertEqual(h.memPressure, ThresholdPair(warn: 11, critical: 22), msg)
            }),
        ]
        for c in cases { try c.check(Data(c.json.utf8), c.name) }
    }

    func testThresholdsClampWarnBelowCritical() {
        let m = MetricThresholds(
            cpuWarn: 0.7, cpuCritical: 0.9, memWarn: 0.7, memCritical: 0.9, diskWarn: 0.8, diskCritical: 0.9,
            procsWarn: 0, procsCritical: -5, zombiesWarn: 500, zombiesCritical: 100)
        XCTAssertEqual(m.procsWarn, 1)
        XCTAssertEqual(m.procsCritical, 1)
        XCTAssertEqual(m.zombiesCritical, 500)
    }

    func testEffectiveAppliesOnlyOverriddenMetrics() {
        var global = defaults
        global.procsWarn = 9000
        global.procsCritical = 30000
        global.health.pids = ThresholdPair(warn: 0.5, critical: 0.6)
        let override = ThresholdOverrides(disk: ThresholdPair(warn: 0.9, critical: 0.98),
                                          zombies: ThresholdPair(warn: 10, critical: 20))
        let eff = MetricThresholds.effective(global: global, override: override)
        XCTAssertEqual(eff.cpuWarn, global.cpuWarn)
        XCTAssertEqual(eff.diskWarn, 0.9)
        XCTAssertEqual(eff.diskCritical, 0.98)
        XCTAssertEqual(eff.procsWarn, 9000)
        XCTAssertEqual(eff.zombiesWarn, 10)
        XCTAssertEqual(eff.zombiesCritical, 20)
        XCTAssertEqual(eff.health.pids, global.health.pids)
    }

    func testOverridesApplyToHealthLimits() throws {
        let override = ThresholdOverrides(inodes: ThresholdPair(warn: 0.5, critical: 0.6),
                                          memPressure: ThresholdPair(warn: 30, critical: 50))
        let eff = MetricThresholds.effective(global: defaults, override: override)
        XCTAssertEqual(eff.health.inodes, ThresholdPair(warn: 0.5, critical: 0.6))
        XCTAssertEqual(eff.health.memPressure, ThresholdPair(warn: 30, critical: 50))
        XCTAssertEqual(eff.health.pids, HealthLimits.defaults.pids)

        let data = try JSONEncoder().encode(override)
        XCTAssertEqual(try JSONDecoder().decode(ThresholdOverrides.self, from: data), override)
        XCTAssertEqual(override.overridden, [.inodes, .memPressure])
    }

    func testLegacyCustomThresholdsMigrateToOverrides() throws {
        let json = """
        { "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF", "displayName": "db", "kind": "ssh",
          "customThresholds": { "cpuWarn": 0.5, "cpuCritical": 0.6, "memWarn": 0.5, "memCritical": 0.6,
                                "diskWarn": 0.5, "diskCritical": 0.6, "procsWarn": 1 } }
        """.data(using: .utf8)!
        let node = try JSONDecoder().decode(Node.self, from: json)
        XCTAssertEqual(node.thresholdOverrides?.overridden, [.cpu, .mem, .disk])
        XCTAssertEqual(node.thresholdOverrides?.cpu, ThresholdPair(warn: 0.5, critical: 0.6))

        let again = try JSONDecoder().decode(Node.self, from: JSONEncoder().encode(node))
        XCTAssertEqual(again.thresholdOverrides, node.thresholdOverrides)
    }

    func testEmptyOverridesStoreAsNil() {
        let node = Node(displayName: "a", kind: .local, thresholdOverrides: ThresholdOverrides())
        XCTAssertNil(node.thresholdOverrides)
    }

    func testHealthLimitsDriveReasons() {
        var t = defaults
        t.health.pids = ThresholdPair(warn: 0.1, critical: 0.2)
        let info = HealthInfo(procs: 10, pidsUsed: 15, pidsMax: 100)
        let s = HealthStatus(info: info, disks: nil, thresholds: t)
        XCTAssertEqual(s.tint(of: .pids), .warn)
    }

    func testHealthLimitsDecodeMissingNewKeys() throws {
        let old = #"{"pids":{"warn":0.5,"critical":0.6},"files":{"warn":0.8,"critical":0.95}}"#
        let h = try JSONDecoder().decode(HealthLimits.self, from: Data(old.utf8))
        XCTAssertEqual(h.pids, ThresholdPair(warn: 0.5, critical: 0.6))
        XCTAssertEqual(h.dockerVolumes, ThresholdPair(warn: 50, critical: 200))
        XCTAssertEqual(h.dockerSpace, ThresholdPair(warn: 20e9, critical: 50e9))
        XCTAssertEqual(h.networkMounts, ThresholdPair(warn: 100, critical: 250))
        XCTAssertEqual(h.collectorTimeouts, ThresholdPair(warn: 1, critical: 3))
        XCTAssertEqual(h.sampleTime, ThresholdPair(warn: 5, critical: 10))
        XCTAssertEqual(MetricThresholds.defaults.health.sampleTime, h.sampleTime)

        let set = #"{"dockerVolumes":{"warn":10,"critical":20},"sampleTime":{"warn":2,"critical":4}}"#
        let custom = try JSONDecoder().decode(HealthLimits.self, from: Data(set.utf8))
        XCTAssertEqual(custom.dockerVolumes, ThresholdPair(warn: 10, critical: 20))
        XCTAssertEqual(custom.sampleTime, ThresholdPair(warn: 2, critical: 4))
        XCTAssertEqual(try JSONDecoder().decode(HealthLimits.self, from: JSONEncoder().encode(custom)), custom)

        // The server keys of the overrides and the mutes.
        let o = try JSONDecoder().decode(ThresholdOverrides.self, from: Data(#"{"networkMounts":{"warn":5,"critical":9}}"#.utf8))
        XCTAssertEqual(o.overridden, [.networkMounts])
        XCTAssertEqual(MetricThresholds.effective(global: defaults, override: o).health.networkMounts, ThresholdPair(warn: 5, critical: 9))
        let m = try JSONDecoder().decode(MutedSignals.self, from: Data(#"["collectorTimeouts","dockerSpace"]"#.utf8))
        XCTAssertTrue(m.mutes(HealthStatus.Signal.collectorTimeouts))
        XCTAssertTrue(m.mutes(HealthStatus.Signal.dockerSpace))
        XCTAssertEqual(ThresholdMetric.moreHealth.dropLast(3).suffix(5), [.dockerVolumes, .dockerSpace, .networkMounts, .collectorTimeouts, .sampleTime])
    }

    // MARK: new checks

    private func docker(unused: Int, reclaim: Int64 = 0, error: String? = nil) -> DockerInfo {
        DockerInfo(volumes: unused + 10, volumesUnused: unused, images: 0, imagesUnused: 0, containers: 0,
                   containersStopped: 0, buildCache: 0,
                   reclaimable: DockerBytes(volumes: 0, images: 0, containers: 0, buildCache: 0, total: reclaim),
                   error: error)
    }

    func testDockerVolumesWarnAndCritical() {
        let warn = HealthStatus(info: HealthInfo(procs: 1, docker: docker(unused: 50)), disks: nil, thresholds: defaults)
        XCTAssertEqual(warn.tint(of: .dockerVolumes), .warn)
        XCTAssertTrue(warn.reasons.contains { $0.text == "50 unused Docker volumes" })

        let crit = HealthStatus(info: HealthInfo(procs: 1, docker: docker(unused: 234, reclaim: 63_500_000_000)),
                                disks: nil, thresholds: defaults)
        XCTAssertEqual(crit.tint(of: .dockerVolumes), .critical)
        XCTAssertEqual(crit.tint(of: .dockerSpace), .critical)
        XCTAssertTrue(crit.reasons.contains { $0.text == "Docker space to free 63.5 GB" })
        // Score only: no alert, no host tint, no card line.
        XCTAssertEqual(crit.tint, .nominal)
        XCTAssertEqual(crit.alertTint(muted: .empty), .nominal)
        XCTAssertEqual(crit.alertTint(of: .dockerVolumes, muted: .empty), .nominal)
        XCTAssertTrue(crit.alertReasons.isEmpty)
        XCTAssertTrue(crit.reasons(unmuted: .empty).isEmpty)
        XCTAssertNil(crit.summary)

        let quiet = HealthStatus(info: HealthInfo(procs: 1, docker: docker(unused: 49)), disks: nil, thresholds: defaults)
        XCTAssertEqual(quiet.tint(of: .dockerVolumes), .nominal)
        let failed = HealthStatus(info: HealthInfo(procs: 1, docker: docker(unused: 500, error: "permission denied")),
                                  disks: nil, thresholds: defaults)
        XCTAssertTrue(failed.reasons.isEmpty, "a Docker read error gives no check")
    }

    func testSampleTimeCritical() {
        let info = HealthInfo(procs: 1, sampler: SamplerInfo(sampleMs: 10_400, timeouts10m: 0))
        let h = HealthStatus(info: info, disks: nil, thresholds: defaults)
        XCTAssertEqual(h.tint(of: .sampleTime), .critical)
        XCTAssertEqual(h.reasons.map(\.text), ["Sample took 10.4 s"])
        let ok = HealthStatus(info: HealthInfo(procs: 1, sampler: SamplerInfo(sampleMs: 904, timeouts10m: 0)),
                              disks: nil, thresholds: defaults)
        XCTAssertTrue(ok.reasons.isEmpty)
    }

    func testCollectorTimeoutsText() {
        let one = HealthStatus(
            info: HealthInfo(procs: 1, sampler: SamplerInfo(sampleMs: 900, timeouts10m: 1, timeoutCollectors: ["ports"])),
            disks: nil, thresholds: defaults)
        XCTAssertEqual(one.reasons.first?.text, "1 collector timeouts in 10 min (ports)")
        XCTAssertEqual(one.tint(of: .collectorTimeouts), .warn)
        let three = HealthStatus(
            info: HealthInfo(procs: 1, sampler: SamplerInfo(sampleMs: 900, timeouts10m: 3)),
            disks: nil, thresholds: defaults)
        XCTAssertEqual(three.reasons.first?.text, "3 collector timeouts in 10 min")
        XCTAssertEqual(three.tint(of: .collectorTimeouts), .critical)
        let mounts = HealthStatus(
            info: HealthInfo(procs: 1, mounts: MountInfo(local: 2, network: 282, virtual: 9)),
            disks: nil, thresholds: defaults)
        XCTAssertEqual(mounts.reasons.first?.text, "282 network mounts")
        XCTAssertEqual(mounts.tint(of: .networkMounts), .critical)
    }

    // MARK: history

    func testHistoryRoundTripsProcsAndMigratesOldTable() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("towertail-health-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        // A database from before the procs column existed.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        sqlite3_exec(db, """
            CREATE TABLE samples (node_id TEXT NOT NULL, ts REAL NOT NULL, cpu REAL, mem REAL,
                                  disk REAL, net REAL, rx_mbps REAL, tx_mbps REAL);
            """, nil, nil, nil)
        sqlite3_close(db)

        let store = HistoryStore(url: url)
        let id = UUID()
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        store.append(nodeID: id, point: HistoryPoint(
            t: t, cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil))
        store.append(nodeID: id, point: HistoryPoint(
            t: t.addingTimeInterval(1), cpu: 0.1, mem: nil, disk: nil, net: nil, rxMBps: nil, txMBps: nil, procs: 34983))

        let rows = store.loadRecent(nodeID: id)
        XCTAssertEqual(rows.count, 2)
        XCTAssertNil(rows.first?.procs)
        XCTAssertEqual(rows.last?.procs, 34983)
    }

    // MARK: long-running processes

    private func longProc(_ name: String, cpu: Double = 85, highFor: TimeInterval = 3 * 3600, now: Date) -> LongProc {
        let p = ProcSample(pid: 812, name: name, cpuPct: cpu, rss: 1)
        return LongProc(key: LongProcKey(p), pid: 812, name: name, cmd: nil, cpuPct: cpu,
                        highSince: now.addingTimeInterval(-highFor), startTS: nil)
    }

    func testLongProcReasonTextAndCut() {
        let now = Date()
        let h = HealthStatus(
            info: HealthInfo(procs: 300), disks: nil, thresholds: defaults,
            longProcs: [longProc("OrbStack Helper", now: now), longProc(String(repeating: "x", count: 30), cpu: 62, highFor: 41 * 60, now: now)],
            now: now
        )
        XCTAssertEqual(h.reasons.map(\.signal), [.longProc, .longProc])
        XCTAssertEqual(h.reasons.first?.text, "OrbStack Helper 85% for 3h")
        XCTAssertEqual(h.reasons.last?.text, String(repeating: "x", count: 23) + "… 62% for 41m")
        XCTAssertEqual(h.summary, "OrbStack Helper 85% for 3h +1 more")
        XCTAssertEqual(h.tint, .warn)
        XCTAssertEqual(h.alertTint(muted: .empty), .nominal, "the .health alert window excludes long processes")
    }

    // MARK: macOS memory pressure number

    private func mac(_ pct: Int?, level: Int? = nil, thresholds: MetricThresholds? = nil, criticalOnly: Bool = false) -> HealthStatus {
        HealthStatus(info: HealthInfo(procs: 1, memPressure: level, memPressurePct: pct), disks: nil,
                     thresholds: thresholds ?? defaults, kernelCriticalOnly: criticalOnly)
    }

    func testMacPressureLevels() {
        let cases: [(name: String, pct: Int?, level: Int?, criticalOnly: Bool, tint: ThresholdTint, text: String?)] = [
            ("85% warns", 85, nil, false, .warn, "Memory pressure 85%"),
            ("92% is critical", 92, nil, false, .critical, "Memory pressure 92%"),
            ("number wins over kernel level", 58, 2, false, .nominal, nil),
            ("kernel high warns", nil, 2, false, .warn, "Memory pressure high"),
            ("kernel critical", nil, 4, false, .critical, "Memory pressure critical"),
            ("kernel normal", nil, 1, false, .nominal, nil),
            ("critical-only ignores high", nil, 2, true, .nominal, nil),
            ("critical-only keeps critical", nil, 4, true, .critical, "Memory pressure critical"),
        ]
        for c in cases {
            let h = mac(c.pct, level: c.level, criticalOnly: c.criticalOnly)
            XCTAssertEqual(h.tint, c.tint, c.name)
            XCTAssertEqual(h.tint(of: .memPressure), c.tint, c.name)
            XCTAssertEqual(h.reasons.first?.text, c.text, c.name)
        }
    }

    func testMacPressureOverrideAppliesToNumber() {
        let o = ThresholdOverrides(memPressure: ThresholdPair(warn: 98, critical: 99))
        let t = MetricThresholds.effective(global: defaults, override: o)
        let h = mac(97, level: 4, thresholds: t)
        XCTAssertFalse(h.reasons.contains { $0.signal == .memPressure })
    }

    func testMacNumberKeepsIOPressure() {
        let info = HealthInfo(procs: 1, psi: PSIInfo(cpuSome: 0, memSome: 50, memFull: 50, ioSome: 0, ioFull: 50), memPressurePct: 10)
        let h = HealthStatus(info: info, disks: nil, thresholds: defaults)
        XCTAssertEqual(h.tint(of: .ioPressure), .critical)
        XCTAssertEqual(h.tint(of: .memPressure), .nominal)
    }

    func testOverrideSetsBothPressurePairs() {
        let p = ThresholdPair(warn: 98, critical: 99)
        let t = ThresholdOverrides(memPressure: p).applied(to: .defaults)
        XCTAssertEqual(t.health.memPressure, p)
        XCTAssertEqual(t.health.macMemPressure, p)
    }

    func testPairForHostOS() {
        XCTAssertEqual(defaults.pair(for: .memPressure, hostOS: "darwin"), defaults.health.macMemPressure)
        XCTAssertEqual(defaults.pair(for: .memPressure, hostOS: "linux"), defaults.health.memPressure)
        XCTAssertEqual(defaults.pair(for: .memPressure, hostOS: ""), defaults.health.memPressure)
        for os in ["darwin", "linux", ""] {
            XCTAssertEqual(defaults.pair(for: .cpu, hostOS: os), defaults[.cpu])
        }
    }

    func testAlertTintSkipsMutedSignals() {
        var t = defaults
        t.zombiesWarn = 1
        t.zombiesCritical = 1000
        let h = HealthStatus(info: HealthInfo(procs: 1, zombies: 5, memPressurePct: 95), disks: nil, thresholds: t)
        let muted = MutedSignals([.memPressure])
        XCTAssertEqual(h.alertTint(muted: muted), .warn)
        XCTAssertFalse(h.reasons(unmuted: muted).contains { $0.signal == .memPressure })
        XCTAssertEqual(h.tint, .critical)
        XCTAssertEqual(h.alertTint(of: .memPressure, muted: muted), .nominal)
    }

    // MARK: NFS, panics, runtime

    private func nfsInfo(log: Bool = true, _ sources: [NFSSource]) -> NFSInfo {
        NFSInfo(windowS: 600, log: log, sources: sources)
    }

    func testNFSReasonsUseWorstSource() {
        let nfs = nfsInfo([
            NFSSource(source: "nas01", mountsPerH: 120, resetsPerH: 400),
            NFSSource(source: "OrbStack", mountsPerH: 1408, resetsPerH: 12),
        ])
        let s = HealthStatus(info: HealthInfo(procs: 1, nfs: nfs), disks: nil, thresholds: defaults)
        XCTAssertEqual(s.tint(of: .nfsMounts), .critical)
        XCTAssertEqual(s.tint(of: .nfsResets), .critical)
        XCTAssertTrue(s.reasons.contains { $0.text == "1,408 NFS mounts/h from OrbStack" })
        XCTAssertTrue(s.reasons.contains { $0.text == "400 NFS resets/h from nas01" })

        let noLog = HealthStatus(info: HealthInfo(procs: 1, nfs: nfsInfo(log: false, nfs.sources)), disks: nil, thresholds: defaults)
        XCTAssertEqual(noLog.tint(of: .nfsResets), .nominal)
        XCTAssertEqual(noLog.tint(of: .nfsMounts), .critical)
    }

    func testNFSNotInHealthAlertTint() {
        let nfs = nfsInfo([NFSSource(source: "OrbStack", mountsPerH: 1408, resetsPerH: 1402)])
        let s = HealthStatus(info: HealthInfo(procs: 1, nfs: nfs, crashes: CrashInfo(panics7d: 2)), disks: nil, thresholds: defaults)
        XCTAssertEqual(s.tint, .critical, "the card shows the NFS and panic reasons")
        XCTAssertEqual(s.alertTint(muted: .empty), .nominal, "they have their own alerts")
        XCTAssertEqual(s.alertTint(of: .kernelPanics, muted: .empty), .critical)
        XCTAssertEqual(s.alertTint(of: .kernelPanics, muted: MutedSignals([.kernelPanics])), .nominal)
        XCTAssertTrue(HealthStatus.Signal.nfsMounts.hasOwnAlert)
        XCTAssertFalse(HealthStatus.Signal.dockerSpace.hasOwnAlert)
    }

    func testPanicReason() {
        func status(_ n: Int, error: String? = nil) -> HealthStatus {
            HealthStatus(info: HealthInfo(procs: 1, crashes: CrashInfo(panics7d: n, error: error)), disks: nil, thresholds: defaults)
        }
        XCTAssertEqual(status(0).tint(of: .kernelPanics), .nominal)
        XCTAssertEqual(status(1).tint(of: .kernelPanics), .warn)
        XCTAssertEqual(status(1).reasons.first?.text, "1 kernel panic in 7 days")
        XCTAssertEqual(status(2).tint(of: .kernelPanics), .critical)
        XCTAssertEqual(status(2).reasons.first?.text, "2 kernel panics in 7 days")
        XCTAssertTrue(status(0, error: "no access").reasons.isEmpty)
    }

    func testHealthLimitsDecodeNFSDefaults() throws {
        let h = try JSONDecoder().decode(HealthLimits.self, from: Data(#"{"pids":{"warn":0.5,"critical":0.6}}"#.utf8))
        XCTAssertEqual(h.nfsMounts, ThresholdPair(warn: 100, critical: 500))
        XCTAssertEqual(h.nfsResets, ThresholdPair(warn: 10, critical: 100))
        XCTAssertEqual(h.kernelPanics, ThresholdPair(warn: 1, critical: 2))
        let set = try JSONDecoder().decode(HealthLimits.self, from: Data(#"{"nfsResets":{"warn":5,"critical":50}}"#.utf8))
        XCTAssertEqual(set.nfsResets, ThresholdPair(warn: 5, critical: 50))
        let o = try JSONDecoder().decode(ThresholdOverrides.self, from: Data(#"{"kernelPanics":{"warn":2,"critical":5}}"#.utf8))
        XCTAssertEqual(o.overridden, [.kernelPanics])
        XCTAssertEqual(MetricThresholds.effective(global: defaults, override: o).health.kernelPanics, ThresholdPair(warn: 2, critical: 5))
        let m = try JSONDecoder().decode(MutedSignals.self, from: Data(#"["nfsMounts"]"#.utf8))
        XCTAssertTrue(m.mutes(HealthStatus.Signal.nfsMounts))
        XCTAssertEqual(ThresholdMetric.moreHealth.suffix(3), [.nfsMounts, .nfsResets, .kernelPanics])
        XCTAssertEqual(ThresholdMetric.nfsMounts.unit, "/ h")
    }
}
