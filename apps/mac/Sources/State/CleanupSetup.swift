import AppKit
import Foundation
import Observation

/// The values that `cleanup set` writes. A value that is not set stays as it is on the host.
struct CleanupChange: Sendable, Equatable {
    var enable: Bool?
    var stop: Bool?
    /// Replaces the folder list of the host, when not empty.
    var allow: [String] = []

    var isEmpty: Bool { enable == nil && stop == nil && allow.isEmpty }

    var command: String {
        var words = ["cleanup set"]
        if let enable { words.append(enable ? "--enable" : "--enable=false") }
        if let stop { words.append(stop ? "--stop" : "--stop=false") }
        words += allow.map { "--allow \(DiskScanRequest.shellQuote($0))" }
        return words.joined(separator: " ")
    }
}

/// The reply of `cleanup pair start`.
struct PairCode: Decodable, Sendable {
    let code: String

    /// The app opens a web page with the code, so the code must have the expected form.
    var isValid: Bool { code.wholeMatch(of: /[A-Z2-9]{6}/) != nil }
}

/// The reply of `cleanup pair wait`.
struct PairState: Decodable, Sendable {
    static let waiting = "waiting"
    static let ready = "ready"

    let state: String
    var fingerprint: String?
}

/// Sets up cleanup, or stops from the web, on a Cloud host: the host file
/// over SSH, then the passkey of the user.
@MainActor
@Observable
final class CleanupSetupModel: Identifiable {
    enum Goal: Equatable { case cleanup, webStop }

    struct Folder: Identifiable, Equatable {
        /// A path on the host. It can start with "~".
        let path: String
        var bytes: Int64?
        var on: Bool
        var id: String { path }
    }

    /// The step after the approval. Nil: the approval did not end.
    enum Pairing: Equatable {
        case waiting(URL)
        case compare(URL, fingerprint: String)
        case saving
        /// `needsAdmin`: the user cannot turn on "Allow cleanup" for the host.
        case done(needsAdmin: Bool)
        case rejected
        case failed(HostActionError)
    }

    let goal: Goal
    var folders: [Folder]
    let maxBytes: Int64
    private(set) var pairing: Pairing?
    @ObservationIgnored private(set) var action: HostActionModel!

    @ObservationIgnored private let installer: CloudInstaller
    @ObservationIgnored private let webURL: URL
    /// Turns on "Allow cleanup" for the host in the server.
    @ObservationIgnored private let allowOnServer: @MainActor () async throws -> Void
    @ObservationIgnored private let open: @MainActor (URL) -> Void

    init(node: Node, goal: Goal, recs: [DiskRec] = [], policy: CleanupPolicyReport? = nil,
         installer: CloudInstaller, webURL: URL,
         allowOnServer: @escaping @MainActor () async throws -> Void = {},
         open: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.goal = goal
        self.folders = Self.folders(allowed: policy?.allow ?? [], recs: recs)
        let limit = policy?.maxBytesPerOrder ?? 0
        self.maxBytes = limit > 0 ? limit : 50_000_000_000
        self.installer = installer
        self.webURL = webURL
        self.allowOnServer = allowOnServer
        self.open = open
        let host = node.displayName
        let copy: HostActionCopy
        switch goal {
        case .cleanup:
            copy = HostActionCopy(
                title: "Set up cleanup on \(host)",
                text: "Towertail can delete only in the folders that you select. Each cleanup still needs an approval with a passkey.",
                approve: "Allow and continue", cancel: "Cancel", details: "",
                running: "Setting up cleanup on \(host)", done: "",
                failed: "Could not set up cleanup on \(host)")
        case .webStop:
            copy = HostActionCopy(
                title: "Stop processes on \(host) from the web?",
                text: "Towertail connects over SSH and turns on web stops. Each stop needs your passkey.",
                approve: "Allow and continue", cancel: "Cancel",
                details: node.sshDetails("\(SSHBootstrap.remoteSamplerPath) \(CleanupChange(stop: true).command)"),
                running: "Setting up web stops on \(host)", done: "",
                failed: "Could not set up web stops on \(host)")
        }
        self.action = HostActionModel(node: node, copy: copy, needsSSH: true) { [weak self] action in
            try await self?.apply(node: action.node)
        }
    }

    /// The folders that the host allows already, then the ones of the last scan.
    private static func folders(allowed: [String], recs: [DiskRec]) -> [Folder] {
        var out = allowed.map { Folder(path: $0, on: true) }
        for rec in recs where !rec.elevated && (rec.path.hasPrefix("~/") || rec.path.hasPrefix("/")) {
            if let i = out.firstIndex(where: { $0.path == rec.path }) {
                out[i].bytes = rec.bytes
            } else {
                out.append(Folder(path: rec.path, bytes: rec.bytes, on: rec.group == .safe))
            }
        }
        return out
    }

    private var change: CleanupChange {
        CleanupChange(enable: true, allow: folders.filter(\.on).map(\.path))
    }

