import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite("持久变更队列")
struct VaultReplicaTests {
    @Test func outboxSurvivesRestartAndAckDoesNotAdvanceReadCursor() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let file=dir.appendingPathComponent("queue.json")
        let journal=try VaultReplicaJournal(url:file)
        let key=Data(repeating:1,count:32).base64EncodedString()
        let box=Data(repeating:2,count:48).base64EncodedString()
        try journal.capture([key:box],semantic:[key:"first"],removals:true,retirement:{_ in box})
        let first=try #require(journal.pending.first)
        try journal.commit(cursor:17)
        let reopened=try VaultReplicaJournal(url:file)
        #expect(reopened.pending == [first])
        let newer=Data(repeating:3,count:48).base64EncodedString()
        try reopened.capture([key:newer],semantic:[key:"second"],removals:true,retirement:{_ in box})
        #expect(reopened.pending.count == 2)
        #expect(reopened.pending.last?.parents == [first.id])
        try reopened.acknowledge([first.id])
        #expect(reopened.cursor == 17)
        #expect(reopened.pending.count == 1)
        #expect(reopened.pending.first?.box == newer)
    }
    @Test func sidebarEditsOnlyQueueTheChangedNodeAndRetireAggregate() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let vault=WebCredentialVault(url:dir.appendingPathComponent("vault.json"),keySource:FixedVaultKey())
        var tree=SyncedSidebar(machine:"mac",machineName:"Mac",workspace:"w",workspaceName:"工作区",current:true,
            nodes:(0..<100).map { .init(isFolder:false,id:"s\($0)",name:"会话 \($0)",depth:0,kind:"agent_stream") })
        vault.publishSidebars([tree],from:"mac")
        try vault.configureReplica(scope:"test")
        let journal=try #require(vault.replica)
        #expect(journal.pending.count == 101)
        try journal.acknowledge(journal.pending.map(\.id))
        tree.nodes[50].name="改了名字"
        vault.publishSidebars([tree],from:"mac")
        #expect(journal.pending.count == 1)
        #expect(journal.pending[0].box.utf8.count < 1024)
        let parts=try VaultEntryContainer(data:#require(vault.exportContainer()))
        #expect(parts.entries.count == 101)
        let loaded=WebCredentialVault(url:dir.appendingPathComponent("vault.json"),keySource:FixedVaultKey(vault.currentKey!))
        #expect(loaded.syncedSidebars(excluding:"other").first?.nodes[50].name == "改了名字")
    }
    @Test func receivedDataSurvivesCrashBeforeMaterializedCacheRename() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let key=FixedVaultKey(),url=dir.appendingPathComponent("vault.json")
        let old=WebCredentialVault(url:url,keySource:key,clock:{1000})
        old.updateRemote(name:"host") {$0.displayName="old"}
        try old.configureReplica(scope:"test")
        let journal=try #require(old.replica);try journal.acknowledge(journal.pending.map(\.id))
        let incoming=WebCredentialVault(url:dir.appendingPathComponent("incoming.json"),keySource:key,clock:{2000})
        incoming.updateRemote(name:"host") {$0.displayName="new"}
        let value=try VaultEntryContainer(data:#require(incoming.exportContainer())).entries[0]
        let crypto=DerivedKeys(master:key.vaultKey()!)
        let plain=try #require(crypto.openRaw(box:Data(base64Encoded:value.box)!,id:value.id))
        let hash=replicaHash(try JSONSerialization.data(withJSONObject:JSONSerialization.jsonObject(with:plain),options:[.sortedKeys,.withoutEscapingSlashes]))
        let event=ReplicaMutation(key:value.id,box:value.box,parents:[])
        try journal.received(.init(id:value.id,heads:[.init(id:event.id,box:value.box,retired:false)]),values:[value.id:value.box],semantic:[value.id:hash],remoteSemantic:[hash],retirement:{_ in ""})
        // Deliberately leave the old materialized file behind, as after a crash.
        let restored=WebCredentialVault(url:url,keySource:key)
        try restored.configureReplica(scope:"test")
        #expect(restored.syncedRemotes().first?.displayName == "new")
        #expect(restored.replica!.pending.isEmpty,"旧缓存不能被误当作新的本机修改")
        #expect(restored.replica!.staged.isEmpty)
    }
    @Test func corruptQueueIsPreservedAndDoesNotBecomeEmpty() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let file=dir.appendingPathComponent("queue.json");let bytes=Data("{broken".utf8);try bytes.write(to:file)
        #expect(throws:(any Error).self) {try VaultReplicaJournal(url:file)}
        #expect(try Data(contentsOf:file) == bytes)
    }
}

