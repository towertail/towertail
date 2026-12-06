import CoreGraphics
import Foundation

/// One on-screen window.
struct WindowInfo: Sendable, Equatable, Identifiable {
    let id: UInt32
    let ownerPID: Int32
    let ownerName: String
    /// Nil without Screen Recording.
    let title: String?
    /// Global points. The origin is the top-left of the main display.
    let bounds: CGRect
    let layer: Int
    /// 0 is the front.
    let order: Int
}

/// The dirty rects of one frame, in capture pixels.
struct DirtyFrame: Sendable, Equatable {
    let at: TimeInterval
    let rects: [CGRect]
}

struct CaptureResult: Sendable, Equatable {
    let frames: [DirtyFrame]
    /// All frames, also the idle ones.
    let frameCount: Int
    let duration: TimeInterval
    /// The captured display in points.
    let display: CGRect
    /// The size of the stream output in pixels.
    let pixelSize: CGSize
    /// Real pixels of the display for one point.
    var backingScale: Double = 1
}

struct WindowActivity: Sendable, Equatable {
    let window: WindowInfo
    /// Changed area in points, added over all frames.
    var changedPoints: Double
    var framesChanged: Int

    var area: Double { Double(window.bounds.width * window.bounds.height) }

    func fps(duration: TimeInterval) -> Double {
        duration > 0 ? Double(framesChanged) / duration : 0
    }

    /// Average changed part of the window in a frame, in percent.
    func changedPct(frames: Int) -> Double {
        guard frames > 0, area > 0 else { return 0 }
        return min(100, changedPoints / Double(frames) / area * 100)
    }

    func pointsPerSec(duration: TimeInterval) -> Double {
        duration > 0 ? changedPoints / duration : 0
    }
}

struct WindowTally: Sendable, Equatable {
    var byWindow: [UInt32: WindowActivity]
    /// Changed area that no window holds, in points.
    var desktopPoints: Double
    let frameCount: Int
    /// Frames with at least one dirty rect.
    let changedFrames: Int
    let duration: TimeInterval
    /// Real pixels for one point.
    let pixelScale: Double

    /// Frames with new content in each second.
    var framesPerSec: Double { duration > 0 ? Double(changedFrames) / duration : 0 }

    var totalPoints: Double { byWindow.values.reduce(desktopPoints) { $0 + $1.changedPoints } }

    var changedMpxPerSec: Double {
        duration > 0 ? totalPoints * pixelScale * pixelScale / 1_000_000 / duration : 0
    }
}

/// Gives the changed area of each frame to the window on top.
struct DirtyRectMapper: Sendable {
    private let windows: [WindowInfo]
    private let byID: [UInt32: WindowInfo]
    private let cell: CGFloat

    init(windows: [WindowInfo], cell: CGFloat = 16) {
        self.windows = windows.sorted { $0.order < $1.order }
        byID = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.cell = max(cell, 1)
    }

    func tally(_ c: CaptureResult) -> WindowTally {
        var byWindow: [UInt32: WindowActivity] = [:]
        var desktop = 0.0
        var changedFrames = 0
        let sx = c.pixelSize.width > 0 ? c.display.width / c.pixelSize.width : 1
        let sy = c.pixelSize.height > 0 ? c.display.height / c.pixelSize.height : 1

        for frame in c.frames {
            let rects = frame.rects.filter { $0.width > 0 && $0.height > 0 }
            guard !rects.isEmpty else { continue }
            var perWindow: [UInt32: Double] = [:]
            var frameDesktop = 0.0
            for r in rects {
                let rect = CGRect(
                    x: c.display.minX + r.minX * sx, y: c.display.minY + r.minY * sy,
                    width: r.width * sx, height: r.height * sy
                )
                split(rect, into: &perWindow, desktop: &frameDesktop)
            }
            changedFrames += 1
            desktop += frameDesktop
            for (id, area) in perWindow {
                guard let w = byID[id] else { continue }
                var a = byWindow[id] ?? WindowActivity(window: w, changedPoints: 0, framesChanged: 0)
                // Overlapping rects cannot change more than the window.
                a.changedPoints += min(area, a.area)
                a.framesChanged += 1
                byWindow[id] = a
            }
        }
        return WindowTally(
            byWindow: byWindow, desktopPoints: desktop, frameCount: c.frameCount,
            changedFrames: changedFrames, duration: c.duration, pixelScale: c.backingScale
        )
    }

    private func split(_ rect: CGRect, into perWindow: inout [UInt32: Double], desktop: inout Double) {
        guard rect.width > 0, rect.height > 0 else { return }
        var y = rect.minY
        while y < rect.maxY {
            let h = min(cell, rect.maxY - y)
            var x = rect.minX
            while x < rect.maxX {
                let w = min(cell, rect.maxX - x)
                let center = CGPoint(x: x + w / 2, y: y + h / 2)
                if let hit = windows.first(where: { $0.bounds.contains(center) }) {
                    perWindow[hit.id, default: 0] += Double(w * h)
                } else {
                    desktop += Double(w * h)
                }
                x += cell
            }
            y += cell
        }
    }
}

enum BreakdownMode: Sendable { case measured, rough }

struct WindowShare: Identifiable, Sendable, Equatable {
    let window: WindowInfo
    let appPID: Int32
    /// Nil in rough mode.
    let fps: Double?
    let changedPct: Double?
    let share: Double?

    var id: UInt32 { window.id }
}

struct AppShare: Identifiable, Sendable, Equatable {
    /// The pid of the "Other" row.
    static let otherPID: Int32 = -1

