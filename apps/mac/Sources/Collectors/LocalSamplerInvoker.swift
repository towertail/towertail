import Foundation

struct LocalSamplerInvoker: SamplerInvoker {
    static var hostTripleDefault: String {
        #if arch(arm64)
        return "darwin-arm64"
        #else
        return "darwin-amd64"
        #endif
    }

    static func resolveBinary() -> URL? {
        SSHBootstrap.bundledBinary(forTriple: hostTripleDefault)
    }

    func invokeOnce(node: Node) async throws -> Sample {
        guard let binary = Self.resolveBinary() else {
            throw SamplerInvokeError.binaryMissing
        }
        // The sampler can wait 10 s for the system log in one run.
        let result = try await ProcessRunner.run(
            executable: binary, arguments: ["--once"] + ProcFolderFlag.onceArguments(for: node),
            timeout: SSHSamplerInvoker.timeout)
        if result.exitCode != 0 {
            let err = String(data: result.stderr, encoding: .utf8) ?? ""
            throw SamplerInvokeError.sshFailed(stderr: err, exitCode: result.exitCode)
        }
        guard !result.stdout.isEmpty else {
            throw SamplerInvokeError.emptyOutput
        }
        do {
            return try SampleCodec.decode(result.stdout)
        } catch {
            throw SamplerInvokeError.decodeFailed(underlying: error)
        }
    }
}