@Suite("分布式同步 HTTP 与跨端互通", .serialized)
struct VaultReplicaIntegrationTests {
    private func emailScope(_ base:URL,_ email:String)->String {base.absoluteString.trimmingCharacters(in:CharacterSet(charactersIn:"/"))+"\n"+email}
    @Test(.enabled(if:ProcessInfo.processInfo.environment["TEXO_REPLICA_SERVER"] != nil))
    func desktopAndMobileExchangeOnlyNewChanges() async throws {
        let env=ProcessInfo.processInfo.environment
        let base=URL(string:env["TEXO_REPLICA_SERVER"]!)!
        let key=FixedVaultKey(SymmetricKey(data:Data(repeating:73,count:32)))
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("replica-test-\(UUID().uuidString)")
        defer {try? FileManager.default.removeItem(at:root)}
        let a=WebCredentialVault(url:root.appendingPathComponent("a/vault.json"),keySource:key,clock:{1000})
        let b=WebCredentialVault(url:root.appendingPathComponent("b/vault.json"),keySource:key,clock:{2000})
        let client=SyncClient(baseURL:base)
        let first=SyncEngine(vault:a,client:client,stateURL:root.appendingPathComponent("a/account.json"))
        let peer=SyncEngine(vault:b,client:client,stateURL:root.appendingPathComponent("b/account.json"))
        if let fixture=env["TEXO_REPLICA_FIXTURE"],FileManager.default.fileExists(atPath:fixture) {
            let value=try JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:fixture))) as! [String:String]
            try await first.login(email:value["email"]!,password:value["password"]!)
            let remoteRecord=try #require(a.syncedRemotes().first(where:{$0.name=="fixture"}))
            #expect(remoteRecord.displayName == "Android 已修改")
            #expect(remoteRecord.auto && remoteRecord.texoHome == "/tmp/fixture-core" && remoteRecord.workspaceOperationCompression == true)
            #expect(a.withRemotes {$0["fixture"]?.coreInstance} == "fixture-core")
            let remote=SyncAgentHistoryRemote(client:client,token:value["token"]!)
            let history=AgentHistoryReplica(key:key.vaultKey()!,directory:root.appendingPathComponent("history"),account:emailScope(base,value["email"]!),remote:remote)
            #expect(try await history.refreshLatest(identity:"mac/session")?.sequence == 3)
            return
        }
        let site=WebCredentialKey(profile:nil,scheme:"https",host:"fixture.example",port:443,realm:"test")
        a.save(.init(user:"fixture",password:"initial"),for:site)
        a.updateRemote(name:"fixture") {
            $0.host="demo@fixture";$0.auto=true;$0.texoHome="/tmp/fixture-core"
            $0.workspaceCompression=true;$0.workspaceOperationCompression=true;$0.coreInstance="fixture-core"
        }
        let tree=SyncedSidebar(machine:"mac",machineName:"Mac",workspace:"w",workspaceName:"共享工作区",current:true,
            nodes:[.init(isFolder:false,id:"web",name:"Fixture",depth:0,kind:"web",url:"https://fixture.example")])
        a.publishSidebars([tree],from:"mac")
        let email="replica-\(UUID().uuidString.lowercased())@example.test",password="isolated replica fixture"
        _=try await first.register(email:email,password:password)
        try await peer.login(email:email,password:password)
        #expect(b.credential(for:site)?.password == "initial")
        #expect(b.syncedSidebars(excluding:"other").first?.nodes.first?.name == "Fixture")
        a.save(.init(user:"fixture",password:"alpha"),for:site)
        b.save(.init(user:"fixture",password:"beta"),for:site)
        async let x:Void=first.sync();async let y:Void=peer.sync();_ = try await (x,y)
        for _ in 0..<3 {try await first.sync();try await peer.sync()}
        #expect(a.credential(for:site) == b.credential(for:site))
        #expect(a.history(for:site).contains(where:{$0.password=="alpha"}))
        #expect(a.replica?.pending.isEmpty == true && b.replica?.pending.isEmpty == true)
        let settled=a.exportContainer()
        try await first.sync();try await peer.sync()
        #expect(a.exportContainer() == settled)
        // Lost local entry is repaired by key without a full bootstrap/reset.
        var damaged=try VaultEntryContainer(data:#require(b.exportContainer()))
        damaged.entries.removeAll {$0.id==DerivedKeys(master:key.vaultKey()!).id(for:site)}
        let cache=try SQLiteCollections(url:SQLiteCollections.databaseURL(for:root.appendingPathComponent("b/vault.json")),kind:"vault")
        try cache.remove("vault.entries",DerivedKeys(master:key.vaultKey()!).id(for:site))
        let repaired=WebCredentialVault(url:root.appendingPathComponent("b/vault.json"),keySource:key)
        let repair=SyncEngine(vault:repaired,client:client,stateURL:root.appendingPathComponent("b/account.json"))
        try await repair.sync()
        #expect(repaired.credential(for:site) == a.credential(for:site))
        a.updateRemote(name:"fixture") {$0.displayName="离线队列"}
        let ids=a.replica!.pending.map(\.id)
        let reopened=WebCredentialVault(url:root.appendingPathComponent("a/vault.json"),keySource:key)
        let restarted=SyncEngine(vault:reopened,client:client,stateURL:root.appendingPathComponent("a/account.json"))
        #expect(reopened.replica!.pending.map(\.id) == ids)
        try await restarted.sync()
        if let fixture=env["TEXO_REPLICA_FIXTURE"] {
            let state=try JSONSerialization.jsonObject(with:Data(contentsOf:root.appendingPathComponent("a/account.json"))) as! [String:Any]
            let remote=SyncAgentHistoryRemote(client:client,token:state["token"] as! String)
            let history=AgentHistoryReplica(key:key.vaultKey()!,directory:root.appendingPathComponent("history"),account:emailScope(base,email),remote:remote)
            func frame(_ seq:Int,_ type:String)->Data {
                try! JSONSerialization.data(withJSONObject:["version":1,"type":type,"epoch":"e","sequence":seq,"before":NSNull(),"events":[["type":"user_message","seq":seq,"text":"跨端历史"]],"state":[]])
            }
            try await history.record(identity:"mac/session",envelope:frame(1,"panel_snapshot"))
            try await history.flush(identity:"mac/session")
            try await history.record(identity:"mac/session",envelope:frame(2,"panel_delta"),after:1)
            try await history.flush(identity:"mac/session")
            let output:[String:String]=["email":email,"password":password,"token":state["token"] as! String,"key":Data(repeating:73,count:32).base64EncodedString(),"server":base.absoluteString]
            try JSONSerialization.data(withJSONObject:output).write(to:URL(fileURLWithPath:fixture),options:.atomic)
        }
    }
}
