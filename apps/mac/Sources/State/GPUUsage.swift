import Foundation

/// One GPU user client of the IORegistry: the process that made it and its GPU time.
struct GPUClientRecord: Sendable, Equatable {
    let entryID: UInt64
    let pid: Int32
    /// Accumulated GPU time in ns.
    let gpuNs: UInt64

    init(entryID: UInt64, pid: Int32, gpuNs: UInt64) {
        self.entryID = entryID
        self.pid = pid
        self.gpuNs = gpuNs
    }

    /// Reads the registry properties of a user client. Nil when the client has no creator or no usage.
    init?(properties: [String: Any], entryID: UInt64) {
        guard let creator = properties["IOUserClientCreator"] as? String,
              let pid = Self.pid(inCreator: creator),
              let usage = properties["AppUsage"] as? [[String: Any]], !usage.isEmpty
        else { return nil }
        var total: UInt64 = 0
        for entry in usage {
            if let ns = (entry["accumulatedGPUTime"] as? NSNumber)?.uint64Value { total &+= ns }
        }
        self.init(entryID: entryID, pid: pid, gpuNs: total)
    }

    /// "pid 421, WindowServer" gives 421.
    private static func pid(inCreator s: String) -> Int32? {
        guard s.hasPrefix("pid ") else { return nil }
        let digits = s.dropFirst(4).prefix { $0.isNumber }
        return Int32(digits)
    }
}

struct GPUReading: Sendable {
    let at: Date
    let clients: [GPUClientRecord]
}

enum GPUUsage {
    /// GPU % of each pid between two readings. 100 means one full second of GPU time per second.
    /// Only clients in both readings count. A decrease is skipped. Clients of one pid add up.
    static func percents(from a: GPUReading, to b: GPUReading) -> [Int32: Double] {
        let dt = b.at.timeIntervalSince(a.at)
        guard dt > 0 else { return [:] }
        var before: [UInt64: UInt64] = [:]
        for c in a.clients { before[c.entryID] = c.gpuNs }
        var out: [Int32: Double] = [:]
        for c in b.clients {
            guard let prev = before[c.entryID], c.gpuNs >= prev else { continue }
            out[c.pid, default: 0] += Double(c.gpuNs - prev) / (dt * 1e9) * 100
        }
        return out
    }
}
