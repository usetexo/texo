import Foundation
import SQLite3

/// Read-only view of the router's authoritative store. Never creates a database,
/// refreshes credentials, or promotes stale observations to available capacity.
public struct FleetSnapshot: Sendable, Equatable {
    public struct Window: Decodable, Sendable, Equatable {
        public let id: String
        public let remaining: Double
        public let resets_at: UInt64
        public let duration_minutes: UInt64?
        public let rawLabel: String?

        private enum CodingKeys: String, CodingKey {
            case id, remaining, resets_at, duration_minutes
            case rawLabel = "label"
        }

        public init(
            id: String,
            remaining: Double,
            resets_at: UInt64,
            duration_minutes: UInt64? = nil,
            rawLabel: String? = nil
        ) {
            self.id = id
            self.remaining = remaining
            self.resets_at = resets_at
            self.duration_minutes = duration_minutes
            self.rawLabel = rawLabel
        }

        public var label: String {
            if let rawLabel, !rawLabel.isEmpty { return rawLabel }
            switch duration_minutes {
            case 300: return "5h"
            case 10080: return "Week"
            default:
                switch id {
                case "five_hour": return "5h"
                case "seven_day": return "Week"
                default: return duration_minutes.map { L10n.tr("%lld min", $0) } ?? L10n.tr("Quota window")
                }
            }
        }
    }
    public struct Quota: Decodable, Sendable, Equatable { public let windows: [Window] }
    public struct Resource: Decodable, Sendable, Equatable, Identifiable {
        public let machine: String
        public let cwd: String
        public let agent: String
        public let model: String?
        public let checked_at: UInt64
        public let installed: Bool
        public let active: Int
        public let load_per_cpu: Double?
        public let memory_available_percent: Double?
        public let quota: Quota?
        public let reason: String?
        public var id: String { machine + "\u{0}" + agent + "\u{0}" + (model ?? "") + "\u{0}" + cwd }
        public func fresh(at time: UInt64) -> Bool {
            checked_at <= time + 5 && time <= checked_at + 60 && installed && reason == nil
                && quota?.windows.isEmpty == false
                && quota!.windows.allSatisfy { $0.resets_at > time && $0.remaining.isFinite && (0...100).contains($0.remaining) }
        }
    }
    public struct Route: Decodable, Sendable, Equatable, Identifiable {
        public let request_id: String
        public let machine: String
        public let cwd: String
        public let agent: String?
        public let model: String?
        public let status: String
        public let session: String?
        public let selected_at: UInt64
        public let policy_tier: Int?
        public var id: String { request_id }
        public var statusLabel: String {
            switch status {
            case "created": L10n.tr("Created") + (session.map { " " + $0 } ?? "")
            case "selected": L10n.tr("Selected, awaiting receipt")
            case "failed": L10n.tr("Creation failed")
            case "released": L10n.tr("Released")
            default: "Unknown status"
            }
        }
    }
    public struct Observation: Decodable, Sendable, Equatable, Identifiable {
        public let machine: String
        public let agent: String
        public let model: String?
        public let account: String
        public let plan: String?
        public let windows: [Window]
        public let checked_at: UInt64
        public let source: String
        public let exhausted_until: UInt64?
        public let message: String?
        public var id: String { machine + "\u{0}" + agent + "\u{0}" + (model ?? "") }

        public init(
            machine: String,
            agent: String,
            model: String? = nil,
            account: String,
            plan: String? = nil,
            windows: [Window],
            checked_at: UInt64,
            source: String,
            exhausted_until: UInt64? = nil,
            message: String? = nil
        ) {
            self.machine = machine
            self.agent = agent
            self.model = model
            self.account = account
            self.plan = plan
            self.windows = windows
            self.checked_at = checked_at
            self.source = source
            self.exhausted_until = exhausted_until
            self.message = message
        }
    }
    public struct Ledger: Decodable, Sendable, Equatable, Identifiable {
        public let machine: String
        public let agent: String
        public let window_started_at: UInt64
        public let turns: UInt64
        public let tokens: UInt64
        public let last_activity_at: UInt64
        public var id: String { machine + "\u{0}" + agent }

        public init(
            machine: String,
            agent: String,
            window_started_at: UInt64,
            turns: UInt64,
            tokens: UInt64,
            last_activity_at: UInt64
        ) {
            self.machine = machine
            self.agent = agent
            self.window_started_at = window_started_at
            self.turns = turns
            self.tokens = tokens
            self.last_activity_at = last_activity_at
        }
    }
    public struct ProbeState: Decodable, Sendable, Equatable, Identifiable {
        public let machine: String
        public let agent: String
        public let last_attempt_at: UInt64
        public let last_success_at: UInt64
        public let consecutive_failures: UInt32
        public let backoff_until: UInt64
        public let circuit_open_reason: String?
        public var id: String { machine + "\u{0}" + agent }

