import CryptoKit
import Foundation
import Testing
@testable import TexoCore

struct WorkspaceObservationCompactionTests {
    private func observation(_ id: String, actor: String = "mac", counter: Int64 = 0) -> WorkspaceOperation {
        .init(id: id, actor: actor, counter: counter, intent: "observe", changes: [
            .init(["session", "remote:alias/a", "workspace"], Data("\"w\"".utf8)),
            .init(["session", "remote:alias/a", "folder"], nil),
            .init(["session", "remote:alias/a", "position"], Data("\"V\"".utf8))])
    }
    private func seed(_ vault: WebCredentialVault, key: FixedVaultKey, operations: [WorkspaceOperation]) throws {
        let crypto = DerivedKeys(master: key.vaultKey()!)
        let entries = try operations.map { op -> VaultEntryContainer.Entry in
            let id = crypto.id(canonical: op.canonical)
            let box = try #require(crypto.seal(try WorkspaceSyncProjection.encoder.encode(op), id: id))
            return .init(id: id, box: box.base64EncodedString())
        }
        _ = vault.merge(remoteContainer: try VaultEntryContainer(version: 1, cipher: "AES-256-GCM", kdf: "HKDF-SHA256", entries: entries).encoded())
    }

    @Test func equivalentObservationsKeepTheGreatestIDAndEveryFutureWinner() {
        let a = observation("a"), z = observation("z"), peer = observation("peer", actor: "peer")
        let clock = observation("clock", counter: 1)
        var explicit = observation("explicit"); explicit.intent = "edit"
        var hidden = observation("archived"); hidden.intent = "lifecycle"; hidden.counter = 3
        hidden.changes = [.init(["session", "remote:alias/a", "archived"], Data("true".utf8))]
        var deleted = hidden; deleted.id = "deleted"
        deleted.changes = [.init(["session", "gone", "deleted"], Data("true".utf8))]
        let operations = [a, z, peer, clock, explicit, hidden, deleted]
        #expect(WorkspaceOperations.redundantObservations(operations) == ["a": "z"])
        #expect(WorkspaceOperations.redundantObservations(operations.reversed()) == ["a": "z"])
        let compacted = operations.filter { $0.id != "a" }
        for aliases in [[:], ["alias": "peer-host"]] {
            for id in ["0", "b", "y", "zz"] {
                var late = observation(id)
                late.changes[0].value = Data("\"other\"".utf8)
                #expect(WorkspaceOperations.projection(operations + [late], aliases: aliases)
                    == WorkspaceOperations.projection(compacted + [late], aliases: aliases))
            }
        }
        let before = WorkspaceOperations.Index(operations), after = WorkspaceOperations.Index(compacted)
        #expect(before.domains == after.domains && before.sessions == after.sessions)
        #expect(before.deletedSessions == after.deletedSessions && before.counter == after.counter)
        #expect(before.archives["remote:alias/a"]?.value == after.archives["remote:alias/a"]?.value)
    }

    @Test func automaticDiscoveryDoesNotOverwriteKnownArchivedOrAliasedSessions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey(), vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: key)
        let identity = WorkspaceSyncIdentity(machine: "mac")
        let empty = Workspaces(list: [.init(id: "w", name: "Work")])
        var first = empty; first.adopt("a", into: "w")
        let old = WorkspaceSyncProjection(empty, identity: identity), new = WorkspaceSyncProjection(first, identity: identity)
        try vault.recordWorkspaceEdit(from: old, to: new, writer: "mac", automatic: true)
        let settled = vault.exportContainer()
        for _ in 0..<10 { try vault.recordWorkspaceEdit(from: old, to: new, writer: "mac", automatic: true) }
        #expect(vault.exportContainer() == settled)
        try vault.recordWorkspaceArchive(session: "mac/a", archived: true, writer: "mac")
        #expect(vault.exportContainer() == settled, "Archiving must not write synced lifecycle operations")
        try vault.recordWorkspaceEdit(from: old, to: new, writer: "mac", automatic: true)
        #expect(vault.exportContainer() == settled)
        try seed(vault, key: key, operations: [observation("aliased")])
        vault.updateRemote(name: "alias") { $0.relayName = "stable-peer" }
        #expect(vault.hasWorkspaceSessionOwnership("stable-peer/a"))
        #expect(vault.hasWorkspaceSessionOwnership("remote:alias/a"))
        #expect(!vault.hasWorkspaceSessionOwnership("stable-peer/unknown"))
        var extended = empty; extended.adopt("b", into: "w")
        try vault.recordWorkspaceEdit(from: old, to: .init(extended, identity: identity), writer: "mac", automatic: true)
        #expect(vault.syncedWorkspaces()?.containsSession("b", identity: identity) == true)
        let note = WorkspaceOperation(id: "note-first", actor: "peer", counter: 4,
            changes: [.init(["session", "mac/c", "note"], Data("\"note before placement\"".utf8))])
        let deleted = WorkspaceOperation(id: "deleted-first", actor: "peer", counter: 4, intent: "lifecycle",
            changes: [.init(["session", "mac/d", "deleted"], Data("true".utf8))])
        let aliasArchive = WorkspaceOperation(id: "alias-archive", actor: "peer", counter: 4, intent: "lifecycle",
            changes: [.init(["session", "remote:alias/e", "archived"], Data("true".utf8))])
        let restore = WorkspaceOperation(id: "canonical-restore", actor: "peer", counter: 5, intent: "lifecycle",
            changes: [.init(["session", "stable-peer/e", "archived"], Data("false".utf8))])
        try seed(vault, key: key, operations: [note, deleted, aliasArchive, restore])
        #expect(!vault.hasWorkspaceSessionOwnership("mac/c"), "A note alone is not an ownership fact")
        #expect(vault.hasWorkspaceSessionOwnership("mac/d"))
        #expect(!vault.hasWorkspaceSessionOwnership("stable-peer/e"), "Latest canonical restore beats the older alias archive")
        var discovered = empty; discovered.adopt("c", into: "w"); discovered.adopt("d", into: "w")
        try vault.recordWorkspaceEdit(from: old, to: .init(discovered, identity: identity), writer: "mac", automatic: true)
        #expect(vault.syncedWorkspaces()?.containsSession("c", identity: identity) == true)
        #expect(vault.syncedWorkspaces()?.containsSession("d", identity: identity) == false)
        #expect(vault.syncedWorkspaces()?.fields[WorkspaceSyncProjection.key(["session", "mac/c", "note"])] == note.changes[0].value)
    }

    @Test func retirementWaitsForAcknowledgedKeeperAndSurvivesCrashAndOfflinePeer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey(), file = root.appendingPathComponent("vault.json")
        let vault = WebCredentialVault(url: file, keySource: key)
        try vault.configureReplica(scope: "fixture")
        let duplicates = (0..<200).map { observation(String(format: "%04d", $0)) }
        try seed(vault, key: key, operations: duplicates)
        let journal = try #require(vault.replica)
        try journal.commit(cursor: 200)
        let keeperKey = DerivedKeys(master: key.vaultKey()!).id(canonical: duplicates.last!.canonical)
        try journal.acknowledge(journal.pending.filter { $0.key != keeperKey }.map(\.id))
        #expect(try vault.compactRedundantWorkspaceObservations() == 0)
        try journal.acknowledge(journal.pending.map(\.id))
        let oldData = try #require(vault.exportContainer()), before = vault.syncedWorkspaces()
        #expect(try vault.compactRedundantWorkspaceObservations() == 199)
        #expect(vault.syncedWorkspaces() == before)
        #expect(journal.pending.count == 199 && journal.pending.allSatisfy(\.retired))
        #expect(try vault.compactRedundantWorkspaceObservations() == 0)
        let retired = journal.pending
        // Crash after fsyncing the outbox but before the materialized rename.
        try oldData.write(to: file)
        let restarted = WebCredentialVault(url: file, keySource: key)
        try restarted.configureReplica(scope: "fixture")
        #expect(restarted.syncedWorkspaces() == before)
        #expect(try VaultEntryContainer(data: #require(restarted.exportContainer())).entries.count == 1)
        try restarted.replica!.acknowledge(restarted.replica!.pending.map(\.id))
        try oldData.write(to: file)
        let restoredBackup = WebCredentialVault(url: file, keySource: key)
        try restoredBackup.configureReplica(scope: "fixture")
        #expect(try VaultEntryContainer(data: #require(restoredBackup.exportContainer())).entries.count == 1)
        #expect(!restoredBackup.merge(remoteContainer: oldData))
        #expect(restoredBackup.syncedWorkspaces() == before)
        let offline = WebCredentialVault(url: root.appendingPathComponent("offline/vault.json"), keySource: key)
        _ = offline.merge(remoteContainer: oldData)
        try offline.configureReplica(scope: "fixture")
        let peerJournal = try #require(offline.replica)
        // A stale peer can still have unacknowledged old ciphertext. Retirement wins.
        try offline.receiveReplicaPage(retired.map { event in
            .init(id: event.key, heads: [.init(id: event.id, box: event.box, retired: true)])
        }, expected: peerJournal, committingCursor: 399)
        #expect(offline.syncedWorkspaces() == before)
        #expect(retired.allSatisfy { event in peerJournal.pending.last(where: { $0.key == event.key })?.retired == true })
        #expect(try VaultEntryContainer(data: #require(offline.exportContainer())).entries.count == 1)
    }
}

