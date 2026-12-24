import CryptoKit
import Foundation
import SQLite3

/// AI Panel's local, per-request accounting table. No message bodies are selected.
final class QoderUsageIndex {
    struct Row: Codable, Equatable {
        let sessionHash: String
        let requestHash: String
        let timestamp: Date
        let selection: String
        let tokens: UsageRecord.TokenUsage
    }

    let read: (Set<String>) -> [Row]

    init(read: @escaping (Set<String>) -> [Row] = QoderUsageIndex.readDatabase) {
        self.read = read
    }

    static func fingerprint(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    static let query = """
        SELECT session_id, request_id, gmt_create, COALESCE(NULLIF(model_id, ''), model),
               input_tokens, output_tokens, COALESCE(cache_read_tokens, 0),
               COALESCE(cache_write_tokens, 0), total_tokens
          FROM session_model_usage
         WHERE client_type IN ('Qoder', 'qoder-cli') AND total_tokens > 0
           AND LOWER(TRIM(COALESCE(model, ''))) NOT IN ('auto', 'ultimate', 'efficient', 'fast')
        """

    private static func readDatabase(sessions: Set<String>) -> [Row] {
        let databaseURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".r2c/logs/session-capture.db")
        guard let info = try? databaseURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink == false else { return [] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_db_readonly(db, "main") == 1 else { return [] }
        sqlite3_busy_timeout(db, 500)
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard !sessions.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: sessions.count).joined(separator: ",")
        let sql = query + " AND session_id IN (\(placeholders)) ORDER BY gmt_create, request_id"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_stmt_readonly(stmt) != 0 else { return [] }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, session) in sessions.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(i + 1), session, -1, transient) == SQLITE_OK else { return [] }
        }
        return Self.decode(from: stmt, sessions: sessions)
    }

    static func decode(from stmt: OpaquePointer?, sessions: Set<String>) -> [Row] {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(stmt, column).map { String(cString: $0) }
        }
        var records = [Row]()
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return records }
            guard step == SQLITE_ROW else { return [] }
            guard let session = text(0), sessions.contains(session),
                  let request = text(1), !request.isEmpty,
                  let stamp = text(2), let date = fractional.date(from: stamp) ?? whole.date(from: stamp),
                  let key = text(3), !key.isEmpty, !QoderModelResolver.isRoute(key),
                  (4...8).allSatisfy({ sqlite3_column_type(stmt, $0) == SQLITE_INTEGER &&
                      (0...Int64(Int32.max)).contains(sqlite3_column_int64(stmt, $0)) }) else { continue }
            // This table already splits fresh input from cache reads and writes.
            let tokens = UsageRecord.TokenUsage(input: Int(sqlite3_column_int64(stmt, 4)),
                output: Int(sqlite3_column_int64(stmt, 5)), cacheWrite5m: Int(sqlite3_column_int64(stmt, 7)),
                cacheWrite1h: 0, cacheRead: Int(sqlite3_column_int64(stmt, 6)))
            guard tokens.total > 0, tokens.total == sqlite3_column_int64(stmt, 8) else { continue }
            records.append(Row(sessionHash: fingerprint(session), requestHash: fingerprint("request:\(request)"),
                               timestamp: date, selection: key, tokens: tokens))
        }
    }
}
