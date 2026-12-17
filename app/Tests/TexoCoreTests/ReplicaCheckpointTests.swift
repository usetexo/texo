import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite("有界同步检查点") struct ReplicaCheckpointTests {
    @Test func basisPreservesActiveStateAndPrunesArchivedOrDeletedSessions() throws {
        var ops: [WorkspaceOperation]=[]
        for i in 0..<4000 {
            let slot = i % 11
            let id=i%2==0 ? "remote:host/s\(slot)" : "stable/s\(slot)"
            var changes: [WorkspaceOperation.Change] = [
                .init(["session",id,"notes"],Data("\"\(i)\"".utf8)),
                .init(["session",id,"workspace"],Data("\"w\(i%3)\"".utf8)),
            ]
            if slot == 0 {
                changes.append(.init(["session",id,"archived"],Data("true".utf8)))
            } else if slot == 1 {
                changes.append(.init(["session",id,"deleted"],Data("true".utf8)))
            }
            ops.append(.init(id:"op-\(i)",actor:"a\(i%3)",counter:Int64(i/3),intent:i%9==0 ? "observe":"edit",changes:changes))
        }
        let kept=WorkspaceOperations.checkpointBasis(ops),basis=ops.filter {kept.contains($0.id)}
        #expect(basis.count < 150)
        // Archived (slot 0) and deleted (slot 1) sessions are pruned from the checkpoint basis.
        let inactiveSessions: Set<String> = ["remote:host/s0", "stable/s0", "remote:host/s1", "stable/s1"]
        let basisSessions = Set(basis.flatMap(\.changes).filter { $0.path.first == "session" && $0.path.count >= 2 }.map { $0.path[1] })
        #expect(basisSessions.isDisjoint(with: inactiveSessions))
        #expect(WorkspaceOperations.Index(ops).counter == WorkspaceOperations.Index(basis).counter)
        for aliases in [[:],["host":"stable"],["host":"changed"]] {
            #expect(WorkspaceOperations.projection(ops,aliases:aliases)==WorkspaceOperations.projection(basis,aliases:aliases))
            for i in 0..<50 {
                let slot = 2 + (i % 9)
                let late=WorkspaceOperation(id:"late-\(i)",actor:"late",counter:Int64(i*40),intent:i%2==0 ? "observe":"edit",changes:[.init(["session","remote:host/s\(slot)","notes"],Data("\"late\"".utf8))])
                #expect(WorkspaceOperations.projection(ops+[late],aliases:aliases)==WorkspaceOperations.projection(basis+[late],aliases:aliases))
            }
        }
    }
    private func records(_ vault: WebCredentialVault) throws -> [ReplicaRecord] {
        try VaultEntryContainer(data:#require(vault.exportContainer())).entries.map { e in
            let m=ReplicaMutation(key:e.id,box:e.box,parents:[])
            return ReplicaRecord(id:e.id,heads:[.init(id:m.id,box:e.box,retired:false)])
        }
    }
    @Test func epochRebasePreservesOfflineEditsAndDropsOnlyDominatedOperations() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let key=FixedVaultKey(),crypto=DerivedKeys(master:key.vaultKey()!)
        let local=WebCredentialVault(url:dir.appendingPathComponent("local.json"),keySource:key,clock:{3000})
        let remote=WebCredentialVault(url:dir.appendingPathComponent("remote.json"),keySource:key,clock:{2000})
        // Keep #require in a closure body: Swift 6.2 module emission warns on it in a local function.
        let put = { (op: WorkspaceOperation, vault: WebCredentialVault) throws in
            let id=crypto.id(canonical:op.canonical),box=try #require(crypto.seal(try WorkspaceSyncProjection.encoder.encode(op),id:id))
            _=vault.merge(remoteContainer:try VaultEntryContainer(version:1,cipher:"AES-256-GCM",kdf:"HKDF-SHA256",entries:[.init(id:id,box:box.base64EncodedString())]).encoded())
        }
        let path=["session","mac/s","notes"]
        let stale=WorkspaceOperation(id:"stale",actor:"a",counter:1,changes:[.init(path,Data("\"old\"".utf8))])
        let winner=WorkspaceOperation(id:"winner",actor:"a",counter:5,changes:[.init(path,Data("\"current\"".utf8))])
        try put(stale,local);local.updateRemote(name:"host") {$0.displayName="base"}
        try local.configureReplica(scope:"fixture");let journal=try #require(local.replica)
        try journal.acknowledge(journal.pending.map(\.id))
        // Include an ACK-lost stale OP and a genuine unsent current field edit.
        let old=try #require(try records(local).first { $0.id==crypto.id(canonical:stale.canonical) })
        try journal.reencoded([old.id:old.heads[0].box])
        local.updateRemote(name:"host") {$0.displayName="offline"}
        remote.updateRemote(name:"host") {$0.displayName="remote"};try put(winner,remote)
        let incoming=try records(remote)
        try local.replaceReplicaSnapshot(incoming,epoch:2,cursor:20,expected:journal)
        #expect(local.syncedRemotes().first?.displayName=="offline")
        #expect(journal.epoch==2 && journal.cursor==20)
        #expect(!journal.pending.contains {$0.key==old.id})
        #expect(journal.pending.count==1)
        let currentHead=try #require(incoming.first {$0.id==journal.pending[0].key})
        #expect(journal.pending[0].parents==currentHead.heads.map(\.id))
        let reopened=WebCredentialVault(url:dir.appendingPathComponent("local.json"),keySource:key)
        try reopened.configureReplica(scope:"fixture")
        #expect(reopened.syncedRemotes().first?.displayName=="offline")
        #expect(reopened.replica!.pending==journal.pending)
    }
    @Test func fullSnapshotReplayDoesNotResurrectPreviousEpochCache() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let key=FixedVaultKey(),url=dir.appendingPathComponent("vault.json")
        let old=WebCredentialVault(url:url,keySource:key)
        old.updateRemote(name:"obsolete") {$0.displayName="cached"}
        try old.configureReplica(scope:"fixture");let journal=try #require(old.replica)
        try journal.replace(.init(epoch:2,stagedFull:true,initialized:true,cursor:10))
        let restarted=WebCredentialVault(url:url,keySource:key)
        try restarted.configureReplica(scope:"fixture")
        #expect(restarted.syncedRemotes().isEmpty)
        #expect(restarted.replica!.pending.isEmpty)
    }
}
