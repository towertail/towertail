import Foundation

protocol ProcessArgsReading: Sendable {
    /// The program path and the arguments of a process, joined by spaces.
    func args(of pid: Int32) -> String?
}

/// Reads KERN_PROCARGS2. It gives nil for a process of another user that macOS hides, or a pid that is gone.
struct SysctlProcessArgs: ProcessArgsReading {
    func args(of pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        return Self.parse(Array(buf.prefix(size)))
    }

    /// Layout: argc, program path, NUL padding, then argc NUL-ended arguments.
    static func parse(_ buf: [UInt8]) -> String? {
        guard buf.count > 4 else { return nil }
        let argc = buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var i = 4
        func field() -> String? {
            let start = i
            while i < buf.count, buf[i] != 0 { i += 1 }
            guard i > start else { return nil }
            defer { i += 1 }
            return String(decoding: buf[start..<i], as: UTF8.self)
        }
        guard let path = field() else { return nil }
        while i < buf.count, buf[i] == 0 { i += 1 }
        var parts = [path]
        for _ in 0..<max(Int(argc), 0) {
            guard i < buf.count else { break }
            if let a = field() { parts.append(a) } else { i += 1 }
        }
        return parts.joined(separator: " ")
    }
}