    let appPID: Int32
    let name: String
    let windows: [WindowShare]
    /// The most frames that one window of the app changes in a second. Nil in rough mode.
    let fps: Double?
    /// Part of 1.
    let share: Double
    let estimateCPU: Double
    /// CPU % of the GPU and renderer helpers.
    let renderCPU: Double
    let gpuPct: Double?
    let softwareCompositing: Bool

    var id: Int32 { appPID }
    var isOther: Bool { appPID == Self.otherPID }
}

struct BreakdownResult: Sendable, Equatable {
    let at: Date
    let mode: BreakdownMode
    let wsCPU: Double
    let wsGPU: Double?
    let framesPerSec: Double?
    let changedMpxPerSec: Double?
    let apps: [AppShare]
    let windows: [WindowShare]
}

/// Splits the CPU of WindowServer over the apps.
struct WindowServerAttribution {
    private let family: AppFamily
    private let wsCPU: Double
    private let gpu: [Int32: Double]
    private let wsPID: Int32?

    init(family: AppFamily, wsCPU: Double, gpu: [Int32: Double], wsPID: Int32? = nil) {
        self.family = family
        self.wsCPU = wsCPU
        self.gpu = gpu
        self.wsPID = wsPID
    }

    /// Share by changed area. The part with no app is the "Other" row.
    func measured(_ t: WindowTally, at: Date) -> BreakdownResult {
        var points: [Int32: Double] = [:]
        var other = t.desktopPoints
        var rows: [WindowShare] = []
        let total = t.totalPoints
        for a in t.byWindow.values {
            let pid = appPID(of: a.window)
            if pid == AppShare.otherPID { other += a.changedPoints } else { points[pid, default: 0] += a.changedPoints }
            rows.append(WindowShare(
                window: a.window, appPID: pid, fps: a.fps(duration: t.duration),
                changedPct: a.changedPct(frames: a.framesChanged), share: total > 0 ? a.changedPoints / total : 0
            ))
        }
        let base = BreakdownResult(
            at: at, mode: .measured, wsCPU: wsCPU, wsGPU: wsPID.flatMap { gpu[$0] },
            framesPerSec: t.framesPerSec, changedMpxPerSec: t.changedMpxPerSec, apps: [], windows: []
        )
        guard total > 0 else { return base }
        rows.sort { $0.share ?? 0 > $1.share ?? 0 }

        var apps = points.map { pid, p in
            let wins = rows.filter { $0.appPID == pid }
            return makeApp(pid: pid, name: wins.first?.window.ownerName ?? "", share: p / total, windows: wins,
                           fps: wins.compactMap(\.fps).max())
        }
        apps.sort { $0.share != $1.share ? $0.share > $1.share : $0.appPID < $1.appPID }
        if other > 0 {
            apps.append(makeApp(pid: AppShare.otherPID, name: "Other", share: other / total,
                                windows: rows.filter { $0.appPID == AppShare.otherPID }, fps: nil))
        }
        return BreakdownResult(
            at: at, mode: .measured, wsCPU: wsCPU, wsGPU: base.wsGPU, framesPerSec: base.framesPerSec,
            changedMpxPerSec: base.changedMpxPerSec, apps: apps, windows: rows
        )
    }

    /// Share by GPU time and render-helper CPU. The apps are the window owners.
    func rough(windows: [WindowInfo], at: Date) -> BreakdownResult {
        var byApp: [Int32: [WindowInfo]] = [:]
        for w in windows {
            let pid = appPID(of: w)
            if pid != AppShare.otherPID { byApp[pid, default: []].append(w) }
        }
        let weights = byApp.keys.map { ($0, gpuPct(of: $0) + family.renderCPU(of: $0)) }.filter { $0.1 > 0 }
        let total = weights.reduce(0) { $0 + $1.1 }
        var apps: [AppShare] = []
        var rows: [WindowShare] = []
        if total > 0 {
            for (pid, weight) in weights {
                let wins = byApp[pid, default: []]
                    .sorted { $0.order < $1.order }
                    .map { WindowShare(window: $0, appPID: pid, fps: nil, changedPct: nil, share: nil) }
                rows += wins
                apps.append(makeApp(pid: pid, name: wins.first?.window.ownerName ?? "", share: weight / total,
                                    windows: wins, fps: nil))
            }
            apps.sort { $0.share != $1.share ? $0.share > $1.share : $0.appPID < $1.appPID }
        }
        return BreakdownResult(
            at: at, mode: .rough, wsCPU: wsCPU, wsGPU: wsPID.flatMap { gpu[$0] },
            framesPerSec: nil, changedMpxPerSec: nil, apps: apps, windows: rows
        )
    }

    /// The app of a window. The windows of WindowServer itself count as "Other".
    private func appPID(of w: WindowInfo) -> Int32 {
        if w.ownerPID == wsPID { return AppShare.otherPID }
        return family.app(of: w.ownerPID) ?? w.ownerPID
    }

    /// GPU % of all processes of the app.
    private func gpuPct(of app: Int32) -> Double {
        var pids = Set(family.members(of: app).map(\.pid))
        pids.insert(app)
        return pids.reduce(0) { $0 + (gpu[$1] ?? 0) }
    }

    private func makeApp(pid: Int32, name: String, share: Double, windows: [WindowShare], fps: Double?) -> AppShare {
        let isOther = pid == AppShare.otherPID
        return AppShare(
            appPID: pid, name: name, windows: windows, fps: fps, share: share, estimateCPU: wsCPU * share,
            renderCPU: isOther ? 0 : family.renderCPU(of: pid),
            gpuPct: isOther || gpu.isEmpty ? nil : gpuPct(of: pid),
            softwareCompositing: isOther ? false : family.softwareCompositing(pid)
        )
    }
}
