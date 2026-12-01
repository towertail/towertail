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

/// Output of `towertail-sampler kill --pid N --start TS --tree`.
struct KillResult: Decodable, Sendable, Equatable {
    let pid: Int32
    let startTS: Date?
    let termed: [Int32]
    let killed: [Int32]
    let gone: [Int32]
    let error: String?

    enum CodingKeys: String, CodingKey {
        case pid
        case startTS = "start_ts"
        case termed, killed, gone, error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decode(Int32.self, forKey: .pid)
        // An error line can hold a start time that does not parse.
        startTS = try? c.decodeIfPresent(Date.self, forKey: .startTS)
        termed = try c.decodeIfPresent([Int32].self, forKey: .termed) ?? []
        killed = try c.decodeIfPresent([Int32].self, forKey: .killed) ?? []
        gone = try c.decodeIfPresent([Int32].self, forKey: .gone) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    /// The processes that got a signal.
    var stopped: Int { Set(termed + killed).count }
}

/// The result of a tree stop.
enum TreeStopOutcome: Sendable, Equatable {
    /// The sampler ran the stop. The count is the processes that got a signal.
    case stopped(Int)
    /// A cloud stop: the server sends the stop and gives no result.
    case sent(Int)
    case failure(String)
}

/// What the Agents tab asks of a host: the detail of one session and the tree stop.
protocol AgentHostClient: AnyObject, Sendable {
    func detail(of key: AgentKey) async throws -> AgentDetail
    func stop(_ target: TreeStopTarget) async -> TreeStopOutcome
    /// The command of the stop, for the confirm.
    func stopPreview(_ target: TreeStopTarget) -> String
}
