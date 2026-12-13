import AppKit
import SwiftUI
import XCTest
@testable import Towertail

/// Renders the server detail of a Cloud host for an admin and a viewer.
/// Runs only when TT_SCREENSHOT_DIR is set.
@available(macOS 14.0, *)
@MainActor
final class CloudHostDetailScreenshotTests: XCTestCase {
    private let token = "shot-token"
    private var dir: URL!
    private var tmp: URL!
    private var server: LocalTestServer!

    override func setUp() async throws {
        guard let path = ProcessInfo.processInfo.environment["TT_SCREENSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("TT_SCREENSHOT_DIR is not set")
        }
        dir = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tt-detail-shot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        server = try LocalTestServer(token: token)
        try server.start()
    }

    override func tearDown() async throws {
        server?.stop()
        if let tmp { try? FileManager.default.removeItem(at: tmp) }
        try await super.tearDown()
    }

    private func render(_ view: some View, name: String) throws {
        let size = CGSize(width: 620, height: 760)
        let root = view
            .frame(width: size.width, height: size.height)
            .background(Color(.sRGB, red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255))
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        let rect = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("\(name).png"))
        window.close()
    }

    private func shoot(role: String) async throws {
        let node = Node(displayName: "web-1", kind: .ssh, sshUser: "ops", sshHost: "web-1", tags: ["prod"],
                        cloud: CloudLink(enrolledAt: Date()))
        let url = tmp.appendingPathComponent("settings-\(role).json")
        let nodes = NodeStore(nodes: [node], url: url)
        let store = ServerStore()
        let vm = ServerViewModel(id: node.id, hostname: node.displayName, dnsName: node.userAtHost, osArch: "linux/arm64")
        store.register(vm)
        vm.ingest(makeSample(cpuPct: 20, memFrac: 0.4, diskFrac: 0.4))

        let remote = try JSONEncoder().encode(node.toRemote(global: .defaults))
        let list = try JSONEncoder().encode([node.toRemote(global: .defaults)])
        server.on("GET", "/v1/me") { _ in
            .json(200, Data("""
            {"user":{"id":"u","email":"ana@acme.dev"},"org":{"id":"o","name":"Acme","plan":"team"},"role":"\(role)","logins":[]}
            """.utf8))
        }
        server.on("GET", "/v1/billing") { _ in .empty(404) }
        server.on("GET", "/v1/nodes") { _ in .json(200, list) }
        server.on("GET", "/v1/nodes/\(node.id.uuidString)") { _ in .json(200, remote) }
        server.on("GET", "/v1/alerts") { _ in .json(200, Data("{\"alerts\":[]}".utf8)) }
        server.on("GET", "/v1/rules") { _ in .json(200, Data(#"{"org":{},"hosts":[]}"#.utf8)) }

        let keychain = FakeTokenKeychain()
        try keychain.set(token, account: "127.0.0.1:\(server.port)")
        let account = CloudAccount(
            endpoint: server.baseURL, keychain: keychain, client: CloudAuthClient(endpoint: server.baseURL),
            defaults: UserDefaults(suiteName: "tt-detail-shot-\(UUID().uuidString)")!
        )
        let cloud = CloudSession(account: account, servers: store, nodes: nodes)
        await account.restore()
        try await waitFor { cloud.client != nil && account.me?.role == role }

        for tab in [ServerDetailView.Tab.connection, .alerts] {
            let view = ServerDetailView(node: node, tester: ServerTester(), tab: tab)
                .environment(nodes)
                .environment(store)
                .environment(ServerSettings(url: url))
                .environment(ClientSettings(url: url))
                .environment(SamplerUpdateCoordinator(manifest: nil))
                .environment(cloud)
            try render(view, name: "cloud-host-detail-\(role)-\(tab == .connection ? "connection" : "alerts")")
        }
        cloud.feed?.stop()
        account.signOut()
    }

    func testAdmin() async throws { try await shoot(role: "admin") }

    func testViewer() async throws { try await shoot(role: "viewer") }
}
