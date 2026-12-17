import Foundation
import SQLite3

///
public enum ReadOnlySQLite {
    public enum Failure: LocalizedError, Equatable {
        case unavailable(String)
        case corrupt(String)

        public var errorDescription: String? {
            switch self {
            case .unavailable(let detail): return "数据库暂时打不开或正被占用（\(detail)）"
            case .corrupt(let detail): return "数据库文件无法解析（\(detail)）"
            }
        }
    }

    public enum Strategy: Equatable {
        case readOnly
        case queryOnly
        case immutable
    }

    private struct AttemptFailure: Error {
        let code: Int32
        let detail: String
    }

    public static func isTransient(_ code: Int32) -> Bool {
        // SQLITE_READONLY_ROLLBACK = SQLITE_READONLY | (6 << 8)
        if code == (SQLITE_READONLY | (6 << 8)) { return true }
        switch code & 0xFF {
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_CANTOPEN, SQLITE_PROTOCOL: return true
        default: return false
        }
    }

    public static func open(
        _ url: URL,
        busyTimeout: Int32 = 1_000,
        allowWritableHandle: Bool = true
    ) throws -> OpaquePointer {
        var failures: [AttemptFailure] = []
        for strategy in strategies(for: url, allowWritableHandle: allowWritableHandle) {
            switch attempt(url, strategy, busyTimeout) {
            case .success(let db): return db
            case .failure(let failure): failures.append(failure)
            }
        }
        let detail = failures.last?.detail ?? "没有可用的句柄"
        if failures.contains(where: { isTransient($0.code) }) { throw Failure.unavailable(detail) }
        throw Failure.corrupt(detail)
    }

    private static func strategies(for url: URL, allowWritableHandle: Bool) -> [Strategy] {
        var list: [Strategy] = [.readOnly]
        if allowWritableHandle { list.append(.queryOnly) }
        if !FileManager.default.fileExists(atPath: url.path + "-wal") { list.append(.immutable) }
        return list
    }

    private static func attempt(
        _ url: URL,
        _ strategy: Strategy,
        _ busyTimeout: Int32
    ) -> Result<OpaquePointer, AttemptFailure> {
        var path = url.path
        var flags = SQLITE_OPEN_FULLMUTEX
        switch strategy {
        case .readOnly:
            flags |= SQLITE_OPEN_READONLY
        case .queryOnly:
            flags |= SQLITE_OPEN_READWRITE
        case .immutable:
            guard let uri = immutableURI(url) else {
                return .failure(AttemptFailure(code: SQLITE_CANTOPEN, detail: "无法构造只读 URI"))
            }
            path = uri
            flags |= SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        }
        var pointer: OpaquePointer?
        let code = sqlite3_open_v2(path, &pointer, flags, nil)
        guard code == SQLITE_OK, let db = pointer else {
            if let pointer { sqlite3_close_v2(pointer) }
            return .failure(AttemptFailure(code: code, detail: "打开失败"))
        }
        sqlite3_busy_timeout(db, busyTimeout)
        if strategy == .queryOnly, sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil) != SQLITE_OK {
            let failure = AttemptFailure(code: sqlite3_errcode(db), detail: message(db))
            sqlite3_close_v2(db)
            return .failure(failure)
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            let failure = AttemptFailure(code: sqlite3_errcode(db), detail: message(db))
            sqlite3_close_v2(db)
            return .failure(failure)
        }
        let step = sqlite3_step(statement)
        sqlite3_finalize(statement)
        guard step == SQLITE_ROW else {
            let failure = AttemptFailure(code: step == SQLITE_DONE ? sqlite3_errcode(db) : step, detail: message(db))
            sqlite3_close_v2(db)
            return .failure(failure)
        }
        return .success(db)
    }

    private static func immutableURI(_ url: URL) -> String? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [URLQueryItem(name: "immutable", value: "1")]
        return components.url?.absoluteString
    }

    private static func message(_ db: OpaquePointer) -> String { String(cString: sqlite3_errmsg(db)) }
}