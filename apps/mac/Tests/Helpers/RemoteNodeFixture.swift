@testable import Towertail

extension Node {
    /// The node as the server holds it.
    func toRemote() -> RemoteNode {
        RemoteNode(
            id: id, displayName: displayName, kind: kind.rawValue, sshUser: sshUser, sshHost: sshHost,
            tags: tags, enabled: enabled, iconOnWarn: iconOnWarn, iconOnCritical: iconOnCritical,
            notifyOnWarn: notifyOnWarn, notifyOnCritical: notifyOnCritical, snoozedUntil: snoozedUntil,
            favorite: favorite, allowDiskScan: allowDiskScan, customLongProc: customLongProc,
            ignoredProcs: ignoredProcs, thresholdOverrides: thresholdOverrides, mutedSignals: mutedSignals
        )
    }
}
