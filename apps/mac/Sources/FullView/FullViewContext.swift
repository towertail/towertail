import Foundation

enum Metric: String, Codable, CaseIterable, Hashable, Sendable {
    case cpu, mem, disk, net, health

    var displayName: String {
        switch self {
        case .cpu: return "CPU"
        case .mem: return "MEM"
        case .disk: return "DISK"
        case .net: return "NET"
        case .health: return "HEALTH"
        }
    }
}

/// Opens the Agents tab, and selects the session when `key` is set.
struct AgentFocus: Codable, Hashable, Sendable {
    let key: AgentKey?
}

struct FullViewContext: Codable, Hashable, Sendable {
    var hostId: UUID
    var metric: Metric
    var focus: AgentFocus? = nil
    /// Opens this tab. Nil: the tab of the metric.
    var tab: HostTab? = nil
}
