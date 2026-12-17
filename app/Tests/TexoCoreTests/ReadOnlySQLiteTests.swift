import Foundation
import SQLite3
import Testing
@testable import TexoCore

@Suite("Read-only SQLite handles")
struct ReadOnlySQLiteTests {
    private static func makeStore(
        at url: URL,
        kind: String = "texo-agent-resources-v1",
        userVersion: Int32 = 1,
        imported: Bool = false,
        records: [(collection: String, key: String, body: String)] = []
    ) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        for path in [url.path, url.path + "-wal", url.path + "-shm"] {
            try? FileManager.default.removeItem(atPath: path)
        }
        var pointer: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK)
        let db = try #require(pointer)
        var statements = [
            "PRAGMA journal_mode=WAL",
            "CREATE TABLE metadata(key TEXT PRIMARY KEY,value BLOB NOT NULL) WITHOUT ROWID",
            "CREATE TABLE records(collection TEXT NOT NULL,key TEXT NOT NULL,body BLOB NOT NULL,position INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(collection,key)) WITHOUT ROWID",
            "INSERT INTO metadata VALUES('kind',CAST('\(kind)' AS BLOB))",
            "PRAGMA user_version=\(userVersion)",
        ]
        if imported { statements.append("INSERT INTO metadata VALUES('imported',CAST('1' AS BLOB))") }
        statements += records.map {
            "INSERT INTO records VALUES('\($0.collection)','\($0.key)',CAST('\($0.body)' AS BLOB),0)"
        }
        statements.append("PRAGMA wal_checkpoint(TRUNCATE)")
        for sql in statements {
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "SQL 失败：\(sql)")
        }
        sqlite3_close_v2(db)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        #expect(!FileManager.default.fileExists(atPath: url.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: url.path + "-shm"))
    }

    private static func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private enum Outcome: Equatable { case unavailable, unsupported, corrupt, read }

    private static func outcome(of root: URL) -> Outcome {
        do {
            _ = try FleetSnapshot.read(root: root.path)
            return .read
        } catch let failure as FleetSnapshot.Failure {
            switch failure {
            case .unavailable: return .unavailable
            case .unsupported: return .unsupported
            case .corrupt: return .corrupt
            }
        } catch {
            return .read
        }
    }

    @Test func fleetReadsStoreWithoutWalSideFiles() throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("agent-resources.sqlite3")
        try Self.makeStore(at: url, records: [
            ("resources", "a", #"{"machine":"worker","cwd":"/task","agent":"opencode","checked_at":1000,"installed":true,"active":0,"quota":{"windows":[{"id":"five_hour","remaining":60,"resets_at":2000}]}}"#)
        ])
        let before = try Data(contentsOf: url)
        let snapshot = try FleetSnapshot.read(root: root.path)
        #expect(snapshot.resources.count == 1)
        #expect(snapshot.resources[0].machine == "worker")
        #expect(snapshot.resources[0].quota?.windows.first?.label == "5h")
        #expect(try Data(contentsOf: url) == before, "只读读取不应改动主库")
    }

    @Test func fleetReadsWriteProtectedFileWithoutWalSideFiles() throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("agent-resources.sqlite3")
        try Self.makeStore(at: url, records: [
            ("resources", "a", #"{"machine":"worker","cwd":"/task","agent":"opencode","checked_at":1000,"installed":true,"active":0}"#)
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        #expect(try FleetSnapshot.read(root: root.path).resources.count == 1)
    }

    @Test func fleetSeparatesUnsupportedFromCorrupt() throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("agent-resources.sqlite3")

        try Self.makeStore(at: url, kind: "ctx-agent-resources-v1")
        #expect(Self.outcome(of: root) == .unsupported, "改名前的类型标记应报版本不匹配")

        try Self.makeStore(at: url, userVersion: 2)
        #expect(Self.outcome(of: root) == .unsupported, "更高的 user_version 应报版本不匹配")

        try Data("broken database".utf8).write(to: url)
        #expect(Self.outcome(of: root) == .corrupt, "非 SQLite 文件应报损坏，而不是「暂时读不到」")
    }

    @Test func fleetReportsUnavailableWhenTheFileCannotBeOpened() throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("agent-resources.sqlite3")
        try Self.makeStore(at: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        #expect(Self.outcome(of: root) == .unavailable, "打不开时不应报成格式损坏")
    }

    @Test func otherReadOnlyReadersSurviveMissingSideFiles() throws {
        let root = Self.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        try Self.makeStore(
            at: root.appendingPathComponent("state.sqlite3"),
            kind: "sessions",
            records: [("sessions", "current", #"{"id":"current","archived":true}"#)]
        )
        #expect(ArchiveSessions.ids(root: root.path) == ["current"])
        #expect(CoreStateSnapshot.objects(root: root.path)?.compactMap { $0["id"] as? String } == ["current"])

        let workspaces = root.appendingPathComponent("workspaces.json")
        try Self.makeStore(
            at: root.appendingPathComponent("workspaces.sqlite3"),
            kind: "workspaces",
            imported: true,
            records: [("folder", "f", "{}")]
        )
        #expect(WorkspacesStore.storedLayoutHasContent(from: workspaces) == true)
    }
}