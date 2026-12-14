import Foundation

/// One step that the user can do to stop NFS resets.
struct NFSStep: Sendable, Equatable {
    let text: String
    var command: String? = nil
}

enum NFSSteps {
    /// `source` is `OrbStack` or the host name of an NFS server.
    static func steps(for source: String) -> [NFSStep] {
        guard source == "OrbStack" else {
            return [NFSStep(text: "Check the NFS server \(source) and the network to it.")]
        }
        return [
            NFSStep(text: "Restart OrbStack. This resets its NFS server.", command: "orb stop && orb start"),
            NFSStep(text: "If the resets come back, update OrbStack and save your work.", command: "brew upgrade --cask orbstack"),
        ]
    }

    /// The commands of all steps, one line each.
    static func commands(for source: String) -> String {
        steps(for: source).compactMap(\.command).joined(separator: "\n")
    }
}
