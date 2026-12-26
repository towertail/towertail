import Foundation
import os
import SQLite3

/// A value that a statement can bind.
protocol SQLiteValue {
    func bind(to stmt: OpaquePointer?, at i: Int32)
}

private let sqliteTransient = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)

extension Double: SQLiteValue {
    func bind(to stmt: OpaquePointer?, at i: Int32) { sqlite3_bind_double(stmt, i, self) }
}

extension Int64: SQLiteValue {
    func bind(to stmt: OpaquePointer?, at i: Int32) { sqlite3_bind_int64(stmt, i, self) }
}

extension Int: SQLiteValue {
    func bind(to stmt: OpaquePointer?, at i: Int32) { sqlite3_bind_int64(stmt, i, Int64(self)) }
}

extension Bool: SQLiteValue {
    func bind(to stmt: OpaquePointer?, at i: Int32) { sqlite3_bind_int(stmt, i, self ? 1 : 0) }
}

extension String: SQLiteValue {
    func bind(to stmt: OpaquePointer?, at i: Int32) { sqlite3_bind_text(stmt, i, self, -1, sqliteTransient) }
}

extension UUID: SQLiteValue {
    func bind(to stmt: OpaquePointer?, at i: Int32) { uuidString.bind(to: stmt, at: i) }
}

/// Stored as seconds since 1970.
extension Date: SQLiteValue {
    func bind(to stmt: OpaquePointer?, at i: Int32) { timeIntervalSince1970.bind(to: stmt, at: i) }
}

extension Data: SQLiteValue {
    func bind(to stmt: OpaquePointer?, at i: Int32) {
        _ = withUnsafeBytes { sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32(count), sqliteTransient) }
    }
}

/// The current row of a query. Column numbers start at 0.
struct SQLiteRow {
    fileprivate let stmt: OpaquePointer

    func double(_ i: Int32) -> Double? {
        sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, i)
    }

    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }

    func date(_ i: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(stmt, i)) }

    func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }

    func data(_ i: Int32) -> Data? {
        sqlite3_column_blob(stmt, i).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, i))) }
    }
}

/// One connection to a SQLite file. A serial queue guards the handle: call
/// `run`, `rows` and `compact` only inside `sync` or `async`.
final class SQLiteDB: @unchecked Sendable {
    /// `compact` does nothing when the free pages hold less than this.
    private static let minFreeBytes: Int64 = 256 << 20
    /// The callers in `sync`, over all connections. A VACUUM stops for them.
    private static let waiting = OSAllocatedUnfairLock(initialState: 0)

    private let queue: DispatchQueue
    private var db: OpaquePointer?
    /// Compiled statements by SQL text.
    private var statements: [String: OpaquePointer] = [:]

    init(url: URL, label: String, schema: String) {
        queue = DispatchQueue(label: label, qos: .utility)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            return
        }
        // The two stores share one file, so a connection can find it locked.
        sqlite3_busy_timeout(db, 5000)
        sqlite3_exec(db, schema, nil, nil, nil)
    }

    deinit {
        statements.values.forEach { sqlite3_finalize($0) }
        sqlite3_close(db)
    }

    func sync<T>(_ body: () -> T) -> T {
        Self.waiting.withLock { $0 += 1 }
        defer { Self.waiting.withLock { $0 -= 1 } }
        return queue.sync(execute: body)
    }

    func async(_ body: @escaping @Sendable () -> Void) { queue.async(execute: body) }

    func async(after seconds: Double, _ body: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + seconds, execute: body)
    }

    /// Runs a statement and gives the number of changed rows.
    @discardableResult
    func run(_ sql: String, _ args: SQLiteValue?...) -> Int {
        guard let stmt = prepare(sql, args) else { return 0 }
        defer { finish(stmt) }
        return sqlite3_step(stmt) == SQLITE_DONE ? Int(sqlite3_changes(db)) : 0
    }

    /// The rows of a query. A row for which `make` gives nil is left out.
    func rows<T>(_ sql: String, _ args: SQLiteValue?..., make: (SQLiteRow) -> T?) -> [T] {
        guard let stmt = prepare(sql, args) else { return [] }
        defer { finish(stmt) }
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let value = make(SQLiteRow(stmt: stmt)) { out.append(value) }
        }
        return out
    }

    private func prepare(_ sql: String, _ args: [SQLiteValue?]) -> OpaquePointer? {
        if statements[sql] == nil {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            statements[sql] = stmt
        }
        let stmt = statements[sql]
        for (i, arg) in args.enumerated() { arg?.bind(to: stmt, at: Int32(i + 1)) }
        return stmt
    }

    /// Ends the read lock and frees the bound copies.
    private func finish(_ stmt: OpaquePointer) {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
    }

    /// Gives the free pages back to the file system when they are much of
    /// the file. VACUUM locks the file for seconds, so it stops when a caller
    /// waits in `sync`. False means that it stopped.
    func compact() -> Bool {
        func pragma(_ name: String) -> Int64 { rows("PRAGMA \(name);") { $0.int(0) }.first ?? 0 }
        let free = pragma("freelist_count")
        guard free * 4 > pragma("page_count"), free * pragma("page_size") > Self.minFreeBytes else { return true }
        sqlite3_progress_handler(db, 1000, { _ in SQLiteDB.waiting.withLock { $0 } > 0 ? 1 : 0 }, nil)
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        return sqlite3_exec(db, "VACUUM;", nil, nil, nil) != SQLITE_INTERRUPT
    }
}
