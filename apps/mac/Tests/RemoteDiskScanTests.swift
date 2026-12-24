import XCTest
@testable import Towertail

/// Remote disk scans against LocalTestServer: real HTTP and WebSocket.
@available(macOS 14.0, *)
@MainActor
final class RemoteDiskScanTests: XCTestCase {
    /// Server side state of the scan job. The handlers read it on the
    /// server queue.
    final class ScanState: @unchecked Sendable {
        struct Fields {
            var job: DiskScanJob
            var startStatus = 202
            var startBody: Data?
            var result: Data?
            var resultHeaders: [String: String] = ["Content-Encoding": "gzip"]
            var jobs: [DiskScanJob] = []
        }

        private let lock = NSLock()
        private var fields: Fields

        init(job: DiskScanJob) { fields = Fields(job: job) }

        var job: DiskScanJob {
            get { with { $0.job } }
            set { with { $0.job = newValue } }
        }

        /// Not reentrant: do not use `job` inside `f`.
        func with<T>(_ f: (inout Fields) -> T) -> T { lock.withLock { f(&fields) } }
    }

    private let token = "scan-token"
    private var server: LocalTestServer!
    private var backend: RemoteBackend!
    private var state: ScanState!
    private var node: Node!
    private var dbURL: URL!

    override func setUp() async throws {
        server = try LocalTestServer(token: token)
        try server.start()
        let nodeID = UUID()
        node = Node(id: nodeID, displayName: "web-1", kind: .ssh, sshUser: "deploy", sshHost: "web-1", allowDiskScan: true)
        state = ScanState(job: DiskScanJob(id: "job-1", nodeId: nodeID.uuidString.lowercased(), state: .queued,
                                           root: "/", createdTs: Date(timeIntervalSince1970: 1_800_000_000)))
        dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("tt-remote-scan-\(UUID().uuidString).sqlite")
        try register()
        backend = RemoteBackend(endpoint: server.baseURL, token: token)
        backend.start()
        try await waitFor { self.backend.nodes.nodes.count == 1 }
        try await waitFor { self.server.hasWebSocketClient }
    }

    override func tearDown() async throws {
        backend?.stop()
        server?.stop()
        if let dbURL { try? FileManager.default.removeItem(at: dbURL) }
    }

