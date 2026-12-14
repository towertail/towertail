import XCTest
@testable import Towertail

@MainActor
final class HealthScoreTests: XCTestCase {
    private struct Row: Decodable {
        let value, warn, critical, score: Double
        let tint: String
    }

    private let t = MetricThresholds.defaults

    private func score(
        info: HealthInfo? = nil, cpu: Double? = nil, mem: Double? = nil, disk: Double? = nil,
        longProcs: [LongProc] = [], muted: MutedSignals = .empty
    ) -> HealthScore {
        HealthScore(
            info: info, disks: nil, cpu: cpu, mem: mem, disk: disk,
            longProcs: longProcs, thresholds: t, muted: muted
        )
    }

    private func longProc() -> LongProc {
        let p = ProcSample(pid: 7, name: "node", user: "u", cpuPct: 90, rss: 1, threads: 1, startTS: nil)
        return LongProc(key: LongProcKey(p), pid: 7, name: "node", cmd: nil, cpuPct: 90, highSince: Date(), startTS: nil)
    }

    func testBandsFromFixtureTable() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "health-score-cases", withExtension: "json"))
        let rows = try JSONDecoder().decode([Row].self, from: Data(contentsOf: url))
        XCTAssertFalse(rows.isEmpty)
        for r in rows {
            let s = HealthScore.score(value: r.value, warn: r.warn, critical: r.critical)
            XCTAssertEqual(s, r.score, accuracy: 0.01, "\(r)")
            let tint = HealthScore.tint(score: s)
            XCTAssertEqual("\(tint)", r.tint, "\(r)")
        }
    }

    func testScoreIsWorstPart() {
        let s = score(cpu: 0.5, mem: 0.8, disk: 0.1)
        XCTAssertEqual(s.worst?.check, .mem)
        XCTAssertEqual(s.score, s.parts.map(\.score).min())
        XCTAssertEqual(s.parts.map(\.score), s.parts.map(\.score).sorted())
    }

    func testTintAgreesWithHealthStatus() {
        for procs in [1_000, 4_999, 5_000, 6_000, 19_999, 20_000, 25_000] {
            let info = HealthInfo(procs: procs, zombies: procs / 10)
            let status = HealthStatus(info: info, disks: nil, thresholds: t)
            let s = score(info: info)
            XCTAssertEqual(s.tint, status.tint, "procs \(procs)")
        }
    }

    func testMutedCheckIsSkipped() {
        let loud = score(cpu: 0.95)
        XCTAssertEqual(loud.tint, .critical)
        let quiet = score(cpu: 0.95, muted: MutedSignals([.cpu]))
        XCTAssertTrue(quiet.parts.isEmpty)
        XCTAssertEqual(quiet.score, 100)
    }

    func testLongProcScores70() {
        let s = score(longProcs: [longProc()])
        XCTAssertEqual(s.score, 70)
        XCTAssertEqual(s.tint, .warn)
    }

    func testNewChecksScoreAndMute() {
        let info = HealthInfo(
            procs: 10,
            mounts: MountInfo(local: 2, network: 282, virtual: 9),
            docker: DockerInfo(volumes: 253, volumesUnused: 234, images: 34, imagesUnused: 24, containers: 17,
                               containersStopped: 17, buildCache: 126,
                               reclaimable: DockerBytes(volumes: 0, images: 0, containers: 0, buildCache: 0, total: 63_500_000_000)),
            sampler: SamplerInfo(sampleMs: 900, timeouts10m: 1, timeoutCollectors: ["ports"])
        )
        let s = score(info: info)
        func part(_ sig: HealthStatus.Signal) -> HealthScore.Part? { s.parts.first { $0.check == .signal(sig) } }
        XCTAssertEqual(part(.dockerVolumes)?.score ?? 0, HealthScore.score(value: 234, warn: 50, critical: 200), accuracy: 0.01)
        XCTAssertEqual(part(.dockerSpace)?.score ?? 0, HealthScore.score(value: 63.5e9, warn: 20e9, critical: 50e9), accuracy: 0.01)
        XCTAssertEqual(part(.networkMounts)?.tint, .critical)
        XCTAssertEqual(part(.collectorTimeouts)?.score, 80)
        XCTAssertEqual(part(.sampleTime)?.value ?? 0, 0.9, accuracy: 0.001)
        XCTAssertEqual(part(.sampleTime)?.limit, ThresholdPair(warn: 5, critical: 10))
        XCTAssertEqual(part(.dockerVolumes)?.label, "Unused Docker volumes")
        XCTAssertEqual(s.tint, .critical)

        let muted = score(info: info, muted: MutedSignals([.dockerVolumes, .dockerSpace, .networkMounts, .collectorTimeouts]))
        XCTAssertNil(muted.parts.first { $0.check == .signal(.dockerVolumes) })
        XCTAssertEqual(muted.tint, .nominal)
        XCTAssertNotNil(muted.parts.first { $0.check == .signal(.sampleTime) })
    }

    func testNoPartsScores100() {
        let s = score()
        XCTAssertEqual(s.score, 100)
        XCTAssertEqual(s.tint, .nominal)
        XCTAssertNil(s.worst)
    }

    func testDockerRuntimeIsInfoOnly() {
        let docker = DockerInfo(
            volumes: 0, volumesUnused: 0, images: 0, imagesUnused: 0, containers: 0, containersStopped: 0, buildCache: 0,
            reclaimable: DockerBytes(volumes: 0, images: 0, containers: 0, buildCache: 0, total: 0),
            error: "cannot connect", runtime: DockerRuntime(name: "orbstack", state: "stopped", answers: false)
        )
        let s = score(info: HealthInfo(procs: 1, docker: docker))
        let part = s.parts.first { $0.check == .signal(.dockerRuntime) }
        XCTAssertEqual(part?.score, 100)
        XCTAssertEqual(part?.label, "Docker runtime")
        XCTAssertNil(part?.limit)
        XCTAssertEqual(part?.tint, .nominal)
        XCTAssertNil(HealthStatus.Signal.dockerRuntime.metric)
    }

    func testNFSResetsSkippedWithoutLog() {
        let sources = [NFSSource(source: "OrbStack", mountsPerH: 1408, resetsPerH: 1402)]
        func part(_ sig: HealthStatus.Signal, log: Bool) -> HealthScore.Part? {
            score(info: HealthInfo(procs: 1, nfs: NFSInfo(windowS: 600, log: log, sources: sources)))
                .parts.first { $0.check == .signal(sig) }
        }
        XCTAssertEqual(part(.nfsMounts, log: false)?.tint, .critical)
        XCTAssertNil(part(.nfsResets, log: false))
        XCTAssertEqual(part(.nfsResets, log: true)?.score, 0)
        XCTAssertEqual(part(.nfsResets, log: true)?.label, "NFS resets")
        XCTAssertEqual(part(.nfsResets, log: true)?.limit, ThresholdPair(warn: 10, critical: 100))
    }

    func testKernelPanicsScore() {
        func part(_ n: Int, muted: MutedSignals = .empty) -> HealthScore.Part? {
            score(info: HealthInfo(procs: 1, crashes: CrashInfo(panics7d: n)), muted: muted)
                .parts.first { $0.check == .signal(.kernelPanics) }
        }
        XCTAssertEqual(part(0)?.tint, .nominal)
        XCTAssertEqual(part(1)?.score, 80)
        XCTAssertEqual(part(2)?.score, 40)
        XCTAssertNil(part(2, muted: MutedSignals([.kernelPanics])))
    }
}