    var canApprove: Bool { goal == .webStop || folders.contains(where: \.on) }

    /// The command of the cleanup setup, for "Show details".
    var details: String {
        action.node.sshDetails("\(SSHBootstrap.remoteSamplerPath) \(change.command)")
    }

    /// Cleanup writes the host file first. Then a host that trusts no
    /// passkey gets one.
    private func apply(node: Node) async throws {
        pairing = nil
        let code = try await installer.withLifecycle(node) { lifecycle -> PairCode? in
            // With no value, `cleanup set` only reads the file.
            let report = try await lifecycle.cleanupSet(goal == .cleanup ? change : CleanupChange())
            return report.approvers.isEmpty ? try await lifecycle.pairStart() : nil
        }
        guard let code else { return await finish() }
        guard code.isValid else { throw HostActionError(reason: "\(node.displayName) sent a bad code.", fix: .retry) }
        let url = webURL.appending(path: "cleanup/pair/\(code.code)")
        pairing = .waiting(url)
        open(url)
    }

    /// Waits until the host has the passkey of the browser. The view runs it
    /// as a task, so a closed sheet ends the wait.
    func waitForKey() async {
        guard case .waiting(let url) = pairing else { return }
        do {
            let state = try await installer.withLifecycle(action.node) { lifecycle in
                var state = try await lifecycle.pairWait()
                while state.state == PairState.waiting {
                    try Task.checkCancellation()
                    state = try await lifecycle.pairWait()
                }
                return state
            }
            guard state.state == PairState.ready, let fingerprint = state.fingerprint else {
                pairing = .failed(HostActionError(reason: "The browser page expired.", fix: .retry))
                return
            }
            pairing = .compare(url, fingerprint: fingerprint)
        } catch {
            if !Task.isCancelled { pairing = .failed(HostActionError(error, node: action.node)) }
        }
    }

    func openPage() {
        if case .compare(let url, _) = pairing { open(url) }
        if case .waiting(let url) = pairing { open(url) }
    }

    /// "They match". Only this pins the key on the host.
    func accept() async {
        guard case .compare(_, let fingerprint) = pairing else { return }
        pairing = .saving
        do {
            try await installer.withLifecycle(action.node) { _ = try await $0.pairAccept(fingerprint) }
        } catch {
            pairing = .failed(HostActionError(error, node: action.node))
            return
        }
        await finish()
    }

    /// "They are different": the host removes the key that it received.
    func reject() async {
        guard case .compare = pairing else { return }
        pairing = .rejected
        await drop()
    }

    /// The user closed the sheet. An open pairing does not stay on the host.
    func cancel() async {
        switch pairing {
        case .waiting, .compare: await drop()
        default: break
        }
    }

    private func drop() async {
        do {
            try await installer.withLifecycle(action.node) { try await $0.pairDrop() }
        } catch {
            // The pairing also expires on the host.
            Logger.shared.warn("cleanup pair drop failed: \(error)", category: "cloud", host: action.node.displayName)
        }
    }

    private func finish() async {
        pairing = .saving
        do {
            switch goal {
            case .cleanup:
                do {
                    try await allowOnServer()
                } catch RemoteClient.RemoteError.forbidden {
                    pairing = .done(needsAdmin: true)
                    return
                }
            case .webStop:
                try await installer.withLifecycle(action.node) { _ = try await $0.cleanupSet(CleanupChange(stop: true)) }
            }
            pairing = .done(needsAdmin: false)
        } catch {
            pairing = .failed(HostActionError(error, node: action.node))
        }
    }
}

extension HostActionModel {
    static func turnOffWebStop(node: Node, installer: CloudInstaller) -> HostActionModel {
        let host = node.displayName
        let change = CleanupChange(stop: false)
        let copy = HostActionCopy(
            title: "Turn off web stops on \(host)?",
            text: "Towertail connects over SSH and turns off web stops. Stops from the Towertail app still work.",
            approve: "Turn off",
            cancel: "Cancel",
            details: node.sshDetails("\(SSHBootstrap.remoteSamplerPath) \(change.command)"),
            running: "Turning off web stops on \(host)",
            done: "Web stops are off for \(host)",
            failed: "Could not turn off web stops on \(host)")
        return HostActionModel(node: node, copy: copy, needsSSH: true) { action in
            try await installer.withLifecycle(action.node) { _ = try await $0.cleanupSet(change) }
        }
    }
}

extension CleanupPlansModel {
    /// The setup for this host. Nil when the server has no web page to sign on.
    func cleanupSetup(node: Node, recs: [DiskRec], installer: CloudInstaller) -> CleanupSetupModel? {
        guard let webURL else { return nil }
        return CleanupSetupModel(
            node: node, goal: .cleanup, recs: recs, policy: policy?.policy, installer: installer, webURL: webURL,
            allowOnServer: { [api, nodeID] in try await api.setAllowCleanup(nodeID: nodeID, allow: true) })
    }
}
