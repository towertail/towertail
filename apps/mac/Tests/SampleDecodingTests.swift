import XCTest
@testable import Towertail

final class SampleDecodingTests: XCTestCase {
    func testDecodesCanonicalSample() throws {
        let json = """
        {
          "v": 1,
          "ts": "2026-04-20T12:00:00.000Z",
          "host": {
            "name": "mbp.local",
            "os": "darwin",
            "arch": "arm64",
            "kernel": "24.6.0",
            "uptime_s": 12345,
            "sampler": "0.1.0+abc",
            "machine_id": "24c63e84-ed40-5734-bf08-72572b9bea7d"
          },
          "cpu": { "pct": 42.5, "load_1": 1.2, "load_5": 1.1, "load_15": 0.9, "cores": 10 },
          "mem":  { "used": 10485760000, "total": 34359738368 },
          "swap": { "used": 0, "total": 0 },
          "disks": [ { "mount": "/", "fs": "apfs", "used": 7e11, "total": 1e12 } ],
          "net":  { "rx_bps": 125000, "tx_bps": 35000, "rx_cum": 44143288101, "tx_cum": 38846186674 },
          "errors": []
        }
        """.data(using: .utf8)!

        let sample = try SampleCodec.decoder().decode(Sample.self, from: json)
        XCTAssertEqual(sample.v, 1)
        XCTAssertEqual(sample.host.name, "mbp.local")
        XCTAssertEqual(sample.host.os, "darwin")
        XCTAssertEqual(sample.host.arch, "arm64")
        XCTAssertEqual(sample.host.uptimeS, 12345)
        XCTAssertEqual(sample.host.machineID, "24c63e84-ed40-5734-bf08-72572b9bea7d")
        XCTAssertEqual(sample.cpu.pct, 42.5, accuracy: 0.0001)
        XCTAssertEqual(sample.cpu.cores, 10)
        XCTAssertEqual(sample.mem.total, 34359738368)
        XCTAssertEqual(sample.disks?.count, 1)
        XCTAssertEqual(sample.disks?.first?.mount, "/")
        XCTAssertEqual(sample.net?.rxBps, 125000)
        XCTAssertEqual(sample.errors, [])
    }

    func testDecodesNDJsonStream() throws {
        let line = """
        {"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6.6","uptime_s":1,"sampler":"x"},"cpu":{"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"errors":[]}
        """
        let blob = ([line, line, line].joined(separator: "\n")).data(using: .utf8)!
        let decoder = SampleCodec.decoder()
        var decoded: [Sample] = []
        for rawLine in blob.split(separator: UInt8(ascii: "\n")) {
            let data = Data(rawLine)
            decoded.append(try decoder.decode(Sample.self, from: data))
        }
        XCTAssertEqual(decoded.count, 3)
        XCTAssertTrue(decoded.allSatisfy { $0.v == 1 })
        XCTAssertNil(decoded.first?.disks)
        XCTAssertNil(decoded.first?.net)
    }

    func testDecodesProcsPayload() throws {
        let json = """
        {
          "v": 1,
          "ts": "2026-04-21T12:00:00.000Z",
          "host": {"name":"h","os":"linux","arch":"arm64","kernel":"6.6","uptime_s":1,"sampler":"x"},
          "cpu": {"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},
          "mem": {"used":1,"total":2},
          "swap": {"used":0,"total":0},
          "procs": {
            "root": false,
            "top_n": 20,
            "total": 312,
            "visible": 7,
            "items": [
              {"pid": 1234, "ppid": 1, "name": "nginx", "cmd": "nginx: master", "user": "root", "cpu_pct": 5.2, "rss": 45678912, "threads": 2, "state": "S"}
            ]
          },
          "errors": []
        }
        """.data(using: .utf8)!
        let sample = try SampleCodec.decoder().decode(Sample.self, from: json)
        XCTAssertNotNil(sample.procs)
        XCTAssertEqual(sample.procs?.root, false)
        XCTAssertEqual(sample.procs?.topN, 20)
        XCTAssertEqual(sample.procs?.total, 312)
        XCTAssertEqual(sample.procs?.items.count, 1)
        let p = sample.procs!.items[0]
        XCTAssertEqual(p.pid, 1234)
        XCTAssertEqual(p.name, "nginx")
        XCTAssertEqual(p.cpuPct, 5.2, accuracy: 0.0001)
        XCTAssertEqual(p.rss, 45_678_912)
        XCTAssertEqual(p.threads, 2)
    }

