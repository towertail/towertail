import Foundation

/// The steps that stop NFS resets.
enum NFSSteps {
    /// `source` is `OrbStack` or the host name of an NFS server.
    static func steps(for source: String) -> [String] {
        guard source == "OrbStack" else {
            return ["Check the NFS server \(source) and the network to it."]
        }
        return [
            "Restart OrbStack. This resets its NFS server and stops its containers for a short time.",
            "If the resets come back, update OrbStack. Save your work first.",
        ]
    }
}
