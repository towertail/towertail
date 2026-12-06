import XCTest
@testable import Towertail

final class WindowServerAttributionTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_700_000_000)
    private let wsPID: Int32 = 421

    private func win(_ id: UInt32, pid: Int32, name: String) -> WindowInfo {
        WindowInfo(
            id: id, ownerPID: pid, ownerName: name, title: nil,
            bounds: CGRect(x: 0, y: 0, width: 100, height: 100), layer: 0, order: Int(id)
        )
    }

    private var slackWin: WindowInfo { win(1, pid: 100, name: "Slack") }
    private var chromeWin: WindowInfo { win(2, pid: 200, name: "Chrome") }
    private var cursorWin: WindowInfo { win(3, pid: wsPID, name: "WindowServer") }

    private var procs: [ProcSample] {
        [
            ProcSample(pid: wsPID, ppid: 1, name: "WindowServer", cmd: nil, user: "_ws", cpuPct: 40, rss: 1),
            ProcSample(pid: 100, ppid: 1, name: "Slack", cmd: nil, user: "u", cpuPct: 5, rss: 1),
            ProcSample(pid: 101, ppid: 100, name: "Slack Helper (Renderer)", cmd: nil, user: "u", cpuPct: 10, rss: 1),
            ProcSample(pid: 200, ppid: 1, name: "Chrome", cmd: nil, user: "u", cpuPct: 3, rss: 1),
        ]
    }

    private func attribution(gpu: [Int32: Double] = [:], wsCPU: Double = 40) -> WindowServerAttribution {
        let family = AppFamily(procs: procs, owners: [100: "Slack", 200: "Chrome"])
        return WindowServerAttribution(family: family, wsCPU: wsCPU, gpu: gpu, wsPID: wsPID)
    }

    private func tally(slack: Double, chrome: Double, desktop: Double = 0, ws: Double = 0) -> WindowTally {
        var by: [UInt32: WindowActivity] = [:]
        by[1] = WindowActivity(window: slackWin, changedPoints: slack, framesChanged: 10)
        if chrome > 0 { by[2] = WindowActivity(window: chromeWin, changedPoints: chrome, framesChanged: 4) }
        if ws > 0 { by[3] = WindowActivity(window: cursorWin, changedPoints: ws, framesChanged: 2) }
        return WindowTally(
            byWindow: by, desktopPoints: desktop, frameCount: 120, changedFrames: 12, duration: 2, pixelScale: 2
        )
    }

    func testSharesSumToOne() {
        let r = attribution().measured(tally(slack: 600, chrome: 300, desktop: 100), at: at)
        XCTAssertEqual(r.apps.map(\.share).reduce(0, +), 1, accuracy: 0.0001)
        XCTAssertEqual(r.apps.first?.name, "Slack")
        XCTAssertEqual(r.apps.first?.share ?? 0, 0.6, accuracy: 0.0001)
        XCTAssertEqual(r.mode, .measured)
    }

    func testEstimateIsCPUTimesShare() {
        let r = attribution(wsCPU: 40).measured(tally(slack: 750, chrome: 250), at: at)
        let chrome = r.apps.first { $0.appPID == 200 }
        XCTAssertEqual(chrome?.share ?? 0, 0.25, accuracy: 0.0001)
        XCTAssertEqual(chrome?.estimateCPU ?? 0, 10, accuracy: 0.0001)
    }

    func testDesktopIsOtherRow() {
        let r = attribution().measured(tally(slack: 600, chrome: 0, desktop: 400), at: at)
        let other = r.apps.last
        XCTAssertEqual(other?.appPID, AppShare.otherPID)
        XCTAssertEqual(other?.name, "Other")
        XCTAssertEqual(other?.share ?? 0, 0.4, accuracy: 0.0001)
    }

    func testNoChangesGivesEmptyApps() {
        let t = WindowTally(byWindow: [:], desktopPoints: 0, frameCount: 120, changedFrames: 0, duration: 2, pixelScale: 2)
        let r = attribution().measured(t, at: at)
        XCTAssertTrue(r.apps.isEmpty)
        XCTAssertTrue(r.windows.isEmpty)
        XCTAssertEqual(r.wsCPU, 40)
    }

    func testRoughUsesGPUAndRenderCPU() {
        let r = attribution(gpu: [100: 10, 200: 5, wsPID: 18])
            .rough(windows: [slackWin, chromeWin], at: at)
        XCTAssertEqual(r.mode, .rough)
        XCTAssertNil(r.framesPerSec)
        XCTAssertNil(r.changedMpxPerSec)
        XCTAssertEqual(r.wsGPU ?? 0, 18, accuracy: 0.001)
        // Slack: 10 GPU + 10 renderer CPU = 20. Chrome: 5.
        XCTAssertEqual(r.apps.map(\.appPID), [100, 200])
        XCTAssertEqual(r.apps[0].share, 0.8, accuracy: 0.0001)
        XCTAssertEqual(r.apps[0].renderCPU, 10, accuracy: 0.0001)
        XCTAssertEqual(r.apps[0].gpuPct ?? 0, 10, accuracy: 0.0001)
        XCTAssertEqual(r.apps[0].estimateCPU, 32, accuracy: 0.0001)
        XCTAssertNil(r.apps[0].fps)
    }

    func testRoughWithNoWeightGivesEmptyApps() {
        let r = attribution().rough(windows: [chromeWin], at: at)
        XCTAssertTrue(r.apps.isEmpty)
    }

    func testWindowServerPidNotAnApp() {
        let m = attribution().measured(tally(slack: 500, chrome: 0, ws: 500), at: at)
        XCTAssertFalse(m.apps.contains { $0.appPID == wsPID })
        XCTAssertEqual(m.apps.last?.appPID, AppShare.otherPID)
        XCTAssertEqual(m.apps.last?.share ?? 0, 0.5, accuracy: 0.0001)

        let r = attribution(gpu: [100: 10, wsPID: 30]).rough(windows: [slackWin, cursorWin], at: at)
        XCTAssertEqual(r.apps.map(\.appPID), [100])
    }

    func testAppRowKeepsWindowsAndSoftwareFlag() {
        let family = AppFamily(
            procs: [ProcSample(pid: 100, ppid: 1, name: "Slack", cmd: "/Slack.app/x --use-gl=disabled", user: "u", cpuPct: 1, rss: 1)],
            owners: [100: "Slack"]
        )
        let a = WindowServerAttribution(family: family, wsCPU: 10, gpu: [:], wsPID: wsPID)
        let r = a.measured(tally(slack: 100, chrome: 0), at: at)
        XCTAssertTrue(r.apps[0].softwareCompositing)
        XCTAssertEqual(r.apps[0].windows.count, 1)
        XCTAssertEqual(r.apps[0].fps ?? 0, 5, accuracy: 0.0001)
        XCTAssertEqual(r.windows.first?.share ?? 0, 1, accuracy: 0.0001)
    }
}
