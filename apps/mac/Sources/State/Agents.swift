import Foundation

// Wire types of the `agents` block (sampler docs/wire-format.md §4).

/// Identity of one agent process. A reused pid has a new start time, so a new key.
struct AgentKey: Hashable, Sendable, Codable {
    let pid: Int32
    let start: Date
}

/// Short label for the Session column of a process row.
struct AgentLabel: Sendable, Equatable, Hashable {
    let key: AgentKey
    let title: String
    let agent: String
    let driver: String?
}

struct AgentList: Codable, Sendable, Equatable {
    let total: Int
    let active: Int
    let cpuPct: Double
    let rss: Int64
    let procs: Int
    let idle: AgentIdle
    let items: [AgentItem]
    /// Over-limit rows. Only a lease frame of a cloud host has them.
    var over: [AgentOver]?

    enum CodingKeys: String, CodingKey {
        case total, active
        case cpuPct = "cpu_pct"
        case rss, procs, idle, items, over
    }
}

struct AgentIdle: Codable, Sendable, Equatable {
    let count: Int
    let cpuPct: Double
    let rss: Int64
    var items: [AgentIdleItem]?

    enum CodingKeys: String, CodingKey {
        case count
        case cpuPct = "cpu_pct"
        case rss, items
    }
}

/// Short row of an idle agent: no drivers, no top process.
struct AgentIdleItem: Codable, Sendable, Equatable, Identifiable {
    let pid: Int32
    let startTS: Date
    let kind: String
    var headless: Bool?
    var parentPid: Int32?
    var session: AgentSessionInfo?
    /// Kind of the primary driver.
    var driver: String?
    let cpuPct: Double
    let rss: Int64

    var key: AgentKey { AgentKey(pid: pid, start: startTS) }
    var id: AgentKey { key }

    enum CodingKeys: String, CodingKey {
        case pid
        case startTS = "start_ts"
        case kind, headless
        case parentPid = "parent_pid"
        case session, driver
        case cpuPct = "cpu_pct"
        case rss
    }
}

/// One agent, top-level or sub-agent. CPU, memory and `procs` count only the processes that it owns.
struct AgentItem: Codable, Sendable, Equatable, Identifiable {
    let pid: Int32
    let startTS: Date
    let kind: String
    var headless: Bool?
    var parentPid: Int32?
    var session: AgentSessionInfo?
    var drivers: [AgentDriver]?
    var cwd: String?
    var repo: String?
    let cpuPct: Double
    let rss: Int64
    var procs: Int = 0
    var top: AgentTop?

    var key: AgentKey { AgentKey(pid: pid, start: startTS) }
    var id: AgentKey { key }

    enum CodingKeys: String, CodingKey {
        case pid
        case startTS = "start_ts"
        case kind, headless
        case parentPid = "parent_pid"
        case session, drivers, cwd, repo
        case cpuPct = "cpu_pct"
        case rss, procs, top
    }

    var primaryDriver: AgentDriver? {
        drivers?.first { $0.primary == true } ?? drivers?.first
    }

    var agentName: String { AgentNames.agent(kind) }

    var displayTitle: String {
        if let t = session?.title, !t.isEmpty { return t }
        return "\(kind) \(pid)"
    }
}

/// Session context that the agent profile finds.
struct AgentSessionInfo: Codable, Sendable, Equatable {
    var id: String?
    var title: String?
    var status: String?
    var version: String?
    var model: String?
}

/// One layer of the stack that runs the agent, outer to inner.
struct AgentDriver: Codable, Sendable, Equatable {
    let kind: String
    var pid: Int32?
    var startTS: Date?
    var primary: Bool?
    var ctx: [String: String]?

    enum CodingKeys: String, CodingKey {
        case kind, pid
        case startTS = "start_ts"
        case primary, ctx
    }

    var displayName: String { AgentNames.driver(kind) }

    /// One line from `ctx`. Empty when the kind has no short form.
    var label: String {
        let c = ctx ?? [:]
        switch kind {
        case "orca":
            return c["workspace"] ?? ""
        case "ssh":
            let user = c["user"] ?? ""
            guard let ip = c["client_ip"], !ip.isEmpty else { return user }
            return user.isEmpty ? ip : "\(user) from \(ip)"
        case "github_actions", "gitlab", "circleci", "buildkite", "jenkins":
            return c["repo"] ?? ""
        default:
            return ""
        }
    }

    /// All `ctx` pairs, sorted by key, with readable names.
    var fields: [(String, String)] {
        (ctx ?? [:]).sorted { $0.key < $1.key }.map { (AgentNames.field($0.key), $0.value) }
    }
}

struct AgentTop: Codable, Sendable, Equatable {
    let pid: Int32
    let name: String
    let cpuPct: Double

    enum CodingKeys: String, CodingKey {
        case pid, name
        case cpuPct = "cpu_pct"
    }
}

/// An over-limit row. Only a lease frame of a cloud host has it.
/// `pid` 0 is the `totalCpu` limit.
struct AgentOver: Codable, Sendable, Equatable {
    let pid: Int32
    let startTS: Date?
    /// `sessionCpu`, `sessionHost`, `sessionMem` or `totalCpu`.
    let limit: String
    let level: String
    let since: Date?

    enum CodingKeys: String, CodingKey {
        case pid
        case startTS = "start_ts"
        case limit, level, since
    }
}

enum AgentNames {
    static func agent(_ kind: String) -> String {
        switch kind {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        case "opencode": return "OpenCode"
        case "gemini": return "Gemini CLI"
        default: return capitalized(kind)
        }
    }

    static func driver(_ kind: String) -> String {
        switch kind {
        case "orca": return "Orca"
        case "ssh": return "SSH"
        case "github_actions": return "GitHub Actions"
        case "gitlab": return "GitLab"
        case "vscode": return "VS Code"
        case "tmux": return "tmux"
        case "shell": return "Shell"
        case "detached": return "Detached"
        default: return capitalized(kind)
        }
    }

    static func field(_ key: String) -> String {
        let words = key.split(separator: "_").map { w -> String in
            w == "ip" || w == "id" || w == "tty" ? w.uppercased() : String(w)
        }
        return capitalized(words.joined(separator: " "))
    }

    private static func capitalized(_ s: String) -> String {
        s.prefix(1).uppercased() + s.dropFirst()
    }
}