        public init(
            machine: String,
            agent: String,
            last_attempt_at: UInt64,
            last_success_at: UInt64,
            consecutive_failures: UInt32,
            backoff_until: UInt64,
            circuit_open_reason: String? = nil
        ) {
            self.machine = machine
            self.agent = agent
            self.last_attempt_at = last_attempt_at
            self.last_success_at = last_success_at
            self.consecutive_failures = consecutive_failures
            self.backoff_until = backoff_until
            self.circuit_open_reason = circuit_open_reason
        }
    }
    public var resources: [Resource] = []
    public var routes: [Route] = []
    public var observations: [Observation] = []
    public var ledgers: [Ledger] = []
    public var probeStates: [ProbeState] = []
    public init(
        resources: [Resource] = [],
        routes: [Route] = [],
        observations: [Observation] = [],
        ledgers: [Ledger] = [],
        probeStates: [ProbeState] = []
    ) {
        self.resources = resources
        self.routes = routes
        self.observations = observations
        self.ledgers = ledgers
        self.probeStates = probeStates
    }
    public enum Failure: LocalizedError, Equatable {
        case unavailable(String)
        case unsupported(String)
        case corrupt(String)

        public var errorDescription: String? {
            switch self {
            case .unavailable(let detail): return "数据库暂时打不开或正被占用（\(detail)），稍后自动重试。"
            case .unsupported(let detail): return "库版本或类型标记不匹配（\(detail)）。"
            case .corrupt(let detail): return "库内记录无法解析（\(detail)）。"
            }
        }
    }

    public static func read(root: String) throws -> Self {
        let url = URL(fileURLWithPath: root).appendingPathComponent("agent-resources.sqlite3")
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        var last: Failure = .unavailable("没有可用的句柄")
        for _ in 0..<2 {
            do { return try readOnce(url: url) }
            catch let failure as Failure {
                switch failure {
                case .unavailable:
                    last = failure
                    continue
                case .unsupported, .corrupt:
                    throw failure
                }
            }
        }
        throw last
    }

    private static func readOnce(url: URL) throws -> Self {
        let db: OpaquePointer
        do { db = try ReadOnlySQLite.open(url) }
        catch let failure as ReadOnlySQLite.Failure {
            switch failure {
            case .unavailable(let detail): throw Failure.unavailable(detail)
            case .corrupt(let detail): throw Failure.corrupt(detail)
            }
        }
        defer { sqlite3_close_v2(db) }
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw stepFailure(db, sqlite3_errcode(db), "开始读取")
        }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        var version: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &version, nil) == SQLITE_OK, let version else {
            throw stepFailure(db, sqlite3_errcode(db), "读取库版本")
        }
        let versionStep = sqlite3_step(version)
        let userVersion = versionStep == SQLITE_ROW ? sqlite3_column_int64(version, 0) : -1
        sqlite3_finalize(version)
        guard versionStep == SQLITE_ROW else { throw stepFailure(db, versionStep, "读取库版本") }
        guard userVersion == 1 else { throw Failure.unsupported("user_version=\(userVersion)") }

        var kindStatement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM metadata WHERE key='kind'", -1, &kindStatement, nil) == SQLITE_OK,
              let kindStatement else {
            throw Failure.unsupported("库结构不匹配：\(String(cString: sqlite3_errmsg(db)))")
        }
        let kindStep = sqlite3_step(kindStatement)
        let kindValue = kindStep == SQLITE_ROW ? sqlite3_column_blob(kindStatement, 0).map {
            Data(bytes: $0, count: Int(sqlite3_column_bytes(kindStatement, 0)))
        } : nil
        sqlite3_finalize(kindStatement)
        guard kindStep == SQLITE_ROW else { throw stepFailure(db, kindStep, "读取类型标记") }
        guard kindValue == Data("texo-agent-resources-v1".utf8) else {
            throw Failure.unsupported("kind=\(kindValue.flatMap { String(data: $0, encoding: .utf8) } ?? "缺失")")
        }

        func read<T: Decodable>(_ collection: String, _: T.Type) throws -> [T] {
            var statement: OpaquePointer?
            let sql = collection == "routes"
                ? "SELECT body FROM records WHERE collection='routes' ORDER BY json_extract(CAST(body AS TEXT),'$.selected_at') DESC LIMIT 30"
                : "SELECT body FROM records WHERE collection=?1 ORDER BY key LIMIT 1024"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else {
                throw Failure.unsupported("库结构不匹配：\(String(cString: sqlite3_errmsg(db)))")
            }
            defer { sqlite3_finalize(statement) }
            if collection != "routes" {
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                guard sqlite3_bind_text(statement, 1, collection, -1, transient) == SQLITE_OK else {
                    throw stepFailure(db, sqlite3_errcode(db), "绑定 \(collection)")
                }
            }
            var result: [T] = []
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return result }
                guard step == SQLITE_ROW else { throw stepFailure(db, step, "读取 \(collection)") }
                guard let blob = sqlite3_column_blob(statement, 0), sqlite3_column_bytes(statement, 0) <= 65536 else {
                    throw Failure.corrupt("\(collection) 记录为空或超过 64KB")
                }
                do {
                    result.append(try JSONDecoder().decode(T.self, from: Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 0)))))
                } catch {
                    throw Failure.corrupt("\(collection) 记录无法解析：\(error.localizedDescription)")
                }
            }
        }
        var result = Self()
        result.resources = try read("resources", Resource.self)
        result.routes = try read("routes", Route.self)
        result.observations = try read("quota_observations", Observation.self)
        result.ledgers = try read("quota_ledger", Ledger.self)
        result.probeStates = try read("quota_probe_state", ProbeState.self)
        return result
    }

    private static func stepFailure(_ db: OpaquePointer, _ code: Int32, _ what: String) -> Failure {
        let detail = "\(what)：\(String(cString: sqlite3_errmsg(db)))"
        return ReadOnlySQLite.isTransient(code) ? .unavailable(detail) : .corrupt(detail)
    }
}
