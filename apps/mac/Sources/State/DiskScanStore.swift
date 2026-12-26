import Foundation
import Observation

/// One stored scan result.
struct DiskScanRecord: Sendable, Equatable {
    var nodeID: UUID
    /// The requested root: "~" for the home folder, else the path.
    var scope: String
    var finishedAt: Date
    var durationMs: Int64
    var result: DiskScanResult
}

/// A change of the user to the cleanup list, kept per node and scope.
struct CleanupPick: Sendable, Equatable {
    enum Kind: String, Sendable {
        /// A folder or file that the user added. The key is the absolute path.
        case mine
        /// A hidden recommendation. The key is `<rule id>|<rec path>`.
        case hidden
    }

    var kind: Kind
    var key: String
    /// Mine: the item is in the script.
    var on: Bool = true
    var addedAt: Date

    static func hiddenKey(_ rec: DiskRec) -> String { rec.ruleID + "|" + rec.path }
}

/// Keeps the last scan results in the SQLite file of `HistoryStore`
/// (table `disk_scan`, gzip JSON). For each node and scope, it keeps the
/// newest `keepPerScope` results and the newest result of each local day
/// for `keepDays` days. It also keeps the cleanup picks of the user
/// (table `disk_cleanup_pick`).
@Observable
@MainActor
final class DiskScanStore {
    static let keepPerScope = 3
    /// "Last 7 days" needs a result that is 7 days old.
    static let keepDays = 8

    /// Changes on each save, so that views reload.
    private(set) var revision = 0
    @ObservationIgnored private let db: SQLiteDB
    @ObservationIgnored private var cache: [String: [DiskScanRecord]] = [:]

    init(url: URL) {
        db = SQLiteDB(url: url, label: "com.towertail.diskscan", schema: """
        CREATE TABLE IF NOT EXISTS disk_scan (
            node_id TEXT NOT NULL,
            scope TEXT NOT NULL,
            finished_at REAL NOT NULL,
            duration_ms INTEGER NOT NULL,
            result_gz BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_disk_scan_node_scope ON disk_scan(node_id, scope, finished_at);
        CREATE TABLE IF NOT EXISTS disk_cleanup_pick (
            node_id TEXT NOT NULL,
            scope TEXT NOT NULL,
            kind TEXT NOT NULL,
            key TEXT NOT NULL,
            on_flag INTEGER NOT NULL,
            added_at REAL NOT NULL,
            PRIMARY KEY (node_id, scope, kind, key)
        );
        """)
    }

    func save(nodeID: UUID, scope: String, result: DiskScanResult, finishedAt: Date = Date()) {
        if let blob = Self.encode(result) {
            db.sync {
                db.run(
                    "INSERT INTO disk_scan (node_id, scope, finished_at, duration_ms, result_gz) VALUES (?, ?, ?, ?, ?);",
                    nodeID, scope, finishedAt, result.durationMs, blob
                )
                // Days are local days, counted back from the day of the newest row.
                db.run(
                    """
                    DELETE FROM disk_scan WHERE node_id = ?1 AND scope = ?2 AND rowid NOT IN (
                        SELECT rowid FROM disk_scan WHERE node_id = ?1 AND scope = ?2
                        ORDER BY finished_at DESC LIMIT ?3
                    ) AND rowid NOT IN (
                        SELECT rowid FROM (
                            SELECT rowid, date(finished_at, 'unixepoch', 'localtime') AS day,
                                ROW_NUMBER() OVER (
                                    PARTITION BY date(finished_at, 'unixepoch', 'localtime') ORDER BY finished_at DESC
                                ) AS n
                            FROM disk_scan WHERE node_id = ?1 AND scope = ?2
                        ) WHERE n = 1 AND day >= (
                            SELECT date(MAX(finished_at), 'unixepoch', 'localtime', '-' || (?4 - 1) || ' days')
                            FROM disk_scan WHERE node_id = ?1 AND scope = ?2
                        )
                    );
                    """,
                    nodeID, scope, Self.keepPerScope, Self.keepDays
                )
            }
        }
        changed()
    }

