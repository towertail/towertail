import Darwin
import Foundation
import Observation

/// The reasons that the app cannot run the cleanup script.
enum CleanupRunError: LocalizedError, Equatable {
    case notSSH, cloudHost, missingUserOrHost, passwordAuth, badPassword, nothingToRun, busy

    var errorDescription: String? {
        switch self {
        case .notSSH, .missingUserOrHost: return "A cleanup runs over SSH. This host has no SSH connection."
        case .cloudHost: return "Run is not available for a host that reports to Cloud. Make a cleanup plan. An admin signs the order."
        case .passwordAuth: return "A cleanup needs SSH key access. This host uses a password."
        case .badPassword: return "Enter a password with no line break."
        case .nothingToRun: return "Select an item."
        case .busy: return "Wait until the scan or the run ends."
        }
    }
}

/// The exact process that runs the script. The script goes on stdin, never in the arguments.
struct CleanupCommand: Equatable, Sendable {
    let executable: URL
    let arguments: [String]
    let display: String
    /// Set for a run over SSH.
    let ssh: SystemSSHCommand?

    /// A Cloud host, also one with SSH fields, deletes only through a signed order.
    init(node: Node, via: ScanVia, script: CleanupScript) throws {
        if node.isCloud { throw CleanupRunError.cloudHost }
        switch via {
        case .local:
            executable = URL(fileURLWithPath: "/bin/sh")
            arguments = script.needsPassword ? ["-c", CleanupScript.passwordShell] : ["-s"]
            display = script.interpreter
            self.ssh = nil
        // `.server` is remote mode: the Mac runs the script over its own SSH.
        case .ssh, .server:
            if node.authMethod == .password { throw CleanupRunError.passwordAuth }
            let ssh = try SystemSSHCommand(node: node)
            executable = SystemSSHCommand.executable
            arguments = ssh.arguments(remote: script.interpreter)
            display = ssh.display(remote: script.interpreter)
            self.ssh = ssh
        }
    }
}

/// The one value that the sheet shows and the runner runs. `scriptText`
/// is read one time, so the preview and stdin cannot differ.
struct CleanupRunPlan: Equatable, Sendable, Identifiable {
    let id = UUID()
    let script: CleanupScript
    let scriptText: String
    let command: CleanupCommand
    /// "this Mac" for the local node, else the hostname.
    let hostLabel: String

    init(script: CleanupScript, node: Node, via: ScanVia, hostLabel: String) throws {
        guard script.count > 0 else { throw CleanupRunError.nothingToRun }
        self.command = try CleanupCommand(node: node, via: via, script: script)
        self.script = script
        self.scriptText = script.text
        self.hostLabel = hostLabel
    }

    /// The password line, then the script. The plan never holds the password.
    func stdin(password: String?) throws -> Data {
        guard script.needsPassword else { return Data(scriptText.utf8) }
        guard let password, !password.isEmpty, !password.contains(where: \.isNewline) else {
            throw CleanupRunError.badPassword
        }
        return Data((password + "\n" + scriptText).utf8)
    }

    /// The command and the script that it reads.
    var preview: String { command.display + "\n\n" + scriptText }
}

enum CleanupRunEvent: Equatable, Sendable {
    case stdout(Data), stderr(Data), exit(Int32)
}

protocol CleanupProcess: Sendable {
    func run(_ command: CleanupCommand, stdin: Data) -> AsyncThrowingStream<CleanupRunEvent, Error>
}

/// Starts the command with pipes. It writes stdin and closes it, then
/// sends the output chunks as they come and the exit code last. When the
/// consumer stops the stream, it sends SIGTERM, then SIGKILL.
struct SystemCleanupProcess: CleanupProcess {
    var killAfter: TimeInterval = 3

