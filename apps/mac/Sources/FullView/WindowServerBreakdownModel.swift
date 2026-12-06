import Foundation
import Observation

/// The rows of the breakdown: apps, or single windows.
enum BreakdownView: String, Hashable, Identifiable, CaseIterable, Sendable {
    case apps, windows

    var id: String { rawValue }
    var displayName: String { self == .apps ? "Apps" : "Windows" }
}

/// Where the model reads the newest process list.
protocol BreakdownProcSource: AnyObject {
    @MainActor var latestProcs: [ProcSample] { get }
}

extension ServerViewModel: BreakdownProcSource {
    var latestProcs: [ProcSample] { procs.latest?.items ?? [] }
}

/// Splits the load of WindowServer over the apps and windows. It runs only while the panel is open.
/// With Screen Recording it measures the changed pixels. Without it, the split is rough.
@MainActor
@Observable
final class WindowServerBreakdownModel {
    private(set) var latest: BreakdownResult?
    /// The results of the last `keep` seconds, oldest first.
    private(set) var history: [BreakdownResult] = []
    private(set) var granted: Bool
    private(set) var error: String?
    var view: BreakdownView = .apps

    @ObservationIgnored private let procs: any BreakdownProcSource
    @ObservationIgnored private let windows: any WindowListing
    @ObservationIgnored private let capture: any ScreenChangeCapturing
    @ObservationIgnored private let gpu: any GPUTimeReading
    @ObservationIgnored private let access: any ScreenRecordingAccess
    @ObservationIgnored private let args: any ProcessArgsReading
    @ObservationIgnored private let period: Duration
    @ObservationIgnored private let burst: Double
    @ObservationIgnored private let keep: TimeInterval
    @ObservationIgnored private let now: () -> Date

    init(
        procs: any BreakdownProcSource, windows: any WindowListing, capture: any ScreenChangeCapturing,
        gpu: any GPUTimeReading, access: any ScreenRecordingAccess, args: any ProcessArgsReading,
        period: Duration = .seconds(30), burst: Double = 2, keep: TimeInterval = 900,
        now: @escaping () -> Date = Date.init
    ) {
        self.procs = procs
        self.windows = windows
        self.capture = capture
        self.gpu = gpu
        self.access = access
        self.args = args
        self.period = period
        self.burst = burst
        self.keep = keep
        self.now = now
        granted = access.isGranted
    }

    static func live(procs: any BreakdownProcSource) -> WindowServerBreakdownModel {
        WindowServerBreakdownModel(
            procs: procs, windows: CGWindowLister(), capture: SCDirtyRectCapture(), gpu: IOKitGPUTimes(),
            access: SystemScreenRecordingAccess(), args: SysctlProcessArgs()
        )
    }

    /// The panel is for WindowServer on this Mac, with data from the app itself.
    static func applies(to ref: ProcessRef, hostKind: NodeKind?, liveSource: LiveSource) -> Bool {
        ref.name == "WindowServer" && hostKind == .local && liveSource == .poll
    }

    /// Runs one cycle after another until the task ends.
    func run() async {
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let start = clock.now
            await cycle()
            let rest = period - (clock.now - start)
            if rest > .zero { try? await Task.sleep(for: rest) } else { await Task.yield() }
        }
    }

    /// One reading: GPU, windows, a burst of capture, GPU again, then the split.
    func cycle() async {
        let before = gpu.read()
        let list = windows.onScreenWindows()
        granted = access.isGranted
        var captured: CaptureResult?
        if granted {
            do {
                captured = try await capture.capture(seconds: burst)
                error = nil
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        } else {
            try? await Task.sleep(for: .seconds(burst))
            error = nil
        }
        guard !Task.isCancelled else { return }
        let after = gpu.read()
        let attribution = makeAttribution(windows: list, gpu: GPUUsage.percents(from: before, to: after))
        let result: BreakdownResult
        if let captured {
            let tally = await Task.detached { DirtyRectMapper(windows: list).tally(captured) }.value
            result = attribution.measured(tally, at: now())
        } else {
            result = attribution.rough(windows: list, at: now())
        }
        latest = result
        history.append(result)
        let cutoff = now().addingTimeInterval(-keep)
        history.removeAll { $0.at < cutoff }
    }

    func requestAccess() {
        _ = access.request()
        granted = access.isGranted
        if !granted { access.openSettings() }
    }

    /// App ids from the biggest to the smallest share, for the colors. "Other" is last.
    var appOrder: [Int32] {
        var total: [Int32: Double] = [:]
        for r in history { for a in r.apps where !a.isOther { total[a.appPID, default: 0] += a.estimateCPU } }
        var order = (latest?.apps ?? []).filter { !$0.isOther }.map(\.appPID)
        order += total.filter { !order.contains($0.key) }.sorted { $0.value > $1.value }.map(\.key)
        return order
    }

    private func makeAttribution(windows list: [WindowInfo], gpu: [Int32: Double]) -> WindowServerAttribution {
        let sample = procs.latestProcs
        let ws = sample.first { $0.name == "WindowServer" }
        var owners: [Int32: String] = [:]
        for w in list where w.ownerPID != ws?.pid { owners[w.ownerPID] = w.ownerName }
        let known = Set(sample.map(\.pid))
        var extra: [Int32: String] = [:]
        for pid in owners.keys where !known.contains(pid) {
            if let a = args.args(of: pid) { extra[pid] = a }
        }
        let family = AppFamily(procs: sample, owners: owners, args: extra)
        return WindowServerAttribution(family: family, wsCPU: ws?.cpuPct ?? 0, gpu: gpu, wsPID: ws?.pid)
    }
}
