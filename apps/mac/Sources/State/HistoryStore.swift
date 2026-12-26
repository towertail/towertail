import Foundation

/// SQLite-backed history of the local and SSH hosts, so that charts survive
/// an app restart. Writes happen off the main actor.
final class HistoryStore: Sendable {
    private static let maxRowsPerNode = 2_000
    /// A step of a delete is this many rows, so that it does not hold the
    /// queue for long. An append adds a few rows, so it always keeps up.
    private static let deleteStep = 2_000
    /// The pause between two steps. Without it, the connection of
    /// `DiskScanStore` does not get the file lock.
    private static let stepPause = 0.1
    private static let nfsSpanGap: TimeInterval = 120

    private enum Table: String, CaseIterable {
        case samples
        case procs = "proc_snapshots"
        case agents = "agent_snapshots"
        case diskCapacity = "disk_capacity"
        case diskIO = "disk_io"

        /// The charts of a local or SSH host show 30 days of samples. The
        /// other tables fill the 2 h live series again after a restart.
        var retention: TimeInterval { self == .samples ? 30 * 86_400 : 2 * 3_600 }
    }

    private let db: SQLiteDB

    /// Reads and writes RFC3339-UTC dates with the parser of live samples.
    /// `ISO8601DateFormatter` is slow, and this runs for each poll.
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            if let parsed = SampleCodec.parseRFC3339UTC(s) { return parsed }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "invalid ts: \(s)")
        }
        return d
    }()
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(SampleCodec.formatRFC3339UTC(date))
        }
        return e
    }()

    init(url: URL) {
        db = SQLiteDB(url: url, label: "com.towertail.history", schema: """
        CREATE TABLE IF NOT EXISTS samples (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            cpu REAL,
            mem REAL,
            disk REAL,
            net REAL,
            rx_mbps REAL,
            tx_mbps REAL
        );
        CREATE INDEX IF NOT EXISTS idx_samples_node_ts ON samples(node_id, ts);
        CREATE TABLE IF NOT EXISTS proc_snapshots (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            root INTEGER NOT NULL,
            items_json BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_proc_snapshots_node_ts ON proc_snapshots(node_id, ts);
        CREATE TABLE IF NOT EXISTS agent_snapshots (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            list_json BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_agent_snapshots_node_ts ON agent_snapshots(node_id, ts);
        CREATE TABLE IF NOT EXISTS disk_capacity (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            mount TEXT NOT NULL,
            frac REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_disk_capacity_node_ts ON disk_capacity(node_id, ts);
        CREATE TABLE IF NOT EXISTS disk_io (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            device TEXT NOT NULL,
            read_mbps REAL NOT NULL,
            write_mbps REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_disk_io_node_ts ON disk_io(node_id, ts);
        """)
        // Newer columns. A statement fails with no harm when the column exists.
        for column in ["procs", "health_score", "load_1", "nfs_mounts_h", "nfs_resets_h"] {
            db.sync { _ = db.run("ALTER TABLE samples ADD COLUMN \(column) REAL;") }
        }
    }

    /// Append a point for a node. Called from any context; non-blocking.
    func append(nodeID: UUID, point: HistoryPoint) {
        write(.samples, nodeID, point.t) { db in
            db.run(
                """
                INSERT INTO samples (node_id, ts, cpu, mem, disk, net, rx_mbps, tx_mbps, procs, health_score, load_1,
                                     nfs_mounts_h, nfs_resets_h)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                nodeID, point.t, point.cpu, point.mem, point.disk, point.net, point.rxMBps, point.txMBps,
                point.procs, point.score, point.load, point.nfsMounts, point.nfsResets
            )
        }
    }

    /// Runs `insert` on the queue, then deletes rows older than the retention.
    private func write(_ table: Table, _ node: UUID, _ t: Date, insert: @escaping @Sendable (SQLiteDB) -> Void) {
        db.async { [db] in
            insert(db)
            // A host clock that is ahead must not delete good rows.
            Self.delete(table, node, before: min(t, Date()) - table.retention, in: db)
        }
    }

    /// Deletes one step of rows, oldest first. True when more rows can be left.
    @discardableResult
    private static func delete(_ table: Table, _ node: UUID, before: Date, in db: SQLiteDB) -> Bool {
        db.run(
            """
            DELETE FROM \(table.rawValue) WHERE rowid IN (
                SELECT rowid FROM \(table.rawValue) WHERE node_id = ? AND ts < ? ORDER BY ts LIMIT ?
            );
            """,
            node, before, deleteStep
        ) == deleteStep
    }

    /// Load the most recent rows for a node, oldest first.
    func loadRecent(nodeID: UUID) -> [HistoryPoint] {
        db.sync {
            db.rows(
                """
                SELECT ts, cpu, mem, disk, net, rx_mbps, tx_mbps, procs, health_score, load_1,
                       nfs_mounts_h, nfs_resets_h
                FROM samples WHERE node_id = ?
                ORDER BY ts DESC LIMIT ?;
                """,
                nodeID, Self.maxRowsPerNode, make: HistoryPoint.init(row:)
            )
        }.reversed()
    }

    /// Rows of a time range, averaged in `maxPoints` equal steps, oldest first.
    /// A step with no rows gives no point.
    func loadRange(nodeID: UUID, from: Date, to: Date, maxPoints: Int) -> [HistoryPoint] {
        let span = to.timeIntervalSince(from)
        guard maxPoints > 0, span > 0 else { return [] }
        return db.sync {
            db.rows(
                """
                SELECT AVG(ts), AVG(cpu), AVG(mem), AVG(disk), AVG(net), AVG(rx_mbps), AVG(tx_mbps),
                       AVG(procs), AVG(health_score), AVG(load_1), AVG(nfs_mounts_h), AVG(nfs_resets_h),
                       MIN(CAST((ts - ?1) / ?2 AS INTEGER), ?3) AS b
                FROM samples WHERE node_id = ?4 AND ts >= ?1 AND ts <= ?5
                GROUP BY b ORDER BY b;
                """,
                from, span / Double(maxPoints), maxPoints - 1, nodeID, to, make: HistoryPoint.init(row:)
            )
        }
    }

    /// The span of the last NFS mount churn at or over `warn` that ended at
    /// most `lookback` seconds before `before`. A gap of more than 2 minutes
    /// ends the span. Nil when there is none. The panic link uses it.
    func nfsSpan(nodeID: UUID, before: Date, warn: Double, lookback: TimeInterval = 600) -> DateInterval? {
        let rows = db.sync {
            db.rows(
                """
                SELECT ts, nfs_mounts_h FROM samples
                WHERE node_id = ? AND ts <= ? AND nfs_mounts_h IS NOT NULL
                ORDER BY ts DESC LIMIT ?;
                """,
                nodeID, before, Self.maxRowsPerNode
            ) { row in row.double(1).map { (t: row.date(0), mounts: $0) } }
        }
        var end: Date?
        var start: Date?
        for row in rows {
            if let start, start.timeIntervalSince(row.t) > Self.nfsSpanGap { break }
            guard row.mounts >= warn else {
                if start != nil { break }
                continue
            }
            if end == nil {
                guard before.timeIntervalSince(row.t) <= lookback else { return nil }
                end = row.t
            }
            start = row.t
        }
        guard let start, let end else { return nil }
        return DateInterval(start: start, end: end)
    }

    /// Deletes all rows of a node, in steps. A host that moves to Cloud
    /// keeps its history in the cloud only.
    func deleteNode(nodeID: UUID) {
        db.async { [self] in
            if Table.allCases.contains(where: { Self.delete($0, nodeID, before: .distantFuture, in: db) }) {
                db.async(after: Self.stepPause) { [self] in deleteNode(nodeID: nodeID) }
            }
        }
    }

    /// Deletes the old rows of all hosts, also of hosts that get no more
    /// samples. Then it makes the file smaller. It works in steps, so that
    /// other callers do not wait for it.
    func removeOldRows() {
        db.async { [self] in
            let now = Date()
            let more = Table.allCases.contains { table in
                nodes(in: table).contains { Self.delete(table, $0, before: now - table.retention, in: db) }
            }
            if more { db.async(after: Self.stepPause) { [self] in removeOldRows() } } else { compact() }
        }
    }

    /// Tries again later when a caller stopped the VACUUM.
    private func compact() {
        if !db.compact() { db.async(after: 600) { [self] in compact() } }
    }

    /// Steps through the index. A plain DISTINCT reads each row.
    private func nodes(in table: Table) -> [UUID] {
        db.rows("""
        WITH RECURSIVE n(id) AS (
            SELECT MIN(node_id) FROM \(table.rawValue)
            UNION ALL
            SELECT (SELECT MIN(node_id) FROM \(table.rawValue) WHERE node_id > n.id) FROM n WHERE n.id IS NOT NULL
        )
        SELECT id FROM n WHERE id IS NOT NULL;
        """) { $0.text(0).flatMap(UUID.init(uuidString:)) }
    }

    /// Persist a process snapshot. The items are JSON, so new fields of
    /// `ProcSample` need no schema change. The encode is slow, so it runs on
    /// the queue.
    func appendProcs(nodeID: UUID, t: Date, root: Bool, items: [ProcSample]) {
        write(.procs, nodeID, t) { db in
            guard let payload = try? Self.encoder.encode(items) else { return }
            db.run("INSERT INTO proc_snapshots (node_id, ts, root, items_json) VALUES (?, ?, ?, ?);", nodeID, t, root, payload)
        }
    }

    struct ProcHistoryRow: Sendable {
        let t: Date
        let root: Bool
        let items: [ProcSample]
    }

    /// Load the process snapshots of the retention for a node, oldest first.
    /// The JSON decodes outside the queue, so main-thread reads do not wait on it.
    func loadRecentProcs(nodeID: UUID) -> [ProcHistoryRow] {
        recent(.procs, "root, items_json", nodeID) { row in
            row.data(2).map { (t: row.date(0), root: row.int(1) != 0, data: $0) }
        }.map { r in
            ProcHistoryRow(t: r.t, root: r.root, items: (try? Self.decoder.decode([ProcSample].self, from: r.data)) ?? [])
        }
    }

    /// The rows of a node inside the retention, oldest first. Column 0 is the time.
    private func recent<T>(_ table: Table, _ columns: String, _ node: UUID, make: (SQLiteRow) -> T?) -> [T] {
        db.sync {
            db.rows(
                "SELECT ts, \(columns) FROM \(table.rawValue) WHERE node_id = ? AND ts >= ? ORDER BY ts;",
                node, Date() - table.retention, make: make
            )
        }
    }

    /// Persists one `agents` block as JSON.
    func appendAgents(nodeID: UUID, t: Date, list: AgentList) {
        write(.agents, nodeID, t) { db in
            guard let payload = try? Self.encoder.encode(list) else { return }
            db.run("INSERT INTO agent_snapshots (node_id, ts, list_json) VALUES (?, ?, ?);", nodeID, t, payload)
        }
    }

    struct AgentHistoryRow: Sendable {
        let t: Date
        let list: AgentList
    }

    /// Loads the agent snapshots of the retention, oldest first.
    /// The JSON decodes outside the queue.
    func loadRecentAgents(nodeID: UUID) -> [AgentHistoryRow] {
        recent(.agents, "list_json", nodeID) { row in
            row.data(1).map { (t: row.date(0), data: $0) }
        }.compactMap { r in
            (try? Self.decoder.decode(AgentList.self, from: r.data)).map { AgentHistoryRow(t: r.t, list: $0) }
        }
    }

    /// Append one per-mount capacity snapshot, as the used fraction of each mount.
    func appendDiskCapacity(nodeID: UUID, t: Date, mounts: [DiskSample]) {
        guard !mounts.isEmpty else { return }
        let rows: [(mount: String, frac: Double)] = mounts.map { d in
            let f = d.total > 0 ? Double(d.used) / Double(d.total) : 0
            return (d.mount, Swift.min(Swift.max(f, 0), 1))
        }
        write(.diskCapacity, nodeID, t) { db in
            for row in rows {
                db.run("INSERT INTO disk_capacity (node_id, ts, mount, frac) VALUES (?, ?, ?, ?);", nodeID, t, row.mount, row.frac)
            }
        }
    }

    /// Append one per-device disk I/O snapshot in MB/s. The scalar total is
    /// a row with `device = ""`.
    func appendDiskIO(
        nodeID: UUID, t: Date,
        totalReadBps: Int64, totalWriteBps: Int64,
        devices: [DiskIODevice]?
    ) {
        let rows = [("", Self.bytesToMBps(totalReadBps), Self.bytesToMBps(totalWriteBps))]
            + (devices ?? []).map { ($0.name, Self.bytesToMBps($0.readBps), Self.bytesToMBps($0.writeBps)) }
        write(.diskIO, nodeID, t) { db in
            for (device, read, write) in rows {
                db.run(
                    "INSERT INTO disk_io (node_id, ts, device, read_mbps, write_mbps) VALUES (?, ?, ?, ?, ?);",
                    nodeID, t, device, read, write
                )
            }
        }
    }

    struct DiskCapacityRow: Sendable {
        let t: Date
        let mount: String
        let frac: Double
    }

    struct DiskIORow: Sendable {
        let t: Date
        /// Empty string means the cross-device scalar total.
        let device: String
        let readMBps: Double
        let writeMBps: Double
    }

    /// Load the per-mount capacity rows of the retention, oldest first.
    func loadRecentDiskCapacity(nodeID: UUID) -> [DiskCapacityRow] {
        recent(.diskCapacity, "mount, frac", nodeID) { row in
            guard let mount = row.text(1), let frac = row.double(2) else { return nil }
            return DiskCapacityRow(t: row.date(0), mount: mount, frac: frac)
        }
    }

    /// Load the per-device I/O rows of the retention, oldest first.
    func loadRecentDiskIO(nodeID: UUID) -> [DiskIORow] {
        recent(.diskIO, "device, read_mbps, write_mbps", nodeID) { row in
            guard let device = row.text(1), let read = row.double(2), let write = row.double(3) else { return nil }
            return DiskIORow(t: row.date(0), device: device, readMBps: read, writeMBps: write)
        }
    }

    static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Towertail", isDirectory: true)
            .appendingPathComponent("history.sqlite")
    }

    private static func bytesToMBps(_ b: Int64) -> Double {
        Double(Swift.max(b, 0)) / 1_048_576.0
    }
}

struct HistoryPoint: Sendable, Equatable {
    let t: Date
    let cpu: Double?
    let mem: Double?
    let disk: Double?
    let net: Double?
    let rxMBps: Double?
    let txMBps: Double?
    /// Raw process count; nil for rows written before it existed.
    var procs: Double? = nil
    /// Health score (0 to 100); nil for rows written before it existed.
    var score: Double? = nil
    /// Load average over 1 min.
    var load: Double? = nil
    /// The highest NFS mounts and resets each hour of any source.
    var nfsMounts: Double? = nil
    var nfsResets: Double? = nil
}

private extension HistoryPoint {
    /// Column 0 is the time. The value columns follow in the order of the properties.
    init(row: SQLiteRow) {
        self.init(
            t: row.date(0), cpu: row.double(1), mem: row.double(2), disk: row.double(3), net: row.double(4),
            rxMBps: row.double(5), txMBps: row.double(6), procs: row.double(7), score: row.double(8),
            load: row.double(9), nfsMounts: row.double(10), nfsResets: row.double(11)
        )
    }
}
