import Foundation
import SQLite3
import Testing
@testable import TexoCore

struct LocalSQLiteSnapshotTests {
    @Test func diagnosticReadsCurrentRowsAndBackupIncludesCommittedWAL() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let source=root.appendingPathComponent("state.sqlite3")
        let db=try SQLiteCollections(url:source,kind:"sessions")
        try db.put("sessions","current",Data(#"{"id":"current","archived":true}"#.utf8))
        try Data(#"{"sessions":[{"id":"stale"}]}"#.utf8).write(to:root.appendingPathComponent("state.json"))
        var writerPointer:OpaquePointer?
        #expect(sqlite3_open_v2(source.path,&writerPointer,SQLITE_OPEN_READWRITE,nil)==SQLITE_OK)
        let writer=try #require(writerPointer);defer {sqlite3_close_v2(writer)}
        #expect(sqlite3_exec(writer,#"INSERT INTO records VALUES ('sessions','wal',CAST('{"id":"wal"}' AS BLOB),1)"#,nil,nil,nil)==SQLITE_OK)
        #expect(Set(CoreStateSnapshot.objects(root:root.path)?.compactMap {$0["id"] as? String} ?? [])==["current","wal"])
        let destination=root.appendingPathComponent("backup/state.sqlite3")
        try LocalSQLiteSnapshot.copy(from:source,to:destination)
        #expect(try FileManager.default.attributesOfItem(atPath:destination.path)[.posixPermissions] as? Int == 0o600)
        #expect(Set(CoreStateSnapshot.objects(root:destination.deletingLastPathComponent().path)?.compactMap {$0["id"] as? String} ?? [])==["current","wal"])
        #expect(throws:(any Error).self) {try LocalSQLiteSnapshot.copy(from:source,to:destination)}
        try Data("broken database".utf8).write(to:destination)
        #expect(CoreStateSnapshot.objects(root:destination.deletingLastPathComponent().path)==nil)
    }
    @Test func migratedMarkerPreventsDiagnosticStaleFallback() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        try Data(#"{"sessions":[{"id":"legacy"}]}"#.utf8).write(to:root.appendingPathComponent("state.json"))
        #expect(CoreStateSnapshot.objects(root:root.path)?.first?["id"] as? String == "legacy")
        try Data().write(to:root.appendingPathComponent("state.sqlite3.migrated"))
        #expect(CoreStateSnapshot.objects(root:root.path)==nil)
    }
}
