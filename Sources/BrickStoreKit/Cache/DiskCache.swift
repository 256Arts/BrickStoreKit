import Foundation
import SQLite3
import Synchronization

/// A small SQLite blob store with an update and a last-access time per entry — the on-disk half of the
/// picture and price guide caches (same `id/updated/accessed/data` layout as the desktop app's
/// `picture_cache.sqlite` and `priceguide_cache.sqlite`).
///
/// Calls are synchronous and serialized; each is a single indexed row read or write.
final class DiskCache: Sendable {
    struct Entry: Equatable, Sendable {
        /// `nil` when stored as an empty blob (e.g. "this item has no picture").
        var data: Data?
        var updated: Date
    }

    enum Error: Swift.Error, CustomStringConvertible {
        case sqlite(String)
        var description: String { switch self { case let .sqlite(m): "SQLite: \(m)" } }
    }

    let url: URL
    private let db: Mutex<Connection>

    /// Opens (or creates) the cache file. A file that can't be opened is deleted and recreated: it only
    /// ever holds data that can be downloaded again.
    init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let connection: Connection
        do {
            connection = try Connection(path: url.path(percentEncoded: false))
        } catch {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path(percentEncoded: false) + suffix)
            }
            connection = try Connection(path: url.path(percentEncoded: false))
        }
        db = Mutex(connection)
    }

    func entry(for id: String, now: Date = .now) -> Entry? {
        db.withLock { c in
            guard let row = try? c.query("SELECT updated, data FROM cache WHERE id = ?1", [.text(id)]).first else { return nil }
            try? c.run("UPDATE cache SET accessed = ?1 WHERE id = ?2", [.int(now.millis), .text(id)])
            guard case let .int(updated) = row[0] else { return nil }
            let data: Data? = if case let .blob(d) = row[1], !d.isEmpty { d } else { nil }
            return Entry(data: data, updated: Date(millis: updated))
        }
    }

    func store(_ entry: Entry, for id: String, now: Date = .now) {
        db.withLock { c in
            try? c.run("""
                INSERT INTO cache(id, updated, accessed, data) VALUES(?1, ?2, ?3, ?4)
                ON CONFLICT(id) DO UPDATE SET updated = excluded.updated, accessed = excluded.accessed, data = excluded.data
                """, [.text(id), .int(entry.updated.millis), .int(now.millis), .blob(entry.data ?? Data())])
        }
    }

    func remove(_ id: String) {
        db.withLock { c in try? c.run("DELETE FROM cache WHERE id = ?1", [.text(id)]) }
    }

    func removeAll() {
        db.withLock { c in try? c.run("DELETE FROM cache"); try? c.run("VACUUM") }
    }

    var count: Int {
        db.withLock { c in
            guard case let .int(n)? = try? c.query("SELECT COUNT(*) FROM cache").first?[0] else { return 0 }
            return Int(n)
        }
    }

    /// Total payload size in bytes.
    var dataSize: Int {
        db.withLock { c in
            guard case let .int(n)? = try? c.query("SELECT COALESCE(SUM(LENGTH(data)), 0) FROM cache").first?[0] else { return 0 }
            return Int(n)
        }
    }

    /// Drops the least recently accessed entries until the payload fits into `maxBytes`.
    func trim(toBytes maxBytes: Int) {
        db.withLock { c in
            guard let rows = try? c.query("SELECT id, LENGTH(data) FROM cache ORDER BY accessed DESC") else { return }
            var total = 0
            var drop: [String] = []
            for row in rows {
                guard case let .text(id) = row[0] else { continue }
                if case let .int(n) = row[1] { total += Int(n) }
                if total > maxBytes { drop.append(id) }
            }
            guard !drop.isEmpty else { return }
            try? c.run("BEGIN")
            for id in drop { try? c.run("DELETE FROM cache WHERE id = ?1", [.text(id)]) }
            try? c.run("COMMIT")
        }
    }
}

// MARK: - Minimal SQLite wrapper

private enum Value {
    case int(Int64), text(String), blob(Data), null
}

/// Owned exclusively by `DiskCache`'s mutex.
private final class Connection: @unchecked Sendable {
    private var handle: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            throw DiskCache.Error.sqlite(message)
        }
        do {
            try run("PRAGMA journal_mode = WAL")
            try run("""
                CREATE TABLE IF NOT EXISTS cache (id TEXT NOT NULL PRIMARY KEY, updated INTEGER NOT NULL, \
                accessed INTEGER NOT NULL, data BLOB) WITHOUT ROWID
                """)
            // Probe: a corrupt file opens fine and only fails here.
            _ = try query("SELECT COUNT(*) FROM cache")
        } catch {
            sqlite3_close(handle)
            handle = nil
            throw error
        }
    }

    deinit { sqlite3_close(handle) }

    func run(_ sql: String, _ args: [Value] = []) throws {
        _ = try query(sql, args)
    }

    func query(_ sql: String, _ args: [Value] = []) throws -> [[Value]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw error() }
        defer { sqlite3_finalize(stmt) }
        for (i, arg) in args.enumerated() {
            let index = Int32(i + 1)
            switch arg {
            case let .int(v): sqlite3_bind_int64(stmt, index, v)
            case let .text(v): sqlite3_bind_text(stmt, index, v, -1, Self.transient)
            case let .blob(v): v.withUnsafeBytes { _ = sqlite3_bind_blob(stmt, index, $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32($0.count), Self.transient) }
            case .null: sqlite3_bind_null(stmt, index)
            }
        }
        var rows: [[Value]] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(stmt)).map { col in
                    switch sqlite3_column_type(stmt, col) {
                    case SQLITE_INTEGER: .int(sqlite3_column_int64(stmt, col))
                    case SQLITE_TEXT: .text(String(cString: sqlite3_column_text(stmt, col)))
                    case SQLITE_BLOB:
                        if let p = sqlite3_column_blob(stmt, col) { .blob(Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, col)))) } else { .blob(Data()) }
                    default: .null
                    }
                })
            case SQLITE_DONE: return rows
            default: throw error()
            }
        }
    }

    private func error() -> DiskCache.Error { .sqlite(String(cString: sqlite3_errmsg(handle))) }
}

extension Date {
    var millis: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
    init(millis: Int64) { self.init(timeIntervalSince1970: Double(millis) / 1000) }
}
