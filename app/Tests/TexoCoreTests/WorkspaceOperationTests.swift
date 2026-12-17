import Foundation
import Testing
@testable import TexoCore

@Suite("布局 OP 与本地持久队列") struct WorkspaceOperationTests {
    let identity = WorkspaceSyncIdentity(machine: "mac-one")

    @Test("轮询索引保留完整历史的域、删除事实及最新归档值")
    func maintenanceIndexMatchesJournal() throws {
        var operations: [WorkspaceOperation] = []
        for i in 0..<400 {
            let archive: Data? = i % 5 == 0 ? nil : Data((i % 2 == 0 ? "true" : "false").utf8)
            let deleted = Data((i % 11 == 0 ? "true" : "false").utf8)
            let changes: [WorkspaceOperation.Change] = [
                .init(["session", "mac-one/\(i % 13)", "workspace"], Data("\"one\"".utf8)),
                .init(["session", "mac-one/\(i % 13)", "archived"], archive),
                .init(["folder", "group-\(i % 7)", "parent"], nil),
                .init(["session", "mac-one/\(i % 17)", "deleted"], deleted)]
            operations.append(.init(id: "op-\(i)", actor: "peer-\(i % 3)", counter: Int64(i / 4), changes: changes))
        }
        for journal in [operations, Array(operations.reversed()) + operations] {
            let index = WorkspaceOperations.Index(journal)
            let changes = journal.flatMap(\.changes)
            let domains = Set(changes.map { WorkspaceOperation.domainPath($0.path) })
            let sessions = Set(changes.filter { $0.path[0] == "session" }.map { $0.path[1] })
            let deleted = Set(changes.filter { $0.path.last == "deleted" && $0.value == Data("true".utf8) }.map { $0.path[1] })
            #expect(index.domains == domains)
            #expect(index.sessions == sessions)
            #expect(index.deleted == deleted)
            #expect(index.deletedSessions == Set(changes.filter { $0.path[0] == "session" && $0.path.last == "deleted" && $0.value == Data("true".utf8) }.map { $0.path[1] }))
            #expect(index.counter == journal.map(\.counter).max())
            let archives = Dictionary(grouping: journal.flatMap { op in
                op.changes.filter { $0.path.last == "archived" }.map { ($0.path[1], op, $0.value) }
            }, by: { $0.0 })
            #expect(Set(index.archives.keys) == Set(archives.keys))
            for (id, values) in archives {
                let latest = try #require(values.max { ($0.1.counter, $0.1.actor, $0.1.id) < ($1.1.counter, $1.1.actor, $1.1.id) })
                #expect(index.archives[id]?.value == latest.2)
            }
            let local = WorkspaceSyncProjection(initial(), identity: identity)
            #expect(WorkspaceOperations.seed(.init(), local: local, domains: index.domains)
                == WorkspaceOperations.seed(.init(), local: local, known: journal))
        }
    }

    @Test("热缓存轮询不重写记录，远端新会话及归档变化仍进入生命周期收集")
    func maintenanceCacheTracksMergeAndArchive() throws {
        let key = FixedVaultKey(), one = vault("index-one", key: key), peer = vault("index-peer", key: key)
        let base = WorkspaceSyncProjection(initial(), identity: identity)
        let source: Set<String> = ["mac-one/a", "mac-one/b", "mac-one/c"]
        try one.collectWorkspaceOperations(local: base, writer: identity.machine, sourceSessions: source)
        let original = try #require(one.exportContainer())
        for _ in 0..<3 {
            one.migrateReplicaSnapshots(legacy: base)
            try one.collectWorkspaceOperations(local: base, writer: identity.machine, sourceSessions: source)
            #expect(one.exportContainer() == original)
        }
        _ = peer.merge(remoteContainer: original)
        var extended = initial(); extended.adopt("d", into: "one")
        try peer.collectWorkspaceOperations(local: .init(extended, identity: identity), writer: "peer")
        _ = one.merge(remoteContainer: try #require(peer.exportContainer()))
        #expect(one.syncedWorkspaces()?.containsSession("d", identity: identity) == true)
        let merged = one.exportContainer()
        try one.collectWorkspaceOperations(local: base, writer: identity.machine, sourceSessions: source)
        #expect(one.exportContainer() == merged, "Deleted sessions do not emit synced lifecycle ops")
        try one.recordWorkspaceArchive(session: "mac-one/a", archived: true, writer: "peer")
        try one.collectWorkspaceOperations(local: base, writer: identity.machine, sourceSessions: source, archived: ["mac-one/a"])
        #expect(one.exportContainer() == merged, "Archived sessions do not emit synced lifecycle ops")
    }

    @Test("迁移写入失败后重新收集相同内容不会被残留索引跳过")
    func maintenanceCacheRollsBackFailedSeed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ops-index-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("directory")
        let key = FixedVaultKey(), url = directory.appendingPathComponent("vault.json")
        let one = WebCredentialVault(url: url, keySource: key)
        let base = WorkspaceSyncProjection(initial(), identity: identity)
        try one.collectWorkspaceOperations(local: base, writer: identity.machine)
        var extended = initial(); extended.adopt("d", into: "one")
        let next = WorkspaceSyncProjection(extended, identity: identity)
        let failure=try SQLiteWriteFailure(directory)
        #expect(throws: WebCredentialVault.WorkspaceOperationFailure.self) {
            try one.collectWorkspaceOperations(local: next, writer: identity.machine)
        }
        #expect(one.syncedWorkspaces()?.containsSession("d", identity: identity) == false)
        try failure.restore()
        try one.collectWorkspaceOperations(local: next, writer: identity.machine)
        #expect(one.syncedWorkspaces()?.containsSession("d", identity: identity) == true)
        let reopened = WebCredentialVault(url: url, keySource: key)
        #expect(reopened.syncedWorkspaces() == one.syncedWorkspaces())
    }

    @Test("顺序差分保留原算法的最早最长子序列，包括增删与同长度选择")
    func stationaryMatchesOriginalChoice() {
        func original(_ before: [[String]], _ after: [[String]]) -> Set<[String]> {
            let indices = Dictionary(uniqueKeysWithValues: before.enumerated().map { ($0.element, $0.offset) })
            let pairs = after.compactMap { id in indices[id].map { (id, $0) } }
            var paths: [[[String]]] = [], best: [[String]] = []
            for (id, index) in pairs {
                var path: [[String]] = []
                for (at, prior) in pairs.prefix(paths.count).enumerated() where prior.1 < index && paths[at].count > path.count { path = paths[at] }
                path.append(id); paths.append(path)
                if path.count > best.count { best = path }
            }
            return Set(best)
        }
        let before = (0..<6).map { ["session", "mac-one/\($0)"] }
        func verify(_ prefix: [[String]], _ remaining: [[String]]) {
            #expect(WorkspaceOperations.stationary(before: before, after: prefix) == original(before, prefix))
            guard !remaining.isEmpty else { return }
            for index in remaining.indices {
                var rest = remaining; let next = rest.remove(at: index)
                verify(prefix + [next], rest)
            }
        }
        verify([], before)
        let added = [["folder", "new"]] + before + [["session", "new"]]
        #expect(WorkspaceOperations.stationary(before: before, after: added) == Set(before))
        #expect(WorkspaceOperations.stationary(before: [], after: added).isEmpty)
        let large = (0..<10_000).map { ["session", "mac-one/\($0)"] }
        #expect(WorkspaceOperations.stationary(before: large, after: Array(large.dropFirst()) + [large[0]]) == Set(large.dropFirst()))
    }

    @Test("保险库投影缓存随远端别名映射及墓碑变化更新")
    func projectionCacheTracksAliasChanges() throws {
        let one = vault("cache-alias", key: FixedVaultKey())
        let state = Workspaces(list: [.init(id: "one", name: "one", members: ["alias/a"])])
        try one.collectWorkspaceOperations(local: WorkspaceSyncProjection(state, identity: identity), writer: identity.machine)
        let unresolved = WorkspaceSyncProjection.key(["session", "remote:alias/a", "workspace"])
        let resolved = WorkspaceSyncProjection.key(["session", "mac-peer/a", "workspace"])
        #expect(one.syncedWorkspaces()?.fields[unresolved] != nil)
        one.updateRemote(name: "alias") { $0.host = "relay:mac-peer"; $0.relayName = "mac-peer" }
        #expect(one.syncedWorkspaces()?.fields[resolved] != nil)
        #expect(one.syncedWorkspaces()?.fields[unresolved] == nil)
        one.updateRemote(name: "alias") { $0.deleted = true }
        #expect(one.syncedWorkspaces()?.fields[unresolved] != nil)
        #expect(one.syncedWorkspaces()?.fields[resolved] == nil)
    }

    @Test("投影缓存对本地写入、远端合并及写失败回滚失效")
    func projectionCacheTracksJournalMutations() throws {
        let key = FixedVaultKey(), one = vault("cache-one", key: key), peer = vault("cache-peer", key: key)
        let state = initial(), before = WorkspaceSyncProjection(state, identity: identity)
        try one.collectWorkspaceOperations(local: before, writer: identity.machine)
        let original = try #require(one.syncedWorkspaces())
        #expect(one.syncedWorkspaces() == original)
        _ = peer.merge(remoteContainer: try #require(one.exportContainer()))
        _ = peer.syncedWorkspaces()
        var changed = state; changed.move(session: "a", to: "two")
        try one.recordWorkspaceEdit(from: before, to: WorkspaceSyncProjection(changed, identity: identity), writer: identity.machine)
        let moved = try #require(one.syncedWorkspaces())
        #expect(moved.applying(to: state, identity: identity).owner(of: "a") == "two")
        _ = peer.merge(remoteContainer: try #require(one.exportContainer()))
        #expect(peer.syncedWorkspaces() == moved)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ops-cache-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("directory")
        let failing = WebCredentialVault(url: directory.appendingPathComponent("vault.json"), keySource: key)
        try failing.collectWorkspaceOperations(local: before, writer: identity.machine)
        let durable = try #require(failing.syncedWorkspaces())
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        #expect(throws: WebCredentialVault.WorkspaceOperationFailure.self) {
            try failing.recordWorkspaceEdit(from: before, to: WorkspaceSyncProjection(changed, identity: identity), writer: identity.machine)
        }
        #expect(failing.syncedWorkspaces() == durable)
    }

    @Test("内存路径合并保留含转义字符的身份、远端别名与独立字段")
    func structuredPathsPreserveIdentityAndAliases() {
        let id = "a/\"中文\\\n"
        func value(_ text: String) -> Data { try! WorkspaceSyncProjection.encoder.encode(text) }
        let original = WorkspaceOperation(id: "seed-weird", actor: "legacy", counter: 0, intent: "seed", changes: [
            .init(["session", "remote:alias/" + id, "workspace"], value("one")),
            .init(["session", "remote:alias/" + id, "folder"], value("old")),
            .init(["session", "remote:alias/" + id, "note"], value("independent")),
            .init(["session", "remote:alias/other", "workspace"], value("one"))])
        let move = WorkspaceOperation(id: "move-weird", actor: "mac-two", counter: 1, changes: [
            .init(["session", "mac-peer/" + id, "workspace"], value("two")),
            .init(["session", "mac-peer/" + id, "folder"], nil)])
        let projection = WorkspaceOperations.projection([original, move], aliases: ["alias": "mac-peer"])
        let expected = [
            WorkspaceSyncProjection.key(["session", "mac-peer/" + id, "workspace"]): value("two"),
            WorkspaceSyncProjection.key(["session", "mac-peer/" + id, "note"]): value("independent"),
            WorkspaceSyncProjection.key(["session", "mac-peer/other", "workspace"]): value("one")]
        #expect(projection.fields == expected)
        #expect(WorkspaceOperations.projection([move, original, move], aliases: ["alias": "mac-peer"]) == projection)
    }
    func initial() -> Workspaces {
        var w = Workspaces(list: [.init(id:"one",name:"一"), .init(id:"two",name:"二")])
        for id in ["a","b","c"] { w.adopt(id,into:"one") }
        w.updateLayout(of:"one") { $0.addFolder(name:"组",id:"group");$0.order=["a":0,"b":1,"c":2] }
        return w
    }
    func vault(_ name: String, key: FixedVaultKey) -> WebCredentialVault {
        WebCredentialVault(url: FileManager.default.temporaryDirectory.appendingPathComponent("ops-\(name)-\(UUID())/vault.json"), keySource:key)
    }
    @Test("不同 tab 的并发移动独立合并，同一位置字段不会拼接") func independentMoves() throws {
        let key=FixedVaultKey(), a=vault("a",key:key),b=vault("b",key:key)
        let state=initial(), before=WorkspaceSyncProjection(state,identity:identity)
        try a.collectWorkspaceOperations(local:before,writer:"mac-one")
        _=b.merge(remoteContainer:try #require(a.exportContainer()))
        var x=state,y=state
        x.move(session:"a",to:"two");y.updateLayout(of:"one") {$0.placement["b"]="group"}
        try a.recordWorkspaceEdit(from:before,to:WorkspaceSyncProjection(x,identity:identity),writer:"mac-one")
        try b.recordWorkspaceEdit(from:before,to:WorkspaceSyncProjection(y,identity:identity),writer:"mac-two")
        let left=try #require(a.exportContainer()), right=try #require(b.exportContainer())
        _=a.merge(remoteContainer:right);_=b.merge(remoteContainer:left)
        #expect(a.syncedWorkspaces()==b.syncedWorkspaces())
        let result=try #require(a.syncedWorkspaces()).applying(to:state,identity:identity)
        #expect(result.owner(of:"a")=="two")
        #expect(result["one"]?.layout.placement["b"]=="group")
        #expect(result.owner(of:"c")=="one")
        #expect(!a.merge(remoteContainer:try #require(b.exportContainer())))
    }
    @Test("旧快照缺席和高墙钟墓碑不产生新 OP，也不能覆盖已有操作") func legacyCannotEraseOperations() throws {
        let key=FixedVaultKey(),a=vault("seed",key:key)
        let before=WorkspaceSyncProjection(initial(),identity:identity)
        a.publishWorkspaces(before,previous:nil,writer:"mac-one")
        try a.collectWorkspaceOperations(local:before,writer:"mac-one")
        let snapshot=try #require(a.exportContainer())
        var empty=initial();empty.forget(session:"a")
        a.publishWorkspaces(WorkspaceSyncProjection(empty,identity:identity),previous:before,writer:"old",excludingSessions:["mac-one/a"])
        try a.collectWorkspaceOperations(local:WorkspaceSyncProjection(empty,identity:identity),writer:"mac-two")
        #expect(a.syncedWorkspaces()?.containsSession("a",identity:identity)==true)
        #expect(snapshot != a.exportContainer()) // legacy ciphertext changed; journal meaning did not.
    }
    @Test("归档与删除不写入同步生命周期 OP，并在检查点中被裁剪") func lifecycle() throws {
        let key=FixedVaultKey(),a=vault("lifecycle",key:key),base=WorkspaceSyncProjection(initial(),identity:identity)
        try a.collectWorkspaceOperations(local:base,writer:"mac-one")
        try a.configureReplica(scope:"lifecycle-scope")
        let journal = try #require(a.replica)
        try journal.acknowledge(journal.pending.map(\.id))
        let before = a.exportContainer()
        try a.collectWorkspaceOperations(local:base,writer:"mac-one",sourceSessions:["mac-one/a","mac-one/b","mac-one/c"],archived:["mac-one/a"])
        #expect(a.exportContainer() == before, "Archiving must not emit synced lifecycle ops")
        try a.collectWorkspaceOperations(local:base,writer:"mac-one",sourceSessions:["mac-one/b","mac-one/c"])
        #expect(a.exportContainer() == before, "Deleting must not emit synced lifecycle ops")
        let keep = try #require(try a.replicaCheckpointKeep())
        #expect(keep.count <= journal.snapshot.heads.count)
    }
    @Test("离线操作在重载和换密钥后保留，落盘失败不得进入同步快照") func durability() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("ops-durable-\(UUID())")
        defer {try? FileManager.default.removeItem(at:root)}
        let key=FileVaultKey(root:root.path),url=root.appendingPathComponent("vault.json")
        let one=WebCredentialVault(url:url,keySource:key),before=WorkspaceSyncProjection(initial(),identity:identity)
        try one.collectWorkspaceOperations(local:before,writer:"mac-one")
        var changed=initial();changed.move(session:"a",to:"two")
        try one.recordWorkspaceEdit(from:before,to:WorkspaceSyncProjection(changed,identity:identity),writer:"mac-one")
        let two=WebCredentialVault(url:url,keySource:key)
        #expect(two.syncedWorkspaces()==one.syncedWorkspaces())
        let newKey=FixedVaultKey();#expect(two.rekey(to:try #require(newKey.vaultKey())))
        let peer=vault("new-key",key:newKey);_=peer.merge(remoteContainer:try #require(two.exportContainer()))
        #expect(peer.syncedWorkspaces()==one.syncedWorkspaces())
        let blocking=root.appendingPathComponent("not-a-directory");try Data().write(to:blocking)
        let failed=WebCredentialVault(url:blocking.appendingPathComponent("vault.json"),keySource:key)
        #expect(throws:WebCredentialVault.WorkspaceOperationFailure.self) {try failed.recordWorkspaceEdit(from:before,to:WorkspaceSyncProjection(changed,identity:identity),writer:"mac-one")}
        #expect(failed.syncedWorkspaces()==nil)
    }
    @Test("移动只修改目标 tab 的位置；并发插入稳定且不会重写兄弟") func positions() throws {
        let initial=initial(),projection=WorkspaceSyncProjection(initial,identity:identity)
        let seed=try #require(WorkspaceOperations.seed(.init(),local:projection,known:[]))
        let current=WorkspaceOperations.projection([seed])
        var changed=initial;changed.updateLayout(of:"one") {$0.order=["a":1,"b":0,"c":2]}
        let op=try #require(WorkspaceOperations.edit(from:projection,to:WorkspaceSyncProjection(changed,identity:identity),current:current,actor:"mac-one",counter:1,moving:[["session","mac-one/b"]]))
        let placements=op.changes.filter {WorkspaceOperation.domain($0.path).hasSuffix("placement\"]")}
        #expect(Set(placements.map {$0.path[1]})==["mac-one/b"])
        let result=WorkspaceOperations.projection([seed,op]).applying(to:initial,identity:identity)
        #expect((result["one"]?.layout.order["b"] ?? 9)<(result["one"]?.layout.order["a"] ?? 0))
        var left:String?=nil;let right="V"
        for _ in 0..<200 {let middle=WorkspaceOperations.between(left,right);#expect(left.map {$0<middle} ?? true);#expect(middle<right);left=middle}
    }
    @Test("Swift 与 Android 使用同一份 OP 合并和删除样例") func crossLanguageFixture() throws {
        struct Fixture: Decodable {var operations:[WorkspaceOperation];var expected:[String:Data]}
        let root=TestSources.root
        let fixture=try JSONDecoder().decode(Fixture.self,from:Data(contentsOf:root.appendingPathComponent("test-fixtures/workspace-operations-v1.json")))
        let result=WorkspaceOperations.projection(fixture.operations)
        #expect(result.fields==fixture.expected)
        #expect(WorkspaceOperations.projection(fixture.operations.reversed()+fixture.operations)==result)
        let local=result.applying(to:initial(),identity:identity)
        #expect(local["one"]?.name=="Renamed")
        #expect(local["one"]?.layout.folder("group")==nil)
        #expect(local["one"]?.layout.placement["a"]==nil)
    }

    @Test("同一 OP 乱序重复重放与冲突位置整体裁决") func deterministicReplay() throws {
        func change(_ field:String,_ value:String?) -> WorkspaceOperation.Change {.init(["session","mac-one/a",field],value.map {try! WorkspaceSyncProjection.encoder.encode($0)})}
        let seed=try #require(WorkspaceOperations.seed(.init(),local:WorkspaceSyncProjection(initial(),identity:identity),known:[]))
        let a=WorkspaceOperation(id:"move-a",actor:"a",counter:1,changes:[change("workspace","one"),change("folder","group"),change("position","A")])
        let b=WorkspaceOperation(id:"move-b",actor:"b",counter:1,changes:[change("workspace","two"),change("folder",nil),change("position","B")])
        let expected=WorkspaceOperations.projection([seed,a,b])
        for ops in [[b,a,seed,b],[a,b,b,seed],[seed,b,a]] {#expect(WorkspaceOperations.projection(ops)==expected)}
        let result=expected.applying(to:initial(),identity:identity)
        #expect(result.owner(of:"a")=="two")
        #expect(result["two"]?.layout.placement["a"]==nil)
    }

    @Test("远端别名归一到稳定机器，非法位置不进入重放") func aliasesAndValidation() throws {
        let op = WorkspaceOperation(actor:"phone",counter:1,changes:[
            .init(["session","remote:core/a","workspace"],Data("\"one\"".utf8)),
            .init(["session","remote:core/a","position"],Data("\"V\"".utf8)),
            .init(["workspace","one","cwd","remote:core"],Data("\"/project\"".utf8))])
        let result=WorkspaceOperations.projection([op],aliases:["core":"core-stable"])
        #expect(result.fields[WorkspaceSyncProjection.key(["session","core-stable/a","workspace"])] != nil)
        #expect(result.fields[WorkspaceSyncProjection.key(["workspace","one","cwd","core-stable"])] != nil)
        var invalid=op;invalid.changes[1].value=Data("\"bad!\"".utf8)
        #expect(!invalid.valid)
        #expect(WorkspaceOperations.projection([invalid]).fields.isEmpty)
        let key=FixedVaultKey(),store=vault("confirmed-archive",key:key)
        try store.collectWorkspaceOperations(local:WorkspaceSyncProjection(initial(),identity:identity),writer:"mac-one")
        let beforeArchive = store.exportContainer()
        try store.recordWorkspaceArchive(session:"mac-one/a",archived:true,writer:"phone")
        #expect(store.exportContainer() == beforeArchive)
        try store.recordWorkspaceArchive(session:"mac-one/a",archived:false,writer:"phone")
        #expect(store.exportContainer() == beforeArchive)
    }
}

extension WorkspaceOperationTests {
    @Test func historyRetentionFollowsExplicitLifecycleAndKeepsUnknownOfflineSessions() throws {
        let key = FixedVaultKey(), store = vault("retention", key: key)
        #expect(store.retainsAgentHistory(identity: "remote/unknown"))
        let before = store.exportContainer()
        try store.recordWorkspaceArchive(session: "mac-one/a", archived: true, writer: "mac-one")
        #expect(store.exportContainer() == before, "Archive does not emit synced lifecycle ops")
        #expect(store.retainsAgentHistory(identity: "mac-one/a"))
        // Pre-existing historical deleted/archived operations still project as inactive until checkpointed away.
        let crypto = DerivedKeys(master: try #require(key.vaultKey()))
        let del = WorkspaceOperation(id: "hist-del", actor: "mac-one", counter: 2, intent: "lifecycle",
            changes: [.init(["session", "mac-one/a", "deleted"], Data("true".utf8))])
        let id = crypto.id(canonical: del.canonical)
        let box = try #require(crypto.seal(try WorkspaceSyncProjection.encoder.encode(del), id: id))
        _ = store.merge(remoteContainer: try VaultEntryContainer(version: 1, cipher: "AES-256-GCM", kdf: "HKDF-SHA256",
            entries: [.init(id: id, box: box.base64EncodedString())]).encoded())
        #expect(!store.retainsAgentHistory(identity: "mac-one/a"))
        #expect(store.retainsAgentHistory(identity: "mac-one/b"))
    }
}

extension WorkspaceOperationTests {
    @Test("工作区布局编辑直接进入加密容器，远端合并后无需额外开关即可收敛")
    func localEditsAlwaysPublishToPeers() throws {
        let key=FixedVaultKey(),one=vault("always-publish",key:key),peer=vault("always-peer",key:key)
        let before=WorkspaceSyncProjection(initial(),identity:identity)
        var next=initial();next.rename("one",to:"始终同步编辑")
        try one.recordWorkspaceEdit(from:before,to:WorkspaceSyncProjection(next,identity:identity),writer:identity.machine)
        #expect(one.syncedWorkspaces()?.applying(to:initial(),identity:identity)["one"]?.name=="始终同步编辑")
        let published=try #require(one.exportContainer())
        _=peer.merge(remoteContainer:published)
        #expect(peer.syncedWorkspaces()?.applying(to:initial(),identity:identity)["one"]?.name=="始终同步编辑")
        #expect(one.exportContainer()==published)
    }
    @Test("挂起与外部引用跨机器往返，未整理标注不生成 broker 会话")
    func sharedSuspensionAndExternalReferences() throws {
        var source=initial()
        source.updateLayout(of:"one") {
            $0.setSuspended(true,for:"a")
            $0.placement["external:codex:thread"]="group"
            $0.setTags(["工作"],for:"external:codex:thread")
        }
        let projected=WorkspaceSyncProjection(source,identity:identity)
        let key=WorkspaceSyncProjection.key(["session","mac-one/external:codex:thread","reference"])
        #expect(projected.fields[key] != nil)
        let other=WorkspaceSyncIdentity(machine:"mac-two",remoteMachines:["one":"mac-one"])
        let replica=projected.applying(to:Workspaces(),identity:other)
        #expect(replica["one"]?.layout.isSuspended("one/a")==true)
        #expect(replica["one"]?.layout.placement["one/external:codex:thread"]=="group")
        #expect(replica["one"]?.layout.tags(of:"one/external:codex:thread")==["工作"])
        let returned=WorkspaceSyncProjection(replica,identity:other).applying(to:source,identity:identity)
        #expect(returned["one"]?.layout.isSuspended("a")==true)
        #expect(returned["one"]?.layout.placement["external:codex:thread"]=="group")
    }
}
