import Foundation

/// Restarts OrbStack on this Mac with `orb stop` and `orb start`.
struct OrbStackControl: Sendable {
    enum Failure: LocalizedError, Equatable {
        case notInstalled
        case exit(code: Int32, stderr: String)

        var errorDescription: String? {
            switch self {
            case .notInstalled: return "The orb command is not installed."
            case .exit(let code, let stderr):
                let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? "orb stopped with code \(code)." : text
            }
        }
    }

    typealias Runner = @Sendable (URL, [String], TimeInterval) async throws -> (stdout: Data, stderr: Data, exitCode: Int32)

    var home = NSHomeDirectory()
    var isExecutable: @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    var runner: Runner = { try await ProcessRunner.run(executable: $0, arguments: $1, timeout: $2) }

    /// The first executable `orb`, in the order of the sampler.
    func orbPath() -> String? {
        [
            "\(home)/.orbstack/bin/orb",
            "/opt/homebrew/bin/orb",
            "/usr/local/bin/orb",
            "/Applications/OrbStack.app/Contents/MacOS/bin/orb",
        ].first(where: isExecutable)
    }

    var isInstalled: Bool { orbPath() != nil }

    /// Runs `orb stop`, then `orb start`. `timeout` applies to each command.
    func restart(timeout: TimeInterval = 60) async throws {
        guard let path = orbPath() else { throw Failure.notInstalled }
        let url = URL(fileURLWithPath: path)
        for verb in ["stop", "start"] {
            let r = try await runner(url, [verb], timeout)
            guard r.exitCode == 0 else {
                throw Failure.exit(code: r.exitCode, stderr: String(decoding: r.stderr, as: UTF8.self))
            }
        }
    }
}
