import XCTest
@testable import Towertail

@MainActor
final class WindowServerBreakdownModelTests: XCTestCase {
    private final class FakeProcs: BreakdownProcSource {
        var latestProcs: [ProcSample] = [
            ProcSample(pid: 421, ppid: 1, name: "WindowServer", cmd: nil, user: "_ws", cpuPct: 40, rss: 1),
            ProcSample(pid: 100, ppid: 1, name: "Slack", cmd: nil, user: "u", cpuPct: 5, rss: 1),
            ProcSample(pid: 101, ppid: 100, name: "Slack Helper (Renderer)", cmd: nil, user: "u", cpuPct: 10, rss: 1),
        ]
    }

    private struct FakeWindows: WindowListing {
        func onScreenWindows() -> [WindowInfo] {
            [WindowInfo(
                id: 1, ownerPID: 100, ownerName: "Slack", title: nil,
                bounds: CGRect(x: 0, y: 0, width: 160, height: 160), layer: 0, order: 0
            )]
        }
    }

    private final class FakeCapture: ScreenChangeCapturing, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var failure: ScreenCaptureError?
        var callCount: Int { lock.withLock { calls } }

        func capture(seconds: Double) async throws -> CaptureResult {
            lock.withLock { calls += 1 }
            if let failure { throw failure }
            return CaptureResult(
                frames: [DirtyFrame(at: 0.1, rects: [CGRect(x: 0, y: 0, width: 20, height: 20)])],
                frameCount: 3, duration: 2,
                display: CGRect(x: 0, y: 0, width: 1600, height: 1000),
                pixelSize: CGSize(width: 400, height: 250), backingScale: 2
            )
        }
    }

    private struct FakeGPU: GPUTimeReading {
        func read() -> GPUReading { GPUReading(at: Date(), clients: []) }
    }

    private final class FakeAccess: ScreenRecordingAccess, @unchecked Sendable {
        private let lock = NSLock()
        private var granted: Bool
        private var opened = 0
        var grantOnRequest = false

        init(granted: Bool) { self.granted = granted }

        var isGranted: Bool { lock.withLock { granted } }
        var openCount: Int { lock.withLock { opened } }

        func request() -> Bool {
            lock.withLock { granted = granted || grantOnRequest }
            return isGranted
        }

        func openSettings() { lock.withLock { opened += 1 } }
    }

    private struct FakeArgs: ProcessArgsReading {
        func args(of pid: Int32) -> String? { nil }
    }

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func make(
        granted: Bool, capture: FakeCapture = FakeCapture(), keep: TimeInterval = 900,
        now: @escaping () -> Date = Date.init
    ) -> (WindowServerBreakdownModel, FakeCapture, FakeAccess) {
        let access = FakeAccess(granted: granted)
        let model = WindowServerBreakdownModel(
            procs: FakeProcs(), windows: FakeWindows(), capture: capture, gpu: FakeGPU(), access: access,
            args: FakeArgs(), period: .milliseconds(20), burst: 0.01, keep: keep, now: now
        )
        return (model, capture, access)
    }

    func testNotGrantedRunsRough() async {
        let (model, capture, _) = make(granted: false)
        await model.cycle()
        XCTAssertEqual(capture.callCount, 0)
        XCTAssertEqual(model.latest?.mode, .rough)
        XCTAssertFalse(model.granted)
        // Slack has 10 % renderer CPU and no GPU data.
        XCTAssertEqual(model.latest?.apps.map(\.name), ["Slack"])
        XCTAssertEqual(model.latest?.wsCPU, 40)
    }

    func testGrantedRunsMeasured() async {
        let (model, capture, _) = make(granted: true)
        await model.cycle()
        XCTAssertEqual(capture.callCount, 1)
        XCTAssertEqual(model.latest?.mode, .measured)
        XCTAssertEqual(model.latest?.apps.first?.name, "Slack")
        XCTAssertEqual(model.latest?.apps.first?.share ?? 0, 1, accuracy: 0.0001)
        XCTAssertNil(model.error)
    }

    func testCaptureErrorFallsBackToRough() async {
        let capture = FakeCapture()
        capture.failure = .stream("boom")
        let (model, _, _) = make(granted: true, capture: capture)
        await model.cycle()
        XCTAssertEqual(model.latest?.mode, .rough)
        XCTAssertEqual(model.error, "boom")
    }

    func testHistoryKeeps15Minutes() async {
        var clock = t0
        let (model, _, _) = make(granted: false, now: { clock })
        await model.cycle()
        clock = t0.addingTimeInterval(600)
        await model.cycle()
        XCTAssertEqual(model.history.count, 2)
        clock = t0.addingTimeInterval(901)
        await model.cycle()
        XCTAssertEqual(model.history.map(\.at), [t0.addingTimeInterval(600), t0.addingTimeInterval(901)])
    }

    func testRequestAccessOpensSettingsWhenDenied() {
        let (model, _, access) = make(granted: false)
        model.requestAccess()
        XCTAssertEqual(access.openCount, 1)
        XCTAssertFalse(model.granted)

        access.grantOnRequest = true
        model.requestAccess()
        XCTAssertEqual(access.openCount, 1)
        XCTAssertTrue(model.granted)
    }

    func testRunLoopsUntilCancelled() async throws {
        let (model, _, _) = make(granted: false)
        let task = Task { await model.run() }
        try await waitFor { model.history.count >= 2 }
        task.cancel()
        await task.value
    }

    func testAppliesOnlyToLocalWindowServer() {
        func ref(_ name: String) -> ProcessRef { ProcessRef(key: name, pid: 1, name: name, cmd: "") }
        XCTAssertTrue(WindowServerBreakdownModel.applies(to: ref("WindowServer"), hostKind: .local, liveSource: .poll))
        XCTAssertFalse(WindowServerBreakdownModel.applies(to: ref("WindowServer"), hostKind: .ssh, liveSource: .poll))
        XCTAssertFalse(WindowServerBreakdownModel.applies(to: ref("WindowServer"), hostKind: .cloud, liveSource: .poll))
        XCTAssertFalse(WindowServerBreakdownModel.applies(to: ref("WindowServer"), hostKind: .local, liveSource: .cloud))
        XCTAssertFalse(WindowServerBreakdownModel.applies(to: ref("WindowServer"), hostKind: nil, liveSource: .poll))
        XCTAssertFalse(WindowServerBreakdownModel.applies(to: ref("Finder"), hostKind: .local, liveSource: .poll))
    }

    func testFullViewModelKeepsOneBreakdownModel() {
        let full = FullViewModel(context: FullViewContext(hostId: UUID(), metric: .cpu), source: .poll)
        let procs = FakeProcs()
        XCTAssertTrue(full.windowServerBreakdown(procs: procs) === full.windowServerBreakdown(procs: procs))
    }

    func testAppOrderPutsLargestFirstAndOtherOut() async {
        let (model, _, _) = make(granted: false)
        await model.cycle()
        XCTAssertEqual(model.appOrder, [100])
    }
}