    func testDecodesDiskIOAndPerProcIO() throws {
        let json = """
        {
          "v": 1,
          "ts": "2026-04-21T12:00:00.000Z",
          "host": {"name":"h","os":"linux","arch":"arm64","kernel":"6.6","uptime_s":1,"sampler":"x"},
          "cpu": {"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},
          "mem": {"used":1,"total":2},
          "swap": {"used":10,"total":100},
          "disk_io": {"read_bps": 4194304, "write_bps": 1048576, "read_cum": 123456789, "write_cum": 98765432},
          "procs": {
            "root": false, "top_n": 20, "total": 2, "visible": 2,
            "items": [
              {"pid": 1, "name": "postgres", "cpu_pct": 1.0, "rss": 100, "read_bytes": 5000, "write_bytes": 2000},
              {"pid": 2, "name": "cron",     "cpu_pct": 0.1, "rss":  50}
            ]
          },
          "errors": []
        }
        """.data(using: .utf8)!
        let sample = try SampleCodec.decoder().decode(Sample.self, from: json)
        XCTAssertEqual(sample.diskIO?.readBps, 4_194_304)
        XCTAssertEqual(sample.diskIO?.writeCum, 98_765_432)
        XCTAssertEqual(sample.swap.used, 10)
        let items = sample.procs?.items ?? []
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].readBytes, 5000)
        XCTAssertEqual(items[0].writeBytes, 2000)
        XCTAssertNil(items[1].readBytes, "omitted read_bytes should decode as nil (no visibility), not 0")
        XCTAssertNil(items[1].writeBytes)
    }

    func testDecodesProcFolderFields() throws {
        let json = """
        {
          "v": 1,
          "ts": "2026-04-21T12:00:00.000Z",
          "host": {"name":"h","os":"linux","arch":"arm64","kernel":"6.6","uptime_s":1,"sampler":"x"},
          "cpu": {"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},
          "mem": {"used":1,"total":2},
          "swap": {"used":0,"total":0},
          "procs": {
            "root": true, "top_n": 20, "total": 2, "visible": 2,
            "items": [
              {"pid": 1, "name": "node", "cpu_pct": 1.0, "rss": 100, "cwd": "/srv/app/web", "repo": "/srv/app",
               "parent": "pm2", "read_bps": 1048576, "write_bps": 262144},
              {"pid": 2, "name": "cron", "cpu_pct": 0.1, "rss": 50}
            ]
          },
          "errors": []
        }
        """.data(using: .utf8)!
        let items = try SampleCodec.decoder().decode(Sample.self, from: json).procs?.items ?? []
        XCTAssertEqual(items[0].cwd, "/srv/app/web")
        XCTAssertEqual(items[0].repo, "/srv/app")
        XCTAssertEqual(items[0].parent, "pm2")
        XCTAssertEqual(items[0].readBps, 1_048_576)
        XCTAssertEqual(items[0].writeBps, 262_144)
        XCTAssertNil(items[1].cwd)
        XCTAssertNil(items[1].readBps, "omitted read_bps means no visibility, not 0")
    }

    func testMissingMachineIDDecodes() throws {
        let json = """
        {"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6.6","uptime_s":1,"sampler":"x"},"cpu":{"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"errors":[]}
        """.data(using: .utf8)!
        let sample = try SampleCodec.decoder().decode(Sample.self, from: json)
        XCTAssertNil(sample.host.machineID)
    }

    /// Decodes the fixture of the pinned sampler release. `scripts/fetch-samplers.sh` puts it in dist/samplers/.
    func testDecodesReleaseFixture() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = repoRoot.appendingPathComponent("dist/samplers/sample-v1.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing \(url.path); run scripts/fetch-samplers.sh")
        }
        let sample = try SampleCodec.decode(Data(contentsOf: url))
        XCTAssertEqual(sample.v, 1)
        XCTAssertEqual(sample.host.name, "db-primary")
        XCTAssertEqual(sample.cpu.cores, 8)
        XCTAssertEqual(sample.disks?.count, 2)
        XCTAssertEqual(sample.diskIO?.devices?.count, 1)
        XCTAssertEqual(sample.procs?.items.count, 2)
        XCTAssertEqual(sample.procs?.items[0].parent, "systemd")
        XCTAssertEqual(sample.procs?.items[0].readBps, 1_048_576)
        XCTAssertEqual(sample.procs?.items[0].writeBps, 262_144)
        XCTAssertEqual(sample.procs?.items[1].cwd, "/srv/app/web")
        XCTAssertEqual(sample.procs?.items[1].repo, "/srv/app")
        XCTAssertEqual(sample.procs?.items[1].parent, "pm2")
        XCTAssertNil(sample.procs?.items[0].gpuPct)
        XCTAssertEqual(sample.procs?.items[1].gpuPct, 3.4)
        XCTAssertEqual(sample.ports?.items.count, 2)
        XCTAssertEqual(sample.health?.zombies, 219)
        XCTAssertEqual(sample.health?.memPressurePct, 58)
        XCTAssertEqual(sample.disks?.first?.volumes, ["/mnt/shared"])
        XCTAssertEqual(sample.health?.docker?.volumesUnused, 4)
        XCTAssertEqual(sample.health?.docker?.reclaimable.total, 26_940_755_742)
        XCTAssertEqual(sample.health?.mounts?.network, 3)
        XCTAssertEqual(sample.health?.mounts?.networkByType?["nfs"], 2)
        XCTAssertEqual(sample.health?.sampler?.sampleMs, 904)
        XCTAssertEqual(sample.health?.sampler?.timeoutCollectors, ["ports"])
        XCTAssertEqual(sample.health?.sampler?.collectors?.map(\.name), ["cpu", "ports", "docker", "nfs_mounts", "nfs_log", "panics"])
        XCTAssertEqual(sample.health?.sampler?.collectors?[1].result, "timeout")
        XCTAssertEqual(sample.skipped?.first?.collector, "ports")
        XCTAssertEqual(sample.skipped?.first?.reason, "timeout")
        XCTAssertEqual(sample.health?.nfs?.sources.first?.source, "OrbStack")
        XCTAssertEqual(sample.health?.nfs?.sources.first?.mountsPerH, 1408)
        XCTAssertEqual(sample.health?.nfs?.sources.first?.resetsPerH, 1402)
        XCTAssertEqual(sample.health?.crashes?.panics7d, 1)
        XCTAssertEqual(sample.health?.crashes?.panics.first?.kext, "com.apple.filesystems.nfs")
        XCTAssertEqual(sample.health?.docker?.runtime?.name, "orbstack")
        XCTAssertEqual(sample.health?.docker?.runtime?.answers, true)
    }

    /// The Cloud brief has an empty `collected_ts` and no collector list. An old sample has no new block.
    func testDecodesHealthBriefPartsAndOldSample() throws {
        let brief = #"{"procs":5,"mounts":{"local":1,"network":0,"virtual":4},"docker":{"collected_ts":"","volumes":2,"volumes_unused":1,"images":0,"images_unused":0,"containers":0,"containers_stopped":0,"build_cache":0,"reclaimable":{"volumes":1,"images":0,"containers":0,"build_cache":0,"total":1}},"sampler":{"sample_ms":1500,"timeouts_10m":0}}"#
        let h = try SampleCodec.decoder().decode(HealthInfo.self, from: Data(brief.utf8))
        XCTAssertEqual(h.docker?.volumesUnused, 1)
        XCTAssertTrue(h.docker?.isRead == true)
        XCTAssertNil(h.sampler?.collectors)
        XCTAssertNil(h.mounts?.networkByType)

        let failed = #"{"procs":5,"docker":{"collected_ts":"2026-04-20T19:04:12.000Z","volumes":0,"volumes_unused":0,"images":0,"images_unused":0,"containers":0,"containers_stopped":0,"build_cache":0,"reclaimable":{"volumes":0,"images":0,"containers":0,"build_cache":0,"total":0},"error":"permission denied"}}"#
        XCTAssertFalse(try SampleCodec.decoder().decode(HealthInfo.self, from: Data(failed.utf8)).docker?.isRead ?? true)

        let old = try SampleCodec.decoder().decode(HealthInfo.self, from: Data(#"{"procs":5}"#.utf8))
        XCTAssertNil(old.docker)
        XCTAssertNil(old.mounts)
        XCTAssertNil(old.sampler)
    }

    func testDecodesAgentsBlock() throws {
        let sample = try AgentFixtures.sample()
        let agents = try XCTUnwrap(sample.agents)
        XCTAssertEqual(agents.total, 36)
        XCTAssertEqual(agents.active, 5)
        XCTAssertEqual(agents.items.count, 5)
        let first = agents.items[0]
        XCTAssertEqual(first.pid, 62092)
        XCTAssertEqual(first.startTS, SampleCodec.parseRFC3339UTC("2026-12-01T14:40:08.000Z"))
        XCTAssertEqual(first.session?.title, "Synthetic session alpha")
        XCTAssertEqual(first.session?.model, "test-model-1")
        XCTAssertEqual(first.primaryDriver?.kind, "orca")
        XCTAssertEqual(first.primaryDriver?.label, "demo-workspace")
        XCTAssertEqual(first.top?.pid, 69924)
        XCTAssertNil(first.parentPid)
        XCTAssertEqual(agents.items[1].parentPid, 62092)
        XCTAssertNil(agents.items[1].session?.title)
        XCTAssertEqual(agents.items[1].displayTitle, "claude 62300")
        XCTAssertEqual(agents.items[3].primaryDriver?.kind, "tmux")
        XCTAssertEqual(agents.items[3].drivers?.first?.label, "deploy from 203.0.113.7")
        XCTAssertNil(agents.over)
        XCTAssertEqual(agents.idle.count, 31)
        XCTAssertEqual(agents.idle.items?.count, 2)
        XCTAssertEqual(agents.idle.items?[0].driver, "orca")
        XCTAssertEqual(agents.idle.items?[1].parentPid, 40001)
        XCTAssertEqual(sample.procs?.items.first { $0.pid == 69924 }?.agentPid, 62092)
        XCTAssertNil(sample.procs?.items.first { $0.pid == 1 }?.agentPid)
    }

    func testSampleWithoutAgentsDecodes() throws {
        let json = """
        {"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6.6","uptime_s":1,"sampler":"x"},"cpu":{"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"procs":{"root":false,"top_n":1,"total":1,"visible":1,"items":[{"pid":5,"name":"a","cpu_pct":1,"rss":2}]},"errors":[]}
        """.data(using: .utf8)!
        let sample = try SampleCodec.decode(json)
        XCTAssertNil(sample.agents)
        XCTAssertNil(sample.procs?.items.first?.agentPid)
    }

    func testProcGPUPctDecodes() throws {
        let json = #"{"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"darwin","arch":"arm64","kernel":"24","uptime_s":1,"sampler":"x"},"cpu":{"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"procs":{"root":false,"top_n":1,"total":1,"visible":1,"items":[{"pid":421,"name":"WindowServer","cpu_pct":9,"rss":2,"gpu_pct":12.5}]},"errors":[]}"#
        let sample = try SampleCodec.decode(Data(json.utf8))
        XCTAssertEqual(sample.procs?.items.first?.gpuPct, 12.5)
    }

    func testProcGPUPctMissingIsNil() throws {
        let json = #"{"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"darwin","arch":"arm64","kernel":"24","uptime_s":1,"sampler":"x"},"cpu":{"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"procs":{"root":false,"top_n":1,"total":1,"visible":1,"items":[{"pid":421,"name":"WindowServer","cpu_pct":9,"rss":2}]},"errors":[]}"#
        let sample = try SampleCodec.decode(Data(json.utf8))
        XCTAssertNil(sample.procs?.items.first?.gpuPct)
    }

    func testAgentNamesAndFields() {
        XCTAssertEqual(AgentNames.agent("gemini"), "Gemini CLI")
        XCTAssertEqual(AgentNames.agent("aider"), "Aider")
        XCTAssertEqual(AgentNames.driver("github_actions"), "GitHub Actions")
        XCTAssertEqual(AgentNames.driver("unknownkind"), "Unknownkind")
        let d = AgentDriver(kind: "ssh", ctx: ["user": "u", "client_ip": "10.0.0.1"])
        XCTAssertEqual(d.fields.map(\.0), ["Client IP", "User"])
        XCTAssertEqual(AgentDriver(kind: "tmux").label, "")
    }

    func testRejectsNewerSchemaVersion() {
        let json = """
        {"v":2,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"linux","arch":"arm64","kernel":"6","uptime_s":1,"sampler":"x"},"cpu":{"pct":0,"load_1":0,"load_5":0,"load_15":0,"cores":1},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"errors":[]}
        """.data(using: .utf8)!
        XCTAssertThrowsError(try SampleCodec.decode(json)) { error in
            guard case DecodingError.dataCorrupted(let ctx) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(ctx.debugDescription.contains("v=2"), ctx.debugDescription)
        }
    }

    func testDecodesMemPressurePct() throws {
        let base = #"{"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"darwin","arch":"arm64","kernel":"24","uptime_s":1,"sampler":"x"},"cpu":{"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0},"health":{"procs":1,"mem_pressure":2HEALTH},"errors":[]}"#
        let with = try SampleCodec.decode(Data(base.replacingOccurrences(of: "HEALTH", with: #","mem_pressure_pct":58"#).utf8))
        XCTAssertEqual(with.health?.memPressurePct, 58)
        let without = try SampleCodec.decode(Data(base.replacingOccurrences(of: "HEALTH", with: "").utf8))
        XCTAssertNil(without.health?.memPressurePct)
        XCTAssertEqual(without.health?.memPressure, 2)
    }

    func testDecodesNFSCrashesRuntime() throws {
        let health = #"""
        ,"health":{"procs":1,
         "docker":{"volumes":1,"volumes_unused":0,"images":1,"images_unused":0,"containers":0,"containers_stopped":0,"build_cache":0,
                   "reclaimable":{"volumes":0,"images":0,"containers":0,"build_cache":0,"total":0},
                   "runtime":{"name":"orbstack","state":"running","socket":"~/.orbstack/run/docker.sock","answers":true}},
         "nfs":{"window_s":600,"log":true,"sources":[
           {"source":"OrbStack","mounts_per_h":1408,"resets_per_h":1402},
           {"source":"nas01","mounts_per_h":0,"resets_per_h":0,"not_responding_per_h":6}]},
         "crashes":{"panics_7d":1,"panics":[
           {"ts":"2026-12-14T06:28:38.000Z","message":"Some one has grabbed a ref 1 state flags = 0x80004700 @nfs_vfsops.c:4912",
            "kext":"com.apple.filesystems.nfs","uptime_s":466590,"os_version":"macOS 15.7.3 (24G419)",
            "incident":"3D5DFC5C-7423-4A6A-9CE6-8245A1FEE2C1","file":"panic-full-2026-12-14-060628.0002.panic"}]}}
        """#
        let base = #"{"v":1,"ts":"2026-04-20T12:00:00Z","host":{"name":"h","os":"darwin","arch":"arm64","kernel":"24","uptime_s":1,"sampler":"x"},"cpu":{"pct":10,"load_1":0,"load_5":0,"load_15":0,"cores":4},"mem":{"used":1,"total":2},"swap":{"used":0,"total":0}HEALTH,"errors":[]}"#
        let sample = try SampleCodec.decode(Data(base.replacingOccurrences(of: "HEALTH", with: health).utf8))
        let h = try XCTUnwrap(sample.health)

        let nfs = try XCTUnwrap(h.nfs)
        XCTAssertEqual(nfs.windowS, 600)
        XCTAssertTrue(nfs.log)
        XCTAssertEqual(nfs.sources.map(\.source), ["OrbStack", "nas01"])
        XCTAssertEqual(nfs.sources[0].mountsPerH, 1408)
        XCTAssertEqual(nfs.sources[0].resetsPerH, 1402)
        XCTAssertNil(nfs.sources[0].notRespondingPerH)
        XCTAssertEqual(nfs.sources[1].notRespondingPerH, 6)
        XCTAssertEqual(nfs.worstMounts, 1408)

        let crashes = try XCTUnwrap(h.crashes)
        XCTAssertEqual(crashes.panics7d, 1)
        XCTAssertTrue(crashes.isRead)
        let panic = try XCTUnwrap(crashes.panics.first)
        XCTAssertEqual(panic.kext, "com.apple.filesystems.nfs")
        XCTAssertEqual(panic.uptimeS, 466_590)
        XCTAssertEqual(panic.incident, "3D5DFC5C-7423-4A6A-9CE6-8245A1FEE2C1")
        XCTAssertEqual(panic.file, "panic-full-2026-12-14-060628.0002.panic")
        XCTAssertTrue(panic.isNFS)
        XCTAssertEqual(panic.date, SampleCodec.parseRFC3339UTC("2026-12-14T06:28:38.000Z"))

        let runtime = try XCTUnwrap(h.docker?.runtime)
        XCTAssertEqual(runtime.title, "OrbStack")
        XCTAssertTrue(runtime.isRunning)
        XCTAssertTrue(runtime.answers)
        XCTAssertEqual(runtime.socket, "~/.orbstack/run/docker.sock")

        let old = try SampleCodec.decode(Data(base.replacingOccurrences(of: "HEALTH", with: #","health":{"procs":1}"#).utf8))
        XCTAssertNil(old.health?.nfs)
        XCTAssertNil(old.health?.crashes)
    }
}
