import Foundation

/// The disk scan switches of a node that the server keeps: the one of the
/// server, and the one of the sampler, which the app sets over SSH.
@MainActor
struct DiskScanAccess {
    let node: Node
    let switches: (any SamplerSwitchSetter)?
    /// Sets `allowDiskScan` on the server node.
    let setServer: (Bool) async throws -> Void
    /// The `samplerAllows` that the server has now. Nil: unknown.
    let serverAllows: () async throws -> [String]?
    var pollInterval = Duration.milliseconds(500)

    /// The sampler of a Cloud host has its own switch, and it is not on.
    var needsSSH: Bool { node.isCloud && node.samplerAllows(.diskScan) != true }

    /// The server or the sampler is known to refuse scans. Over SSH, an
    /// unknown sampler switch counts as off.
    var isOff: Bool {
        let sampler = node.samplerAllows(.diskScan)
        return !node.allowDiskScan || sampler == false || (node.isCloud && node.hasSSH && sampler != true)
    }

    /// The server switch, then the sampler switch. `node` can have a newer SSH connection.
    func set(_ on: Bool, node: Node) async throws {
        try await setServer(on)
        guard node.isCloud, node.hasSSH, let switches else { return }
        _ = try await switches.allowDiskScan(node: node, on: on)
        guard on else { return }
        // The sampler restarted. A scan fails until the server knows the new switch.
        for _ in 0..<20 {
            guard let list = try? await serverAllows(), !list.contains(SamplerSwitch.diskScan.rawValue) else { return }
            try await Task.sleep(for: pollInterval)
        }
    }

    /// One approval: both switches, the daily scan and the first scan.
    func allowAction(daily: DailyScanModel?, scan: @escaping @MainActor () -> Void) -> HostActionModel {
        let host = node.displayName
        var copy = HostActionCopy(
            title: "Allow disk scans on \(host)?",
            text: "Towertail connects over SSH and turns on disk scans. The names and sizes of folders go to your Towertail server. A scan changes no files.",
            approve: "Allow and scan",
            details: details(on: true),
            running: "Turning on disk scans on \(host)",
            done: "Disk scans are on. Scanning \(host)",
            doneText: "You can use the other tabs during the scan.",
            failed: "Could not turn on disk scans on \(host)")
        copy.connectText = "This Mac has no SSH connection to \(host). Add the connection one time. Then Towertail turns on disk scans for you."
        if daily != nil, daily?.state?.planOk != false {
            copy.option = "Scan one time each day to show what grows"
        }
        copy.inline = true
        copy.continues = true
        return HostActionModel(node: node, copy: copy, needsSSH: needsSSH) { action in
            try await set(true, node: action.node)
            if action.option, action.copy.option != nil { await daily?.turnOn() }
            scan()
        }
    }

    func turnOffAction() -> HostActionModel {
        let host = node.displayName
        let sampler = node.isCloud && node.hasSSH
        let copy = HostActionCopy(
            title: "Turn off disk scans on \(host)?",
            text: sampler
                ? "Towertail connects over SSH, turns off disk scans and restarts the sampler. The saved results stay."
                : "Towertail turns off disk scans in the server. The saved results stay.",
            approve: "Turn off",
            cancel: "Cancel",
            details: details(on: false),
            running: "Turning off disk scans on \(host)",
            done: "Disk scans are off for \(host)",
            failed: "Could not turn off disk scans on \(host)")
        return HostActionModel(node: node, copy: copy, needsSSH: false) { action in
            try await set(false, node: action.node)
        }
    }

    private func details(on: Bool) -> String {
        let server = "Server: \(on ? "allow" : "turn off") disk scans for \(node.displayName)"
        guard node.isCloud else { return server }
        let flag = SamplerSwitch.diskScan.flag + (on ? "" : "=false")
        return server + "\n" + node.sshDetails("\(SSHBootstrap.remoteSamplerPath) start \(flag)")
    }
}