    private func register() throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let nodes = try enc.encode([node.toRemote(global: .defaults)])
        server.on("GET", "/v1/nodes") { _ in .json(200, nodes) }
        let settings = try enc.encode(RemoteServerSettings(
            thresholds: .defaults, localPollingIntervalSeconds: 2, sshPollingIntervalSeconds: 10,
            notificationsEnabled: true, notifyWarn: true, notifyCritical: true, notifyDebounceSeconds: 90,
            autoUpdateSamplersEnabled: true, postWakeGraceSeconds: 15))
        server.on("GET", "/v1/settings") { _ in .json(200, settings) }
        let state = self.state!
        let id = node.id.uuidString
        server.on("POST", "/v1/nodes/\(id)/disk-scans") { req in
            state.with { s in
                s.startBody = req.body
                switch s.startStatus {
                case 402:
                    return .json(402, Data(#"{"error":{"code":"plan_limit","message":"incremental scans need a paid plan"}}"#.utf8))
                case 4091:
                    return .json(409, Data(#"{"error":{"code":"sampler_old","message":"incremental scans need sampler 1.11.0 or newer: update the sampler of the host"}}"#.utf8))
                case 403:
                    return .json(403, Data(#"{"error":{"code":"forbidden","message":"disk scans are off for this node"}}"#.utf8))
                case 409:
                    let job = String(decoding: try! JSONEncoder().encode(s.job), as: UTF8.self)
                    return .json(409, Data(#"{"error":{"code":"conflict","message":"a scan runs"},"job":\#(job)}"#.utf8))
                default:
                    return .json(202, try! JSONEncoder().encode(s.job))
                }
            }
        }
        server.on("GET", "/v1/nodes/\(id)/disk-scans") { _ in
            let jobs = state.with { $0.jobs }
            return .json(200, try! JSONEncoder().encode(["jobs": jobs]))
        }
        server.on("GET", "/v1/disk-scans/job-1") { _ in .json(200, try! JSONEncoder().encode(state.job)) }
        server.on("POST", "/v1/disk-scans/job-1/cancel") { _ in
            var j = state.job
            j.cancelRequested = true
            state.job = j
            return .json(200, try! JSONEncoder().encode(j))
        }
        server.on("GET", "/v1/disk-scans/job-1/result") { _ in
            state.with { s in
                guard let r = s.result else { return .json(404, Data(#"{"error":{"code":"not_found","message":"no result"}}"#.utf8)) }
                var resp = LocalTestServer.Response.json(200, r)
                resp.headers = s.resultHeaders
                return resp
            }
        }
    }

    // MARK: Helpers

    /// Collects the events of a scan stream.
    final class Collector {
        var events: [DiskScanEvent] = []
        var error: Error?
        var finished = false
        var task: Task<Void, Never>?
    }

    private func collect(_ stream: AsyncThrowingStream<DiskScanEvent, Error>) -> Collector {
        let c = Collector()
        c.task = Task { @MainActor in
            do {
                for try await e in stream { c.events.append(e) }
            } catch {
                c.error = error
            }
            c.finished = true
        }
        return c
    }

    private func scanner(poll: TimeInterval = 60) throws -> RemoteDiskScanner {
        var s = try XCTUnwrap(backend.diskScanner(for: node) as? RemoteDiskScanner)
        s.pollInterval = poll
        return s
    }

    private func push(_ job: DiskScanJob) {
        state.job = job
        let body = String(decoding: try! JSONEncoder().encode(job), as: UTF8.self)
        server.sendToAllWebSockets(text: #"{"type":"disk_scan_updated","nodeId":"\#(node.id.uuidString.lowercased())","job":\#(body)}"#)
    }

    private func job(_ state: DiskScanJob.State, progress: DiskScanProgress? = nil, error: String = "",
                     resultBytes: Int64 = 0) -> DiskScanJob {
        var j = self.state.job
        j.state = state
        j.progress = progress
        j.error = error
        j.resultBytes = resultBytes
        if state != .queued { j.startedTs = Date(timeIntervalSince1970: 1_800_000_004) }
        if state.isFinal { j.finishedTs = Date(timeIntervalSince1970: 1_800_000_052) }
        return j
    }

    private func gzip(_ data: Data) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        p.arguments = ["-c"]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        try p.run()
        input.fileHandleForWriting.write(data)
        try input.fileHandleForWriting.close()
        let out = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return out
    }

    private func fixtureResult() throws -> (DiskScanResult, Data) {
        let data = try XCTUnwrap(ScanFixtures.lines("linux").last)
        guard case .result(let r) = try DiskScanEvent.decodeLine(data) else { throw XCTSkip("no result line") }
        return (r, data)
    }

    private func states(_ c: Collector) -> [DiskScanJob.State] {
        c.events.compactMap { if case .job(let j) = $0 { return j.state } else { return nil } }
    }

    // MARK: Tests

    func testStartProgressDoneDownloadsResult() async throws {
        let (r, line) = try fixtureResult()
        state.with { $0.result = try! self.gzip(line) }
        let c = collect(try scanner().scan(node: node, request: DiskScanRequest(root: "/")))
        try await waitFor { self.states(c).contains(.queued) }
        let body = try XCTUnwrap(state.with { $0.startBody })
        XCTAssertEqual(try JSONDecoder().decode(DiskScanRequest.self, from: body), DiskScanRequest(root: "/"))

        push(job(.running, progress: DiskScanProgress(files: 10, bytes: 5_000)))
        try await waitFor { self.states(c).contains(.running) }
        let running = c.events.compactMap { if case .job(let j) = $0, j.state == .running { return j } else { return nil } }.first
        XCTAssertEqual(running?.progress?.files, 10)

        push(job(.done, resultBytes: 1_800_000))
        try await waitFor { c.finished }
        XCTAssertNil(c.error)
        XCTAssertEqual(c.events.last, .result(r))
    }

    func testResultWithoutContentEncodingIsDecoded() async throws {
        let (r, line) = try fixtureResult()
        state.with {
            $0.result = try! self.gzip(line)
            $0.resultHeaders = ["Content-Type": "application/octet-stream"]
        }
        state.job = job(.done, resultBytes: 10)
        let c = collect(try scanner().scan(node: node, request: DiskScanRequest(root: "/")))
        try await waitFor { c.finished }
        XCTAssertNil(c.error)
        XCTAssertEqual(c.events.last, .result(r))
    }

    func testDoneWithoutResultFails() async throws {
        state.job = job(.done)
        let c = collect(try scanner().scan(node: node, request: DiskScanRequest()))
        try await waitFor { c.finished }
        XCTAssertEqual(c.error as? DiskScanError, .remote("The server has no result for this scan."))
    }

    func testCancelAsksServer() async throws {
        let c = collect(try scanner().scan(node: node, request: DiskScanRequest()))
        try await waitFor { self.states(c).contains(.queued) }
        push(job(.running))
        try await waitFor { self.states(c).contains(.running) }
        c.task?.cancel()
        try await waitFor { self.server.captured.contains { $0.method == "POST" && $0.path == "/v1/disk-scans/job-1/cancel" } }
        try await waitFor { c.finished }
    }

    func testFailedJobGivesError() async throws {
        let c = collect(try scanner().scan(node: node, request: DiskScanRequest()))
        try await waitFor { self.states(c).contains(.queued) }
        let msg = "disk scans are off on this host: run the sampler with --allow-disk-scan"
        push(job(.failed, error: msg))
        try await waitFor { c.finished }
        XCTAssertEqual(c.error as? DiskScanError, .samplerScanOff)
    }

    func testForbiddenGivesScansOff() async throws {
        state.with { $0.startStatus = 403 }
        let c = collect(try scanner().scan(node: node, request: DiskScanRequest()))
        try await waitFor { c.finished }
        XCTAssertEqual(c.error as? DiskScanError, .scansOff("Disk scans are off for this node."))
    }

    func testConflictFollowsRunningJob() async throws {
        let (r, line) = try fixtureResult()
        state.with { $0.startStatus = 409; $0.result = try! self.gzip(line) }
        state.job = job(.running, progress: DiskScanProgress(files: 3))
        let c = collect(try scanner().scan(node: node, request: DiskScanRequest()))
        try await waitFor { self.states(c).contains(.running) }
        push(job(.done, resultBytes: 100))
        try await waitFor { c.finished }
        XCTAssertNil(c.error)
        XCTAssertEqual(c.events.last, .result(r))
    }

    func testLostWebSocketRefetchesJob() async throws {
        let (r, line) = try fixtureResult()
        state.with { $0.result = try! self.gzip(line) }
        let c = collect(try scanner(poll: 600).scan(node: node, request: DiskScanRequest()))
        try await waitFor { self.states(c).contains(.queued) }
        push(job(.running))
        try await waitFor { self.states(c).contains(.running) }

        server.closeAllWebSockets()
        // The job ends while the client has no WebSocket.
        state.job = job(.done, resultBytes: 100)
        try await waitFor(timeout: 10) { self.server.hasWebSocketClient }
        // The first frame of the new connection starts the refetch.
        server.sendToAllWebSockets(text: #"{"type":"pong"}"#)
        try await waitFor(timeout: 10) { c.finished }
        XCTAssertNil(c.error)
        XCTAssertEqual(c.events.last, .result(r))
    }

    func testPollFindsEndWithoutWebSocket() async throws {
        let c = collect(try scanner(poll: 0.1).scan(node: node, request: DiskScanRequest()))
        try await waitFor { self.states(c).contains(.queued) }
        state.job = job(.cancelled)
        try await waitFor { c.finished }
        XCTAssertEqual(c.events.last, .cancelled)
    }

    // MARK: Model

    func testModelFollowsJobFromOtherDevice() async throws {
        let (r, line) = try fixtureResult()
        let running = job(.running, progress: DiskScanProgress(files: 7))
        state.job = running
        state.with { $0.jobs = [running]; $0.result = try! self.gzip(line) }
        let store = DiskScanStore(url: dbURL)
        let m = DiskUsageModel(node: node, store: store, scanner: try scanner(), scope: "~")
        let attach = Task { await m.attach() }
        defer { attach.cancel() }
        try await waitFor { m.isRunning && m.job?.state == .running }
        XCTAssertEqual(m.scope, "/")
        XCTAssertEqual(m.progress?.files, 7)
        push(job(.done, resultBytes: 100))
        try await waitFor { m.phase == .done }
        XCTAssertEqual(m.result, r)
        XCTAssertEqual(store.latest(nodeID: node.id, scope: "/")?.result, r)
    }

    /// A Cloud host: the model reads the newest result from the server and the store stays empty.
    func testCloudModelReadsNewestResultAndSavesNothing() async throws {
        let (r, line) = try fixtureResult()
        let done = job(.done, resultBytes: 100)
        state.job = done
        state.with { $0.jobs = [done]; $0.result = try! self.gzip(line) }
        let store = DiskScanStore(url: dbURL)
        let m = DiskUsageModel(node: node, store: store, scanner: try scanner(), scope: "/", inCloud: true)
        let attach = Task { await m.attach() }
        defer { attach.cancel() }
        try await waitFor { m.phase == .done }
        XCTAssertEqual(m.result, r)
        XCTAssertEqual(m.record?.finishedAt, done.finishedTs)
        XCTAssertNil(store.latest(nodeID: node.id, scope: "/"))
    }

    func testPlanAndSamplerErrorsOfStart() async throws {
        let store = DiskScanStore(url: dbURL)
        let m = DiskUsageModel(node: node, store: store, scanner: try scanner(), scope: "/", inCloud: true)
        state.with { $0.startStatus = 402 }
        m.start()
        try await waitFor { !m.isRunning }
        XCTAssertEqual(m.phase, .failed("Incremental scans need a paid plan."))

        state.with { $0.startStatus = 4091 }
        m.start()
        try await waitFor { !m.isRunning }
        XCTAssertEqual(m.phase, .failed("This host needs a newer sampler for this."))
        XCTAssertTrue(m.needsNewSampler)
        XCTAssertFalse(m.scansOff)
    }

    func testModelSeesNewJobWhileOpen() async throws {
        let store = DiskScanStore(url: dbURL)
        let m = DiskUsageModel(node: node, store: store, scanner: try scanner(), scope: "/")
        let attach = Task { await m.attach() }
        defer { attach.cancel() }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(m.isRunning)
        push(job(.running))
        try await waitFor { m.isRunning }
        m.cancel()
        try await waitFor { self.server.captured.contains { $0.path == "/v1/disk-scans/job-1/cancel" } }
    }

    func testModelForbiddenAndSamplerOff() async throws {
        let store = DiskScanStore(url: dbURL)
        let m = DiskUsageModel(node: node, store: store, scanner: try scanner(), scope: "/")
        state.with { $0.startStatus = 403 }
        m.start()
        try await waitFor { !m.isRunning }
        XCTAssertTrue(m.scansOff)

        state.with { $0.startStatus = 202 }
        state.job = job(.queued)
        m.start()
        try await waitFor { m.job != nil && m.isRunning }
        XCTAssertFalse(m.scansOff)
        let msg = "disk scans are off on this host: run the sampler with --allow-disk-scan"
        push(job(.failed, error: msg))
        try await waitFor { m.phase == .failed("Disk scans are off on this host.") }
        XCTAssertTrue(m.scansOff)
    }

    // MARK: Wire

    func testNodeAllowDiskScanRoundTrip() throws {
        let json = #"{"id":"\#(UUID().uuidString)","displayName":"a","kind":"ssh","tags":[],"enabled":true,"iconOnWarn":true,"iconOnCritical":true,"notifyOnWarn":true,"notifyOnCritical":true,"favorite":false}"#
        let old = try JSONDecoder().decode(RemoteNode.self, from: Data(json.utf8))
        XCTAssertNil(old.allowDiskScan)
        XCTAssertFalse(Node(remote: old).allowDiskScan)
        var n = Node(remote: old)
        n.allowDiskScan = true
        let out = try JSONSerialization.jsonObject(with: JSONEncoder().encode(n.toRemote(global: .defaults))) as? [String: Any]
        XCTAssertEqual(out?["allowDiskScan"] as? Bool, true)
        let local = try JSONDecoder().decode(Node.self, from: JSONEncoder().encode(n))
        XCTAssertTrue(local.allowDiskScan)
    }

    func testJobModeFields() throws {
        let json = #"{"id":"j1","node_id":"n1","state":"done","root":"/","mode":"incremental","ran":"full","fallback":"no_index","incremental":{"base_ts":"","source":"mtime","dirs_checked":0,"dirs_read":0,"files_checked":0,"fallback":"no_index"}}"#
        let j = try JSONDecoder().decode(DiskScanJob.self, from: Data(json.utf8))
        XCTAssertEqual(j.mode, "incremental")
        XCTAssertEqual(j.ran, "full")
        XCTAssertEqual(j.fallback, "no_index")
        XCTAssertEqual(j.incremental?.fallback, "no_index")
        XCTAssertEqual(try JSONDecoder().decode(DiskScanJob.self, from: JSONEncoder().encode(j)), j)

        let old = try JSONDecoder().decode(DiskScanJob.self, from: Data(#"{"id":"j2","state":"queued"}"#.utf8))
        XCTAssertNil(old.mode)
        XCTAssertNil(old.ran)
        XCTAssertNil(old.fallback)
        XCTAssertNil(old.incremental)
    }

    func testJobOrigin() throws {
        let j = try JSONDecoder().decode(DiskScanJob.self, from: Data(#"{"id":"j1","state":"done","origin":"daily"}"#.utf8))
        XCTAssertEqual(j.origin, "daily")
        XCTAssertEqual(try JSONDecoder().decode(DiskScanJob.self, from: JSONEncoder().encode(j)).origin, "daily")
        XCTAssertNil(try JSONDecoder().decode(DiskScanJob.self, from: Data(#"{"id":"j2","state":"done"}"#.utf8)).origin)
    }

    private static let dailyBody = #"{"on":false,"effective":false,"setting":null,"org_default":true,"hour_utc":3,"plan_ok":true,"scans_allowed":true,"incremental":false,"last":{"id":"j9","node_id":"n1","state":"done","root":"/","origin":"daily","created_ts":"2026-12-10T03:00:01.123456Z"},"next":"2026-12-12T03:00:00.5Z","hint":{"reasons":["disk_full","fast_growth"],"mount":"/","used_ratio":0.92,"growth_24h":20400000000,"days_to_full":4.2}}"#

    func testDailyScanStateDecodes() throws {
        let s = try SampleCodec.decoder().decode(DailyScanState.self, from: Data(Self.dailyBody.utf8))
        XCTAssertFalse(s.on)
        XCTAssertNil(s.setting)
        XCTAssertEqual(s.orgDefault, true)
        XCTAssertTrue(s.orgValue)
        XCTAssertEqual(s.hourUtc, 3)
        XCTAssertEqual(s.last?.origin, "daily")
        XCTAssertEqual(s.next, SampleCodec.parseRFC3339UTC("2026-12-12T03:00:00.5Z"))
        XCTAssertEqual(s.hint?.reasons, ["disk_full", "fast_growth"])
        XCTAssertEqual(s.hint?.usedRatio, 0.92)
        XCTAssertEqual(s.hint?.growth24h, 20_400_000_000)
        XCTAssertEqual(s.hint?.daysToFull, 4.2)

        let bare = #"{"on":true,"effective":true,"setting":true,"org_default":null,"hour_utc":8,"plan_ok":true,"scans_allowed":true,"incremental":true}"#
        let b = try SampleCodec.decoder().decode(DailyScanState.self, from: Data(bare.utf8))
        XCTAssertEqual(b.setting, true)
        XCTAssertNil(b.orgDefault)
        XCTAssertNil(b.hint)
        XCTAssertNil(b.next)
    }

    func testDailyScanRoutes() async throws {
        let id = node.id.uuidString
        let body = Data(Self.dailyBody.utf8)
        server.on("GET", "/v1/nodes/\(id)/daily-scan") { _ in .json(200, body) }
        server.on("PUT", "/v1/nodes/\(id)/daily-scan") { req in
            if String(decoding: req.body, as: UTF8.self).contains("true") {
                return .json(402, Data(#"{"error":{"code":"plan_limit","message":"daily scans need a paid plan"}}"#.utf8))
            }
            return .json(200, body)
        }
        server.on("POST", "/v1/nodes/\(id)/daily-scan/hint") { _ in .empty(204) }
        let client = RemoteClient(config: .init(endpoint: server.baseURL, token: token))

        let s = try await client.dailyScan(nodeId: node.id)
        XCTAssertNotNil(s.hint)

        _ = try await client.setDailyScan(nodeId: node.id, on: nil, hourUtc: nil)
        do {
            _ = try await client.setDailyScan(nodeId: node.id, on: true, hourUtc: 8)
            XCTFail("expected the plan limit")
        } catch let e as DailyScanError {
            XCTAssertEqual(e, .planLimit)
        }
        try await client.dailyScanHint(nodeId: node.id, never: false)
        try await client.dailyScanHint(nodeId: node.id, never: true)

        let puts = server.captured.filter { $0.method == "PUT" && $0.path.hasSuffix("/daily-scan") }
        XCTAssertEqual(puts.count, 2)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: puts[0].body) as? [String: Any])
        XCTAssertTrue(first["on"] is NSNull, "nil sends null: follow the org")
        XCTAssertNil(first["hour_utc"])
        let second = try XCTUnwrap(JSONSerialization.jsonObject(with: puts[1].body) as? [String: Any])
        XCTAssertEqual(second["on"] as? Bool, true)
        XCTAssertEqual(second["hour_utc"] as? Int, 8)
        let hints = server.captured.filter { $0.path.hasSuffix("/daily-scan/hint") }
            .compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: String] }
        XCTAssertEqual(hints.map { $0["action"] }, ["later", "never"])
    }

    /// The diff call sends `path` only for a folder, and maps the error codes.
    func testDiskScanDiffQueryAndErrors() async throws {
        let id = node.id.uuidString
        let body = Data(#"{"from":{"id":"a","node_id":"n","state":"done","root":"/"},"to":{"id":"b","node_id":"n","state":"done","root":"/"},"root":"/","path":"/var","change":5,"entries":[],"truncated":false}"#.utf8)
        server.on("GET", "/v1/nodes/\(id)/disk-scans/diff") { req in
            if req.path.contains("from=none") { return .json(409, Data(#"{"error":{"code":"no_base","message":"no base"}}"#.utf8)) }
            if req.path.contains("from=other") { return .json(422, Data(#"{"error":{"code":"root_mismatch","message":"roots differ"}}"#.utf8)) }
            return .json(200, body)
        }
        let client = RemoteClient(config: .init(endpoint: server.baseURL, token: token))

        _ = try await client.diskScanDiff(nodeId: node.id, from: "previous", to: "b", path: nil, depth: 3)
        let d = try await client.diskScanDiff(nodeId: node.id, from: "a", to: "b", path: "/var/my dir", depth: 3)
        XCTAssertEqual(d.path, "/var")
        let paths = server.captured.filter { $0.path.contains("/disk-scans/diff") }.map(\.path)
        XCTAssertFalse(paths[0].contains("path="))
        XCTAssertTrue(paths[1].contains("path=/var/my%20dir"), paths[1])
        XCTAssertTrue(paths[1].contains("depth=3"))

        do {
            _ = try await client.diskScanDiff(nodeId: node.id, from: "none", to: nil, path: nil, depth: 3)
            XCTFail("expected no_base")
        } catch let e as DiskScanDiffError {
            XCTAssertEqual(e, .noBase)
        }
        do {
            _ = try await client.diskScanDiff(nodeId: node.id, from: "other", to: nil, path: nil, depth: 3)
            XCTFail("expected root_mismatch")
        } catch let e as DiskScanDiffError {
            XCTAssertEqual(e, .rootMismatch)
        }
    }

    func testDailyScanUnavailable() async throws {
        server.on("GET", "/v1/nodes/\(node.id.uuidString)/daily-scan") { _ in
            .json(503, Data(#"{"error":{"code":"unavailable","message":"disk scans are off on this server"}}"#.utf8))
        }
        let client = RemoteClient(config: .init(endpoint: server.baseURL, token: token))
        do {
            _ = try await client.dailyScan(nodeId: node.id)
            XCTFail("expected unavailable")
        } catch let e as DailyScanError {
            XCTAssertEqual(e, .unavailable)
        }
    }

    func testStripSteps() {
        let done = job(.done, resultBytes: 1_800_000)
        let steps = RemoteJobStrip.steps(done)
        XCTAssertEqual(steps.map(\.label), ["Queued", "Sampler picked up", "Scanned", "Result in"])
        XCTAssertTrue(steps.allSatisfy { $0.mark == .done })
        XCTAssertEqual(steps[2].value, UsageText.duration(48_000))
        XCTAssertEqual(steps[3].value, "1.8 MB")
        XCTAssertEqual(RemoteJobStrip.steps(job(.queued)).map(\.mark), [.done, .pending, .pending, .pending])
        XCTAssertEqual(RemoteJobStrip.steps(job(.failed)).last?.label, "Failed")
        XCTAssertEqual(RemoteJobStrip.steps(job(.cancelled)).last?.mark, .failed)
    }
}
