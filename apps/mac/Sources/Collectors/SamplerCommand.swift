import Foundation

/// Runs one sampler subcommand (`agents`, `kill`) on a host.
/// A non-zero exit does not throw: the sampler prints a JSON error line and exits with 1.
protocol SamplerCommandRunner: Sendable {
    func run(_ arguments: [String], on node: Node, timeout: TimeInterval) async throws -> (stdout: Data, stderr: Data, exitCode: Int32)
}

/// The bundled sampler on this Mac.
struct LocalSamplerCommandRunner: SamplerCommandRunner {
    func run(_ arguments: [String], on node: Node, timeout: TimeInterval) async throws -> (stdout: Data, stderr: Data, exitCode: Int32) {
        guard let binary = LocalSamplerInvoker.resolveBinary() else { throw SamplerInvokeError.binaryMissing }
        return try await ProcessRunner.run(executable: binary, arguments: arguments, timeout: timeout)
    }
}

/// The sampler on an SSH host. One Citadel session for each call.
struct SSHSamplerCommandRunner: SamplerCommandRunner {
    private let connect: SSHSamplerInvoker.Connect

    init(connect: @escaping SSHSamplerInvoker.Connect) {
        self.connect = connect
    }

    /// The binary path starts with `~`, so it stays bare. Each argument is in single quotes.
    static func shellCommand(_ arguments: [String]) -> String {
        ([SSHSamplerInvoker.remoteSamplerPath] + arguments.map(quote)).joined(separator: " ")
    }

    private static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func run(_ arguments: [String], on node: Node, timeout: TimeInterval) async throws -> (stdout: Data, stderr: Data, exitCode: Int32) {
        try await exec(Self.shellCommand(arguments), on: node, timeout: timeout)
    }

    /// Runs one command line in the login shell of the host.
    func exec(_ command: String, on node: Node, timeout: TimeInterval) async throws -> (stdout: Data, stderr: Data, exitCode: Int32) {
        guard node.kind == .ssh else {
            throw SamplerInvokeError.misconfigured("SSHSamplerCommandRunner called for non-ssh node")
        }
        guard node.sshUser?.isEmpty == false, node.sshHost?.isEmpty == false else {
            throw SamplerInvokeError.misconfigured("SSH node missing user or host")
        }
        let connect = self.connect
        let slot = SessionSlot()
        // Unstructured on purpose: a hung connect must not block the caller.
        // The slot closes the session on the deadline.
        let work = Task.detached { () throws -> (stdout: Data, stderr: Data, exitCode: Int32) in
            let session = try await connect(node)
            guard await slot.store(session) else {
                await session.close()
                throw SamplerInvokeError.timeout
            }
            let result: Result<(stdout: Data, stderr: Data, exitCode: Int32), Error>
            do {
                result = .success((try await session.run(command), Data(), 0))
            } catch let e as RemoteCommandFailed where e.exitCode != 127 {
                result = .success((e.stdout, Data(e.stderr.utf8), Int32(clamping: e.exitCode)))
            } catch {
                result = .failure(SSHSamplerInvoker.map(error))
            }
            if let s = await slot.take() { await s.close() }
            return try result.get()
        }

        let race = OneShot<(stdout: Data, stderr: Data, exitCode: Int32)>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                race.install(cont)
                Task.detached {
                    do { race.resume(.success(try await work.value)) }
                    catch {
                        let expired = await slot.isExpired
                        race.resume(.failure(expired ? SamplerInvokeError.timeout : error))
                    }
                }
                Task.detached {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    guard race.resume(.failure(SamplerInvokeError.timeout)) else { return }
                    // Closing the session makes a hung `run` throw.
                    if let s = await slot.expire() { await s.close() }
                }
            }
        } onCancel: {
            work.cancel()
            race.resume(.failure(CancellationError()))
        }
    }
}

/// `nil` for a host that reports to Cloud: the app has no way to reach it.
@Sendable
func makeSamplerCommandRunner(for node: Node) -> (any SamplerCommandRunner)? {
    switch node.kind {
    case .cloud:
        return nil
    case .local:
        return LocalSamplerCommandRunner()
    case .ssh:
        return SSHSamplerCommandRunner(
            connect: SSHSamplerInvoker.citadelConnect(hostKeyPrompt: HostKeyTrust.prompt, onTrust: HostKeyTrust.onTrust)
        )
    }
}
