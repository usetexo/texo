import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite("SQLite 迁移与事务")
struct SQLiteStorageTests {
    private func root() throws -> URL {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("texo-sqlite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        return root
    }
    @Test func vaultImportsCiphertextOnceAndRetainsOpaqueExtensions() throws {
        let root=try root();defer {try? FileManager.default.removeItem(at:root)}
        let key=FixedVaultKey()
        let fixture=WebCredentialVault(url:root.appendingPathComponent("fixture.json"),keySource:key)
        let site=WebCredentialKey(profile:nil,scheme:"https",host:"private.example",port:443,realm:"secret")
        fixture.save(WebCredential(user:"private-user",password:"private-password"),for:site)
        var legacy=try JSONSerialization.jsonObject(with:#require(fixture.exportContainer())) as! [String:Any]
        legacy["future-root"]="keep"
        var entries=legacy["entries"] as! [[String:Any]]
        entries[0]["future-entry"]="keep"
        entries.append(["id":"unreadable-future-id","box":"invalid-base64","extension":7])
        legacy["entries"]=entries
        let bytes=try JSONSerialization.data(withJSONObject:legacy,options:.sortedKeys)
        let path=root.appendingPathComponent("vault.json");try bytes.write(to:path)
        let migrated=WebCredentialVault(url:path,keySource:key)
        #expect(migrated.credential(for:site)?.password == "private-password")
        migrated.save(WebCredential(user:"private-user",password:"changed-password"),for:site)
        #expect(try Data(contentsOf:path)==bytes)
        let db=try SQLiteCollections(url:SQLiteCollections.databaseURL(for:path),kind:"vault")
        #expect(try db.rows("vault.entries").count==2)
        #expect(try db.rows("vault.extra").count==2)
        let header=try JSONSerialization.jsonObject(with:#require(try db.metadata("header"))) as! [String:Any]
        #expect(header["future-root"] as? String == "keep")
        let disk=String(decoding:try Data(contentsOf:db.url),as:UTF8.self)
        for secret in ["private.example","private-user","private-password","changed-password"] {#expect(!disk.contains(secret))}
        let reopened=WebCredentialVault(url:path,keySource:key)
        #expect(reopened.credential(for:site)?.password == "changed-password","SQLite wins over frozen JSON")
        try FileManager.default.removeItem(at:db.url)
        let missing=WebCredentialVault(url:path,keySource:key)
        missing.save(WebCredential(user:"overwritten",password:"bad"),for:site)
        #expect(!FileManager.default.fileExists(atPath:db.url.path))
        #expect(try Data(contentsOf:path)==bytes)
    }
    @Test func legacyOutboxKeepsPendingIdentityAndCursorAndRollsBackFailedWrites() throws {
        let root=try root();defer {try? FileManager.default.removeItem(at:root)}
        let path=root.appendingPathComponent("queue.json")
        let first=ReplicaMutation(key:"key",box:"opaque-first",parents:[])
        let second=ReplicaMutation(key:"key",box:"opaque-second",parents:[first.id])
        var state=VaultReplicaJournal.State()
        state.epoch=3;state.initialized=true;state.cursor=29
        state.pending=[first,second];state.staged=["incoming":"opaque-third"]
        var legacy=try SQLiteCollections.object(JSONEncoder().encode(state))
        var pending=legacy["pending"] as! [[String:Any]];pending[1]["future-event"]="keep";legacy["pending"]=pending
        let bytes=try JSONSerialization.data(withJSONObject:legacy,options:.sortedKeys);try bytes.write(to:path)
        let queue=try VaultReplicaJournal(url:path)
        #expect(queue.snapshot==state)
        try queue.acknowledge([first.id])
        #expect(queue.pending==[second]);#expect(queue.cursor==29)
        let reopened=try VaultReplicaJournal(url:path)
        let db=try SQLiteCollections(url:SQLiteCollections.databaseURL(for:path),kind:"replica-journal")
        let row=try #require(try db.rows("pending").first)
        #expect(try SQLiteCollections.object(row.body)["future-event"] as? String == "keep")
        #expect(reopened.pending==[second]);#expect(reopened.staged==state.staged)
        #expect(try Data(contentsOf:path)==bytes)
        let before=reopened.snapshot
        let database=SQLiteCollections.databaseURL(for:path)
        try FileManager.default.moveItem(at:database,to:root.appendingPathComponent("saved.sqlite3"))
        #expect(throws:(any Error).self) {try reopened.commit(cursor:30)}
        #expect(reopened.snapshot==before)
        #expect(throws:(any Error).self) {try VaultReplicaJournal(url:path)}
    }
    @Test func receivedRowsAndCursorCommitTogether() throws {
        let root=try root();defer {try? FileManager.default.removeItem(at:root)}
        let path=root.appendingPathComponent("transaction.sqlite3")
        let db=try SQLiteCollections(url:path,kind:"test")
        try db.transaction {try db.put("staged","one",Data("ciphertext".utf8));try db.setMetadata("cursor",Data("7".utf8))}
        enum Injected:Error {case failed}
        #expect(throws:Injected.self) {
            try db.transaction {try db.remove("staged","one");try db.setMetadata("cursor",Data("8".utf8));throw Injected.failed}
        }
        let reopened=try SQLiteCollections(url:path,kind:"test")
        #expect(try reopened.rows("staged").map(\.key)==["one"])
        #expect(try reopened.metadata("cursor")==Data("7".utf8))
    }
    @Test func offlineArchiveReaderPrefersCoreDatabase() throws {
        let root=try root();defer {try? FileManager.default.removeItem(at:root)}
        try Data(#"{"sessions":[{"id":"stale","archived":true}]}"#.utf8).write(to:root.appendingPathComponent("state.json"))
        let db=try SQLiteCollections(url:root.appendingPathComponent("state.sqlite3"),kind:"sessions")
        try db.put("sessions","current",Data(#"{"id":"current","archived":true}"#.utf8))
        #expect(ArchiveSessions.ids(root:root.path)==["current"])
        try Data("damaged".utf8).write(to:db.url)
        #expect(ArchiveSessions.ids(root:root.path).isEmpty)
    }
}

/// Hide the complete SQLite store while injecting an IO failure, then restore it.
/// Deleting a migrated database is permanent data loss, not a transient write failure.
final class SQLiteWriteFailure {
    private let original:URL
    private let saved:URL
    private var restored=false
    init(_ directory:URL) throws {
        original=directory;saved=directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at:original,to:saved)
        do {try Data("blocked".utf8).write(to:original)}
        catch {try? FileManager.default.moveItem(at:saved,to:original);throw error}
    }
    func restore() throws {
        guard !restored else {return}
        try FileManager.default.removeItem(at:original)
        try FileManager.default.moveItem(at:saved,to:original)
        restored=true
    }
    deinit {try? restore()}
}
