import Foundation

/// Output of `towertail-sampler agents --pid N --start TS`: the full chain and subtree of one agent.
struct AgentDetail: Decodable, Sendable, Equatable {
    let v: Int
    let ts: Date
    let pid: Int32
    let startTS: Date
    let agent: AgentItem?
    let chain: [ProcSample]
    let tree: [ProcSample]
    let error: String?

    enum CodingKeys: String, CodingKey {
        case v, ts, pid
        case startTS = "start_ts"
        case agent, chain, tree, error
    }

    var key: AgentKey { AgentKey(pid: pid, start: startTS) }
}
