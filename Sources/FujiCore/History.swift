import Foundation
import SQLite3

public enum TransferStatus: String, Sendable {
    case imported, duplicate, failed, cancelled, filtered
}

public struct HistoryRecord: Identifiable, Sendable {
    public var id: Int64
    public var cameraID: String
    public var filename: String
    public var bytes: Int64?
    public var captureDate: Date?
    public var date: Date
    public var path: String?
    public var checksum: String?
    public var status: TransferStatus
    public var detail: String?
}

public struct HistorySession: Identifiable, Sendable {
    public var id: String
    public var camera: String
    public var started: Date
    public var finished: Date?
    public var automatic: Bool
    public var imported: Int
    public var duplicates: Int
    public var failed: Int
    public var bytes: Int64
    public var destination: String
}

public actor HistoryStore {
    private final class Database {
        let handle: OpaquePointer
        init(_ url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var handle: OpaquePointer?
            let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
            guard result == SQLITE_OK, let handle else {
                if let handle { sqlite3_close(handle) }
                throw StoreError(message: "Could not open import history", code: result)
            }
            self.handle = handle
        }
        deinit { sqlite3_close(handle) }
    }

    private struct StoreError: LocalizedError {
        var message: String
        var code: Int32
        var errorDescription: String? { "\(message) (SQLite \(code))." }
    }
    private enum Value { case text(String), integer(Int64), number(Double), null }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let database: Database

    public init(url: URL) throws {
        database = try Database(url)
        let handle = database.handle
        let schema = """
        PRAGMA foreign_keys=ON;
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS sessions (
          id TEXT PRIMARY KEY, camera_id TEXT NOT NULL, camera TEXT NOT NULL, started REAL NOT NULL,
          finished REAL, automatic INTEGER NOT NULL, destination TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS files (
          id INTEGER PRIMARY KEY, session_id TEXT NOT NULL REFERENCES sessions(id),
          camera_id TEXT NOT NULL, filename TEXT NOT NULL, bytes INTEGER, capture REAL,
          imported_at REAL NOT NULL, path TEXT, sha TEXT, status TEXT NOT NULL, fingerprint TEXT, detail TEXT
        );
        CREATE INDEX IF NOT EXISTS file_identity ON files(camera_id, fingerprint) WHERE status IN ('imported','duplicate');
        CREATE INDEX IF NOT EXISTS file_hash ON files(sha) WHERE status = 'imported';
        """
        sqlite3_busy_timeout(handle, 3000)
        let result = sqlite3_exec(handle, schema, nil, nil, nil)
        if result != SQLITE_OK { throw StoreError(message: String(cString: sqlite3_errmsg(handle)), code: result) }
    }

    public func begin(camera: Camera, automatic: Bool, destination: URL, now: Date = Date()) throws -> String {
        let id = UUID().uuidString
        try execute("INSERT INTO sessions(id,camera_id,camera,started,automatic,destination) VALUES(?,?,?,?,?,?)",
                    [.text(id), .text(camera.id), .text(camera.name), .number(now.timeIntervalSince1970),
                     .integer(automatic ? 1 : 0), .text(destination.path)])
        return id
    }

    public func finish(session: String) throws {
        try execute("UPDATE sessions SET finished=? WHERE id=?", [.number(Date().timeIntervalSince1970), .text(session)])
    }

    public func record(session: String, camera: Camera, file: CameraFile, status: TransferStatus,
                       path: URL? = nil, sha: String? = nil, detail: String? = nil,
                       fingerprint: String? = nil) throws {
        try execute("""
            INSERT INTO files(session_id,camera_id,filename,bytes,capture,imported_at,path,sha,status,fingerprint,detail)
            VALUES(?,?,?,?,?,?,?,?,?,?,?)
            """, [
                .text(session), .text(camera.id), .text(file.filename), file.bytes.map(Value.integer) ?? .null,
                file.captureDate.map { .number($0.timeIntervalSince1970) } ?? .null, .number(Date().timeIntervalSince1970),
                path.map { .text($0.path) } ?? .null, sha.map(Value.text) ?? .null, .text(status.rawValue),
                fingerprint.map(Value.text) ?? .null, detail.map(Value.text) ?? .null
            ])
    }

    public func lastSuccessfulImport(cameraID: String) throws -> Date? {
        let query = "SELECT MAX(s.finished) FROM sessions s WHERE s.camera_id=? AND EXISTS (SELECT 1 FROM files f WHERE f.session_id=s.id AND f.status='imported') AND NOT EXISTS (SELECT 1 FROM files f WHERE f.session_id=s.id AND f.status IN ('failed','cancelled'))"
        return try rows(query, [.text(cameraID)]) { Self.date($0, 0) }.first ?? nil
    }

    public func knownFingerprints(cameraID: String) throws -> [String: String] {
        let query = "SELECT fingerprint, path, bytes FROM files WHERE camera_id=? AND status IN ('imported','duplicate') AND fingerprint IS NOT NULL ORDER BY id"
        return try rows(query, [.text(cameraID)]) { column in
            (Self.string(column, 0) ?? "", Self.string(column, 1) ?? "", sqlite3_column_int64(column, 2))
        }.reduce(into: [:]) { index, pair in
            let url = URL(fileURLWithPath: pair.1)
            if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true, values.fileSize.map(Int64.init) == pair.2 {
                index[pair.0] = pair.1
            }
        }
    }

    public func duplicate(checksum: String) throws -> URL? {
        try rows("SELECT path FROM files WHERE status='imported' AND sha=? ORDER BY id DESC", [.text(checksum)]) {
            Self.string($0, 0)
        }.compactMap { $0 }
         .first { FileManager.default.fileExists(atPath: $0) }
         .map { URL(fileURLWithPath: $0) }
    }

    public func sessions() throws -> [HistorySession] {
        try rows("""
            SELECT s.id,s.camera,s.started,s.finished,s.automatic,s.destination,
                SUM(CASE WHEN f.status='imported' THEN 1 ELSE 0 END),
                SUM(CASE WHEN f.status='duplicate' THEN 1 ELSE 0 END),
                SUM(CASE WHEN f.status='failed' THEN 1 ELSE 0 END),
                SUM(CASE WHEN f.status='imported' THEN f.bytes ELSE 0 END)
            FROM sessions s LEFT JOIN files f ON f.session_id=s.id
            GROUP BY s.id ORDER BY s.started DESC LIMIT 200
            """, []) { row in
            HistorySession(id: Self.string(row, 0) ?? "", camera: Self.string(row, 1) ?? "",
                started: Date(timeIntervalSince1970: sqlite3_column_double(row, 2)), finished: Self.date(row, 3),
                automatic: sqlite3_column_int(row, 4) != 0, imported: Int(sqlite3_column_int(row, 6)),
                duplicates: Int(sqlite3_column_int(row, 7)), failed: Int(sqlite3_column_int(row, 8)),
                bytes: sqlite3_column_int64(row, 9), destination: Self.string(row, 5) ?? "")
        }
    }

    public func records(session: String) throws -> [HistoryRecord] {
        try rows("""
            SELECT id,camera_id,filename,bytes,capture,imported_at,path,sha,status,detail
            FROM files WHERE session_id=? ORDER BY id
            """, [.text(session)]) { row in
            HistoryRecord(id: sqlite3_column_int64(row, 0), cameraID: Self.string(row, 1) ?? "",
                filename: Self.string(row, 2) ?? "", bytes: sqlite3_column_type(row, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(row, 3),
                captureDate: Self.date(row, 4), date: Date(timeIntervalSince1970: sqlite3_column_double(row, 5)),
                path: Self.string(row, 6), checksum: Self.string(row, 7),
                status: TransferStatus(rawValue: Self.string(row, 8) ?? "") ?? .failed, detail: Self.string(row, 9))
        }
    }

    private static func string(_ statement: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }

    private static func date(_ statement: OpaquePointer, _ index: Int32) -> Date? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, index))
    }

    private func statement<T>(_ sql: String, _ values: [Value], perform: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        let code = sqlite3_prepare_v2(database.handle, sql, -1, &prepared, nil)
        guard code == SQLITE_OK, let prepared else { throw error(code) }
        defer { sqlite3_finalize(prepared) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let result = switch value {
            case let .text(value): sqlite3_bind_text(prepared, position, value, -1, Self.transient)
            case let .integer(value): sqlite3_bind_int64(prepared, position, value)
            case let .number(value): sqlite3_bind_double(prepared, position, value)
            case .null: sqlite3_bind_null(prepared, position)
            }
            guard result == SQLITE_OK else { throw error(result) }
        }
        return try perform(prepared)
    }

    private func execute(_ sql: String, _ values: [Value]) throws {
        try statement(sql, values) {
            let code = sqlite3_step($0)
            guard code == SQLITE_DONE else { throw error(code) }
        }
    }

    private func rows<T>(_ sql: String, _ values: [Value], transform: (OpaquePointer) -> T) throws -> [T] {
        try statement(sql, values) {
            var results: [T] = []
            while true {
                let code = sqlite3_step($0)
                if code == SQLITE_DONE { return results }
                guard code == SQLITE_ROW else { throw error(code) }
                results.append(transform($0))
            }
        }
    }

    private func error(_ code: Int32) -> StoreError {
        StoreError(message: String(cString: sqlite3_errmsg(database.handle)), code: code)
    }
}