    func run(_ command: CleanupCommand, stdin data: Data) -> AsyncThrowingStream<CleanupRunEvent, Error> {
        let killAfter = self.killAfter
        return AsyncThrowingStream { continuation in
            let process = Process()
            process.executableURL = command.executable
            process.arguments = command.arguments
            let input = Pipe(), output = Pipe(), errors = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            // A child that exits early must not stop the app with SIGPIPE.
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

            let reads = DispatchGroup()
            for (pipe, isError) in [(output, false), (errors, true)] {
                reads.enter()
                DispatchQueue.global(qos: .utility).async {
                    let handle = pipe.fileHandleForReading
                    while true {
                        let chunk = handle.availableData
                        if chunk.isEmpty { break }
                        continuation.yield(isError ? .stderr(chunk) : .stdout(chunk))
                    }
                    reads.leave()
                }
            }
            process.terminationHandler = { p in
                DispatchQueue.global(qos: .utility).async {
                    // A grandchild can keep a pipe open. Do not wait for it.
                    _ = reads.wait(timeout: .now() + 2)
                    continuation.yield(.exit(p.terminationStatus))
                    continuation.finish()
                }
            }
            do {
                try process.run()
            } catch {
                try? output.fileHandleForWriting.close()
                try? errors.fileHandleForWriting.close()
                continuation.finish(throwing: error)
                return
            }
            DispatchQueue.global(qos: .utility).async {
                let handle = input.fileHandleForWriting
                try? handle.write(contentsOf: data)
                try? handle.close()
            }
            continuation.onTermination = { reason in
                guard case .cancelled = reason, process.isRunning else { return }
                let pid = process.processIdentifier
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + killAfter) {
                    if process.isRunning { kill(pid, SIGKILL) }
                }
            }
        }
    }
}

/// The output of a run in arrival order. It keeps the tail when the size passes `cap`.
struct CleanupLog: Equatable {
    struct Line: Equatable {
        let isError: Bool
        let text: String
    }

    private(set) var lines: [Line] = []
    /// The size of the lines that the cap dropped.
    private(set) var cutBytes = 0
    let cap: Int
    private var size = 0
    private var pendingOut = Data()
    private var pendingErr = Data()

    init(cap: Int = 262_144) {
        self.cap = cap
    }

    var isEmpty: Bool { lines.isEmpty && pendingOut.isEmpty && pendingErr.isEmpty }

    var text: String { lines.map(\.text).joined(separator: "\n") }

    /// Adds a chunk. A partial last line waits for the next chunk of the same stream.
    @discardableResult
    mutating func append(_ data: Data, isError: Bool) -> [Line] {
        var pending = (isError ? pendingErr : pendingOut) + data
        var added: [Line] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            added.append(line(pending[pending.startIndex..<nl], isError: isError))
            pending = Data(pending[pending.index(after: nl)...])
        }
        if pending.count > cap {
            added.append(line(pending[...], isError: isError))
            pending = Data()
        }
        if isError { pendingErr = pending } else { pendingOut = pending }
        for l in added { add(l) }
        return added
    }

    /// Adds the partial lines at the end of the run.
    @discardableResult
    mutating func flush() -> [Line] {
        var added: [Line] = []
        if !pendingOut.isEmpty { added.append(line(pendingOut[...], isError: false)) }
        if !pendingErr.isEmpty { added.append(line(pendingErr[...], isError: true)) }
        pendingOut = Data()
        pendingErr = Data()
        for l in added { add(l) }
        return added
    }

    private func line(_ bytes: Data.SubSequence, isError: Bool) -> Line {
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasSuffix("\r") { text.removeLast() }
        if text.utf8.count >= cap { text = String(text.suffix(max(0, cap / 2))) }
        return Line(isError: isError, text: text)
    }

    private mutating func add(_ l: Line) {
        lines.append(l)
        size += l.text.utf8.count + 1
        var drop = 0
        while size > cap, drop < lines.count {
            let n = lines[drop].text.utf8.count + 1
            size -= n
            cutBytes += n
            drop += 1
        }
        if drop > 0 { lines.removeFirst(drop) }
    }
}

struct CleanupRunOutcome: Equatable, Sendable {
    enum End: Equatable, Sendable {
        case exited(Int32), cancelled, timedOut, failed(String)
    }

    let end: End
    /// The last `[n/m]` marker.
    let done: Int
    let total: Int
    let duration: TimeInterval
    /// The hostname guard stopped the script.
    let wrongHost: Bool

    var succeeded: Bool { end == .exited(0) && !wrongHost }

    /// At least one item started on the host, so the map must refresh.
    var ranOnHost: Bool { done > 0 }
}

/// Runs one plan at a time and keeps its state for the sheet. It lives
/// in the model, so a tab switch does not lose a run.
@MainActor
@Observable
final class CleanupRunner {
    enum State: Equatable {
        case idle
        case running(started: Date, done: Int, total: Int)
        case finished(CleanupRunOutcome)
    }

