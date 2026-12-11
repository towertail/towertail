import Foundation
@testable import Towertail

/// A cleanup process that the test drives. With `preset`, each run sends
/// those events and ends at once.
final class FakeCleanupProcess: CleanupProcess, @unchecked Sendable {
    private let lock = NSLock()
    private var conts: [AsyncThrowingStream<CleanupRunEvent, Error>.Continuation] = []
    private var runs: [(CleanupCommand, Data)] = []
    private var ended = 0
    let preset: [CleanupRunEvent]?

    init(preset: [CleanupRunEvent]? = nil) {
        self.preset = preset
    }

    func run(_ command: CleanupCommand, stdin: Data) -> AsyncThrowingStream<CleanupRunEvent, Error> {
        AsyncThrowingStream { c in
            c.onTermination = { [weak self] _ in self?.lock.withLock { self?.ended += 1 } }
            lock.withLock {
                runs.append((command, stdin))
                conts.append(c)
            }
            if let preset {
                for e in preset { c.yield(e) }
                c.finish()
            }
        }
    }

    var runCount: Int { lock.withLock { runs.count } }
    var endCount: Int { lock.withLock { ended } }
    var lastStdin: Data? { lock.withLock { runs.last?.1 } }

    func send(_ e: CleanupRunEvent) { lock.withLock { conts.last }?.yield(e) }
    func out(_ s: String) { send(.stdout(Data(s.utf8))) }
    func err(_ s: String) { send(.stderr(Data(s.utf8))) }
    func exit(_ code: Int32) {
        let c = lock.withLock { conts.last }
        c?.yield(.exit(code))
        c?.finish()
    }
}
