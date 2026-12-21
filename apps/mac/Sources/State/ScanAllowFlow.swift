import Foundation
import Observation

/// Turns disk scans on or off for a node that the server keeps: first the
/// switch in the server, then the sampler switch over SSH when the app
/// reaches the host.
@MainActor
@Observable
final class ScanAllowFlow {
    enum Step: Equatable {
        case idle
        case server(on: Bool)
        case host(on: Bool)
    }

    private(set) var step: Step = .idle
    private(set) var error: String?

    let node: Node
    @ObservationIgnored private let setServer: (Bool) async throws -> Void
    @ObservationIgnored private let switches: (any SamplerSwitchSetter)?

    init(node: Node, switches: (any SamplerSwitchSetter)?, setServer: @escaping (Bool) async throws -> Void) {
        self.node = node
        self.switches = switches
        self.setServer = setServer
    }

    /// The app sets the sampler switch itself. Else the user runs the command on the host.
    var viaSSH: Bool { switches != nil && node.isCloud && node.hasSSH }

    var busy: Bool { step != .idle }

    var progress: String? {
        switch step {
        case .idle: return nil
        case .server(let on): return on ? "Allowing disk scans in the server…" : "Turning off disk scans in the server…"
        case .host(let on): return "Turning \(on ? "on" : "off") \(SamplerSwitch.diskScan.flag) on \(node.displayName) over SSH…"
        }
    }

    /// The server switch, then the sampler switch.
    func allow() async throws {
        try await run(on: true, server: true)
    }

    /// Only the sampler switch, when the server allows scans already.
    func allowOnHost() async throws {
        try await run(on: true, server: false)
    }

    func disallow() async throws {
        try await run(on: false, server: true)
    }

    private func run(on: Bool, server: Bool) async throws {
        guard !busy else { return }
        error = nil
        defer { step = .idle }
        if server {
            step = .server(on: on)
            do {
                try await setServer(on)
            } catch {
                self.error = error.localizedDescription
                throw error
            }
        }
        guard viaSSH, let switches else { return }
        step = .host(on: on)
        do {
            _ = try await switches.allow(node: node, diskScan: on, control: nil)
        } catch {
            let done = server ? "The server switch is \(on ? "on" : "off"). " : ""
            self.error = "\(done)Towertail could not turn \(on ? "on" : "off") \(SamplerSwitch.diskScan.flag) on \(node.displayName) over SSH: \(error.localizedDescription)"
            throw error
        }
    }
}