    private(set) var state: State = .idle
    private(set) var log: CleanupLog
    private(set) var plan: CleanupRunPlan?
    /// The label of the last `[n/m]` marker.
    private(set) var current: String?

    @ObservationIgnored let timeout: TimeInterval
    @ObservationIgnored private let process: any CleanupProcess
    @ObservationIgnored private let outputCap: Int
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var onFinish: (@MainActor (CleanupRunOutcome) -> Void)?
    @ObservationIgnored private var wrongHost = false

    init(process: any CleanupProcess = SystemCleanupProcess(), timeout: TimeInterval = 900,
         outputCap: Int = 262_144, now: @escaping () -> Date = Date.init) {
        self.process = process
        self.timeout = timeout
        self.outputCap = outputCap
        self.now = now
        self.log = CleanupLog(cap: outputCap)
    }

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    var outcome: CleanupRunOutcome? {
        if case .finished(let o) = state { return o }
        return nil
    }

    func start(_ plan: CleanupRunPlan, password: String? = nil,
               onFinish: @escaping @MainActor (CleanupRunOutcome) -> Void) {
        guard !isRunning else { return }
        self.plan = plan
        self.onFinish = onFinish
        log = CleanupLog(cap: outputCap)
        current = nil
        wrongHost = false
        state = .running(started: now(), done: 0, total: plan.script.count)
        let events: AsyncThrowingStream<CleanupRunEvent, Error>
        do {
            events = process.run(plan.command, stdin: try plan.stdin(password: password))
        } catch {
            finish(.failed(error.localizedDescription))
            return
        }
        task = Task { [weak self] in
            var end = CleanupRunOutcome.End.failed("The run stopped without an exit code.")
            do {
                for try await event in events {
                    guard let self, !Task.isCancelled else { return }
                    switch event {
                    case .stdout(let d): self.take(d, isError: false)
                    case .stderr(let d): self.take(d, isError: true)
                    case .exit(let code): end = .exited(code)
                    }
                }
            } catch {
                end = .failed(error.localizedDescription)
            }
            guard let self, !Task.isCancelled else { return }
            self.finish(end)
        }
        let timeout = self.timeout
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.stop(.timedOut)
        }
    }

    /// Stops the stream: the local process gets SIGTERM. A command that
    /// already started on the host can go on to its end.
    func cancel() {
        stop(.cancelled)
    }

    func reset() {
        guard !isRunning else { return }
        state = .idle
        log = CleanupLog(cap: outputCap)
        plan = nil
        current = nil
    }

    private func stop(_ end: CleanupRunOutcome.End) {
        guard isRunning else { return }
        task?.cancel()
        finish(end)
    }

    private func take(_ data: Data, isError: Bool) {
        for line in log.append(data, isError: isError) where !line.isError {
            read(line.text)
        }
    }

    private func read(_ line: String) {
        if line.contains("wrong host: this script is for") { wrongHost = true }
        guard case .running(let started, _, let total) = state,
              let p = CleanupScript.progress(in: line[...]) else { return }
        current = line.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init)
        state = .running(started: started, done: p.done, total: total)
    }

    private func finish(_ end: CleanupRunOutcome.End) {
        guard case .running(let started, _, let total) = state else { return }
        for line in log.flush() where !line.isError { read(line.text) }
        guard case .running(_, let last, _) = state else { return }
        let outcome = CleanupRunOutcome(end: end, done: last, total: total,
                                        duration: now().timeIntervalSince(started), wrongHost: wrongHost)
        state = .finished(outcome)
        task = nil
        timer?.cancel()
        timer = nil
        Logger.shared.info(
            "cleanup run: \(total) items, \(Self.describe(end)), \(Int(outcome.duration.rounded())) s",
            category: "cleanup", host: plan?.hostLabel,
            kv: ["done": String(last), "wrong_host": String(wrongHost)]
        )
        let callback = onFinish
        onFinish = nil
        callback?(outcome)
    }

    private static func describe(_ end: CleanupRunOutcome.End) -> String {
        switch end {
        case .exited(let code): return "exit \(code)"
        case .cancelled: return "cancelled"
        case .timedOut: return "timed out"
        case .failed(let msg): return "failed: \(msg)"
        }
    }
}
