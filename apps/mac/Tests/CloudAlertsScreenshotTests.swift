import AppKit
import SwiftUI
import XCTest
@testable import Towertail

/// Renders the Alerts tab of a Cloud host to PNG files for a visual check.
/// Runs only when TT_SCREENSHOT_DIR is set (pass TEST_RUNNER_TT_SCREENSHOT_DIR to xcodebuild).
@MainActor
final class CloudAlertsScreenshotTests: XCTestCase {
    private var dir: URL!
    private let node = UUID()
    private let now = Date()

    override func setUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["TT_SCREENSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("TT_SCREENSHOT_DIR is not set")
        }
        dir = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func model(_ objects: [[String: Any]], series: [MetricPoint] = []) async throws -> CloudAlertsModel {
        let api = FakeCloudAlertAPI(alerts: try CloudAlertFixtures.decode(objects))
        api.series = series
        let t = now
        let m = CloudAlertsModel(nodeID: node, api: api, webURL: URL(string: "https://app.example.com"), now: { t })
        await m.load()
        return m
    }

    private func render(_ m: CloudAlertsModel, canAct: Bool = true, name: String, dark: Bool = true,
                        height: CGFloat = 520) throws {
        let size = CGSize(width: 1040, height: height)
        let root = VStack(alignment: .leading, spacing: 12) {
            CloudAlertsList(model: m, canAct: canAct)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: size.width, height: size.height)
        .background(WB.bg)
        .environment(\.colorScheme, dark ? .dark : .light)
        let host = NSHostingView(rootView: root)
        let rect = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.appearance = window.appearance
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("\(name).png"))
        window.close()
    }

    func testOpenAlerts() async throws {
        let m = try await model(CloudAlertFixtures.sample(node: node, now: now))
        try render(m, name: "alerts-open")
        try render(m, name: "alerts-open-light", dark: false)
        try render(m, canAct: false, name: "alerts-open-viewer")
    }

    func testRowDetail() async throws {
        let series = (0..<40).map { i in
            MetricPoint(t: now.addingTimeInterval(Double(i - 40) * 90), v: 0.70 + 0.25 * (1 - exp(-Double(i) / 10)))
        }
        let m = try await model(CloudAlertFixtures.sample(node: node, now: now), series: series)
        let first = try XCTUnwrap(m.visible.first)
        await m.toggleDetail(first.id)
        try render(m, name: "alerts-detail", height: 640)
    }

    func testBulkBar() async throws {
        let m = try await model(CloudAlertFixtures.sample(node: node, now: now))
        for a in m.actionable.prefix(3) { m.toggle(a.id) }
        try render(m, name: "alerts-bulk")
    }

    func testRecentAndEmpty() async throws {
        let m = try await model(CloudAlertFixtures.sample(node: node, now: now))
        m.filter = .resolved
        try render(m, name: "alerts-recent", height: 300)

        let resolved = CloudAlertFixtures.sample(node: node, now: now).filter { ($0["state"] as? String) == "resolved" }
        let empty = try await model(resolved)
        try render(empty, name: "alerts-empty", height: 300)
    }
}