@Suite(.serialized) struct WorkspaceObservationHTTPTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TEXO_REPLICA_SERVER"] != nil))
    func realServiceCheckpointsOperationsAndRebasesAnOfflineCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey(), crypto = DerivedKeys(master: key.vaultKey()!)
        let client = SyncClient(baseURL: URL(string: ProcessInfo.processInfo.environment["TEXO_REPLICA_SERVER"]!)!)
        let a = WebCredentialVault(url: root.appendingPathComponent("a/vault.json"), keySource: key)
        let operations = (0..<240).map { WorkspaceOperation(id: String(format: "%04d", $0), actor: "mac", counter: Int64($0),
            intent: "edit", changes: [.init(["session", "mac/a", "workspace"], Data("\"w\"".utf8))]) }
        let entries = try operations.map { op -> VaultEntryContainer.Entry in
            let id = crypto.id(canonical: op.canonical)
            return .init(id: id, box: try #require(crypto.seal(WorkspaceSyncProjection.encoder.encode(op), id: id)).base64EncodedString())
        }
        let old = try VaultEntryContainer(version: 1, cipher: "AES-256-GCM", kdf: "HKDF-SHA256", entries: entries).encoded()
        _ = a.merge(remoteContainer: old)
        let original = a.syncedWorkspaces()
        let engine = SyncEngine(vault: a, client: client, stateURL: root.appendingPathComponent("a/account.json"))
        let email = "compact-\(UUID().uuidString.lowercased())@example.test", password = "isolated test"
        _ = try await engine.register(email: email, password: password)
        try await engine.checkpointNow()
        #expect(a.syncedWorkspaces() == original && a.replica?.pending.isEmpty == true)
        #expect(try VaultEntryContainer(data: #require(a.exportContainer())).entries.count == 1)
        for (name, cached) in [("offline", true), ("fresh", false)] {
            let peer = WebCredentialVault(url: root.appendingPathComponent(name + "/vault.json"), keySource: key)
            if cached { _ = peer.merge(remoteContainer: old) }
            let sync = SyncEngine(vault: peer, client: client, stateURL: root.appendingPathComponent(name + "/account.json"))
            try await sync.login(email: email, password: password)
            try await sync.sync()
            #expect(peer.syncedWorkspaces() == original && peer.replica?.pending.isEmpty == true)
            #expect(try VaultEntryContainer(data: #require(peer.exportContainer())).entries.count == 1)
        }
        try await engine.sync()
        #expect(a.syncedWorkspaces() == original && a.replica?.pending.isEmpty == true)
        if let path = ProcessInfo.processInfo.environment["TEXO_COMPACTION_FIXTURE"] {
            let state = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("a/account.json"))) as! [String: Any]
            let bytes = key.vaultKey()!.withUnsafeBytes { Data($0) }
            let fixture = try JSONSerialization.data(withJSONObject: ["server": client.baseURL.absoluteString,
                "email": email, "token": state["token"] as! String, "key": bytes.base64EncodedString()])
            #expect(FileManager.default.createFile(atPath: path, contents: fixture, attributes: [.posixPermissions: 0o600]))
        }
    }
}
