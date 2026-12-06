import Foundation

/// The part that a helper process plays in the drawing of its app.
enum RenderRole: Sendable {
    case gpu, renderer, none
}

/// A flag that moves the drawing of an app from the GPU to WindowServer.
enum CompositingFlag {
    private static let flags: Set<String> = ["--disable-gpu-compositing", "--use-gl=disabled"]

    /// Matches whole tokens only. `--use-gl=disabled-x` is not a match.
    static func isSoftware(_ args: String) -> Bool {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))
        return args.components(separatedBy: separators).contains { flags.contains($0) }
    }
}

/// Rolls the helper processes up to the app that owns the windows.
struct AppFamily: Sendable {
    private let args: [Int32: String]
    private let appOf: [Int32: Int32]
    private let membersByApp: [Int32: [ProcSample]]

    /// `owners` maps the pid of each window owner to its name.
    /// `args` holds the arguments of owners that are not in `procs`.
    init(procs: [ProcSample], owners: [Int32: String], args: [Int32: String] = [:]) {
        self.args = args
        let byPid = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })

        var bundles: [String: Int32] = [:]
        for pid in owners.keys.sorted() {
            guard let path = Self.bundlePath(in: byPid[pid]?.cmd ?? args[pid]) else { continue }
            bundles[path] = bundles[path] ?? pid
        }

        var appOf: [Int32: Int32] = [:]
        for p in procs {
            if let app = Self.walk(p.pid, byPid: byPid, owners: owners) {
                appOf[p.pid] = app
            } else if let path = Self.bundlePath(in: p.cmd), let app = bundles[path] {
                appOf[p.pid] = app
            }
        }
        for pid in owners.keys where appOf[pid] == nil { appOf[pid] = pid }
        self.appOf = appOf

        var members: [Int32: [ProcSample]] = [:]
        for p in procs {
            if let app = appOf[p.pid] { members[app, default: []].append(p) }
        }
        membersByApp = members
    }

    /// The window owner that the process belongs to. Nil when there is none.
    func app(of pid: Int32) -> Int32? { appOf[pid] }

    func members(of app: Int32) -> [ProcSample] { membersByApp[app] ?? [] }

    func role(of p: ProcSample) -> RenderRole {
        let text = p.name + " " + (p.cmd ?? "")
        if text.contains("Helper (GPU)") || text.contains("--type=gpu-process") || text.contains("com.apple.WebKit.GPU") {
            return .gpu
        }
        if text.contains("Helper (Renderer)") || text.contains("--type=renderer") || text.contains("com.apple.WebKit.WebContent") {
            return .renderer
        }
        return .none
    }

    /// CPU % of the GPU and renderer helpers of the app.
    func renderCPU(of app: Int32) -> Double {
        members(of: app).filter { role(of: $0) != .none }.reduce(0) { $0 + $1.cpuPct }
    }

    func softwareCompositing(_ app: Int32) -> Bool {
        if let a = args[app], CompositingFlag.isSoftware(a) { return true }
        return members(of: app).contains { $0.cmd.map(CompositingFlag.isSoftware) ?? false }
    }

    /// Follows the parents until a window owner. The step limit stops a loop.
    private static func walk(_ start: Int32, byPid: [Int32: ProcSample], owners: [Int32: String]) -> Int32? {
        var pid = start
        for _ in 0..<64 {
            if owners[pid] != nil { return pid }
            guard let parent = byPid[pid]?.ppid, parent > 1, parent != pid else { return nil }
            pid = parent
        }
        return nil
    }

    /// The outermost `.app` path of a command line.
    static func bundlePath(in cmd: String?) -> String? {
        guard let cmd, let end = cmd.range(of: ".app/")?.lowerBound else { return nil }
        let head = cmd[..<cmd.index(end, offsetBy: 4)]
        if head.hasPrefix("/") { return String(head) }
        guard let slash = head.range(of: " /") else { return nil }
        return String(head[head.index(after: slash.lowerBound)...])
    }
}
