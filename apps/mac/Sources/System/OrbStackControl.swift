import Foundation

/// Restarts and updates OrbStack on a Mac, this one or one over SSH.
struct OrbStackControl: Sendable {
    /// The Mac has no OrbStack from Homebrew.
    struct NotFromHomebrew: LocalizedError {
        var errorDescription: String? { "Update OrbStack in the OrbStack app." }
    }

    private static let orb = [
        "\"$HOME/.orbstack/bin/orb\"", "/opt/homebrew/bin/orb", "/usr/local/bin/orb",
        "/Applications/OrbStack.app/Contents/MacOS/bin/orb",
    ]
    private static let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]

    let shell: HostShell

    func restart() async throws {
        for verb in ["stop", "start"] {
            try await shell.run(firstOf: Self.orb, verb, missing: "The orb command is not installed.")
        }
    }

    func update() async throws {
        do {
            try await brew("list --cask orbstack")
        } catch is RemoteCommandFailed {
            throw NotFromHomebrew()
        }
        try await brew("upgrade --cask orbstack")
    }

    private func brew(_ arguments: String) async throws {
        try await shell.run(firstOf: Self.brew, arguments, missing: "Homebrew is not installed.")
    }
}

extension HostActionModel {
    static func restartOrbStack(on node: Node) -> HostActionModel {
        let host = node.displayName
        let copy = HostActionCopy(
            title: "Restart OrbStack on \(host)?",
            text: "This stops all containers and machines in OrbStack for a short time. Save your work first.",
            approve: "Restart OrbStack",
            cancel: "Cancel",
            details: "orb stop\norb start",
            running: "Restarting OrbStack on \(host)",
            done: "OrbStack restarted",
            doneText: "The alert closes when the resets stop.",
            failed: "Towertail could not restart OrbStack",
            destructive: true)
        return HostActionModel(node: node, copy: copy, needsSSH: node.kind != .local) { action in
            try await OrbStackControl(shell: .on(action.node)).restart()
        }
    }

    static func updateOrbStack(on node: Node) -> HostActionModel {
        let host = node.displayName
        let copy = HostActionCopy(
            title: "Update OrbStack on \(host)?",
            text: "The update can stop all containers and machines in OrbStack. Save your work first.",
            approve: "Update OrbStack",
            cancel: "Cancel",
            details: "brew upgrade --cask orbstack",
            running: "Updating OrbStack on \(host)",
            runningText: "This can take a few minutes.",
            done: "OrbStack is up to date",
            failed: "Towertail could not update OrbStack",
            destructive: true)
        return HostActionModel(node: node, copy: copy, needsSSH: node.kind != .local) { action in
            try await OrbStackControl(shell: .on(action.node)).update()
        }
    }
}