    /// Puts `result` in place of the latest result of the scope. A refresh
    /// uses it, so that the merged result keeps the time of the full scan.
    func replaceLatest(nodeID: UUID, scope: String, result: DiskScanResult) {
        if let blob = Self.encode(result) {
            db.sync {
                _ = db.run(
                    """
                    UPDATE disk_scan SET result_gz = ?3 WHERE rowid = (
                        SELECT rowid FROM disk_scan WHERE node_id = ?1 AND scope = ?2
                        ORDER BY finished_at DESC LIMIT 1
                    );
                    """,
                    nodeID, scope, blob
                )
            }
        }
        changed()
    }

    /// Newest first.
    func records(nodeID: UUID, scope: String? = nil) -> [DiskScanRecord] {
        _ = revision
        let key = "\(nodeID.uuidString)|\(scope ?? "*")"
        if let hit = cache[key] { return hit }
        let rows = db.sync {
            db.rows(
                """
                SELECT scope, finished_at, duration_ms, result_gz FROM disk_scan
                WHERE node_id = ?1 AND (?2 IS NULL OR scope = ?2) ORDER BY finished_at DESC;
                """,
                nodeID, scope
            ) { row -> DiskScanRecord? in
                guard let scope = row.text(0), let blob = row.data(3), let result = Self.decode(blob) else { return nil }
                return DiskScanRecord(
                    nodeID: nodeID, scope: scope, finishedAt: row.date(1), durationMs: row.int(2), result: result
                )
            }
        }
        cache[key] = rows
        return rows
    }

    func latest(nodeID: UUID, scope: String? = nil) -> DiskScanRecord? {
        records(nodeID: nodeID, scope: scope).first
    }

    /// Oldest first.
    func picks(nodeID: UUID, scope: String) -> [CleanupPick] {
        db.sync {
            db.rows(
                "SELECT kind, key, on_flag, added_at FROM disk_cleanup_pick WHERE node_id = ? AND scope = ? ORDER BY added_at, rowid;",
                nodeID, scope
            ) { row -> CleanupPick? in
                guard let kind = row.text(0).flatMap(CleanupPick.Kind.init(rawValue:)), let key = row.text(1) else { return nil }
                return CleanupPick(kind: kind, key: key, on: row.int(2) != 0, addedAt: row.date(3))
            }
        }
    }

    func savePick(_ p: CleanupPick, nodeID: UUID, scope: String) {
        db.sync {
            _ = db.run(
                """
                INSERT INTO disk_cleanup_pick (node_id, scope, kind, key, on_flag, added_at) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT (node_id, scope, kind, key) DO UPDATE SET on_flag = excluded.on_flag;
                """,
                nodeID, scope, p.kind.rawValue, p.key, p.on, p.addedAt
            )
        }
    }

    func removePick(_ kind: CleanupPick.Kind, key: String, nodeID: UUID, scope: String) {
        db.sync {
            _ = db.run(
                "DELETE FROM disk_cleanup_pick WHERE node_id = ? AND scope = ? AND kind = ? AND key = ?;",
                nodeID, scope, kind.rawValue, key
            )
        }
    }

    /// Deletes the results and the picks of a node.
    func removeAll(nodeID: UUID) {
        db.sync {
            db.run("DELETE FROM disk_scan WHERE node_id = ?;", nodeID)
            db.run("DELETE FROM disk_cleanup_pick WHERE node_id = ?;", nodeID)
        }
        changed()
    }

    private func changed() {
        cache.removeAll()
        revision += 1
    }

    private static func encode(_ result: DiskScanResult) -> Data? {
        (try? JSONEncoder().encode(result)).map { GzipEncoder.encode($0) ?? $0 }
    }

    private static func decode(_ blob: Data) -> DiskScanResult? {
        let json = GzipDecoder.isGzip(blob) ? (GzipDecoder.decode(blob) ?? blob) : blob
        return try? JSONDecoder().decode(DiskScanResult.self, from: json)
    }
}
