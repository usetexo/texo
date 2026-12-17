import CryptoKit
import Foundation
import Testing
@testable import TexoCore

private actor HistoryServer: AgentHistoryRemote {
    var heads: [String: (Int, Data)] = [:]
    var objects: [String: Data] = [:]
    var reads = 0
    var failObjects = false
    func head(_ id: String) -> (Int, Data?) { heads[id].map { ($0.0, $0.1) } ?? (0, nil) }
    func putHead(_ id: String, version: Int, blob: Data, objects: [String]) throws -> Int {
        let old = heads[id]
        guard (old?.0 ?? 0) == version else { throw SyncClient.Failure.conflict(version: old!.0, blob: old!.1) }
        heads[id] = (version + 1, blob); return version + 1
    }
    func object(_ id: String) throws -> Data? {
        reads += 1
        if failObjects { throw AgentHistoryReplica.Failure.unavailable }
        return objects[id]
    }
    func putObject(_ id: String, blob: Data) { objects[id] = blob }
    func resetReads() { reads = 0 }
    func setFailure(_ enabled: Bool) { failObjects = enabled }
    func install(_ fixture: [String: String], objects: [String: String]) {
        heads[fixture["headID"]!] = (1, Data(base64Encoded: fixture["blob"]!)!)
        for (id, value) in objects { self.objects[id] = Data(base64Encoded: value)! }
    }
}

struct AgentHistoryReplicaTests {
    @Test func cacheGenerationOrderingMatchesTheReplicaIndex() {
        #expect(AgentHistoryPage.isNewerEpoch("10-newer", than: "f-older"))
        #expect(!AgentHistoryPage.isNewerEpoch("f-older", than: "10-newer"))
        #expect(!AgentHistoryPage.isNewerEpoch("10-same", than: "10-same"))
        #expect(AgentHistoryPage.isNewerEpoch("legacy-new", than: "legacy-before"))
    }
    @Test func refreshedRecentWindowsStaySmallAndOverlappingDeltasDoNotReplayTwice() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "test")
        try await replica.record(identity: "s", envelope: frame(sequence: 100, before: 10))
        try await replica.record(identity: "s", envelope: frame("panel_delta", sequence: 200, before: nil), after: 100)
        try await replica.record(identity: "s", envelope: frame(sequence: 200, before: 150))
        #expect(try await replica.cachedLatest(identity: "s")?.lower == 150)
        #expect(try await replica.cachedLatest(identity: "s")?.frames.count == 1)
        let delta = try JSONSerialization.data(withJSONObject: ["version": 1, "type": "panel_delta", "epoch": "e", "sequence": 210,
            "events": [["seq": 199, "type": "notice", "message": "duplicate"], ["seq": 210, "type": "notice", "message": "new"]]])
        try await replica.record(identity: "s", envelope: delta, after: 190)
        let cached = try await replica.cachedLatest(identity: "s")
        let page = try #require(cached)
        #expect(page.sequence == 210 && !page.frames.last!.contains("duplicate"))
        try await replica.record(identity: "s", envelope: frame(sequence: 1, before: nil, epoch: "000000000000000000000000000000ff-1"))
        #expect(try await replica.cachedLatest(identity: "s")?.epoch.hasPrefix("0000") == true)
    }
    @Test func sharedEncryptedFixtureUsesTheSameIdentityAndPagesOnBothPlatforms() async throws {
        let source = TestSources.root
        let file = ProcessInfo.processInfo.environment["TEXO_HISTORY_FIXTURE"].map { URL(fileURLWithPath: $0) }
            ?? source.appendingPathComponent("test-fixtures/agent-history-v1.json")
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        let server = HistoryServer()
        await server.install(["headID": fixture["headID"] as! String, "blob": fixture["blob"] as! String], objects: fixture["objects"] as! [String: String])
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let replica = AgentHistoryReplica(key: SymmetricKey(data: Data(base64Encoded: fixture["key"] as! String)!), directory: dir, account: "test", remote: server)
        let latest = try await replica.refreshLatest(identity: "host/session")
        #expect(latest?.frames.first?.contains("最新进展") == true)
        #expect(await server.reads == 1)
        #expect(try await replica.page(identity: "host/session", epoch: "e", before: 9900, sequence: 10000, refresh: false) == nil)
        #expect(try await replica.page(identity: "host/session", epoch: "e", before: 101, sequence: 10000, refresh: false)?.frames.first?.contains("较早缓存") == true)
    }
    private func root() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func frame(_ type: String = "panel_snapshot", sequence: UInt64, before: UInt64?, text: String = "消息", epoch: String = "e") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "type": type, "epoch": epoch,
            "sequence": sequence, "before": before.map { NSNumber(value: $0) as Any } ?? NSNull(),
            "events": [["type": "user_message", "seq": sequence, "text": text]], "state": []])
    }
    @Test func decodedHistoryKeepsFrameOrderCursorAndLiveWatermark() throws {
        let frames = try [21, 22].map {
            String(decoding: try frame(sequence: UInt64($0), before: 20), as: UTF8.self)
        }
        let page = AgentHistoryPage(epoch: "e", sequence: 22, lower: 20, upper: 23, frames: frames)
        let object = try page.historyObject(before: 23, at: 100)
        let events = try #require(object["events"] as? [[String: Any]])
        #expect(events.compactMap { $0["seq"] as? Int } == [21, 22])
        #expect((object["before"] as? NSNumber)?.uint64Value == 20)
        #expect((object["sequence"] as? NSNumber)?.uint64Value == 100)
        #expect((object["cached_upper"] as? NSNumber)?.uint64Value == 23)
        let wire = try JSONSerialization.jsonObject(with: page.historyEnvelope(before: 23, at: 100)) as? NSDictionary
        #expect(wire == object as NSDictionary)
    }

    @Test func latestIsIndependentFromAHugeMissingMiddleAndHistoryIsDemandLoaded() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256), server = HistoryServer()
        let a = AgentHistoryReplica(key: key, directory: dir.appendingPathComponent("a"), account: "test", remote: server)
        try await a.record(identity: "host/session", envelope: frame(sequence: 100, before: nil))
        try await a.flush(identity: "host/session")
        try await a.record(identity: "host/session", envelope: frame(sequence: 10_000, before: 9900))
        try await a.flush(identity: "host/session")
        let b = AgentHistoryReplica(key: key, directory: dir.appendingPathComponent("b"), account: "test", remote: server)
        await server.resetReads()
        let latest = try await b.refreshLatest(identity: "host/session")
        #expect(latest?.sequence == 10_000)
        #expect(await server.reads == 1) // No old transcript download on first open.
        #expect(try await b.page(identity: "host/session", epoch: "e", before: 9900, sequence: 10_000, refresh: false) == nil)
        let acrossGap = try await b.previousPage(identity: "host/session", epoch: "e", before: 9900, sequence: 10000)
        let envelope = try JSONSerialization.jsonObject(with: #require(acrossGap).historyEnvelope(before: 9900, at: 10000, gapUntil: 9900)) as! [String: Any]
        #expect((envelope["events"] as? [[String: Any]])?.last?["type"] as? String == "notice")
        let old = try await b.page(identity: "host/session", epoch: "e", before: 101, sequence: 10_000, refresh: false)
        #expect(old?.sequence == 100)
        let offline = AgentHistoryReplica(key: key, directory: dir.appendingPathComponent("b"), account: "test")
        #expect(try await offline.cachedLatest(identity: "host/session")?.sequence == 10_000)
        #expect(try await offline.page(identity: "host/session", epoch: "e", before: 101, sequence: 10_000)?.lower == 0)
    }
    @Test func concurrentWritersUnionPagesAndNeverRegressTheLatest() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256), server = HistoryServer()
        let a = AgentHistoryReplica(key: key, directory: dir.appendingPathComponent("a"), account: "test", remote: server)
        let b = AgentHistoryReplica(key: key, directory: dir.appendingPathComponent("b"), account: "test", remote: server)
        try await a.record(identity: "s", envelope: frame(sequence: 100, before: 50))
        try await b.record(identity: "s", envelope: frame(sequence: 80, before: 30))
        try await a.flush(identity: "s"); try await b.flush(identity: "s")
        let c = AgentHistoryReplica(key: key, directory: dir.appendingPathComponent("c"), account: "test", remote: server)
        #expect(try await c.refreshLatest(identity: "s")?.sequence == 100)
        #expect(try await c.page(identity: "s", epoch: "e", before: 40, sequence: 100, refresh: false)?.lower == 30)
    }
    @Test func incompleteDownloadLeavesPriorCacheAndWrongAccountCannotDecrypt() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256), server = HistoryServer()
        let a = AgentHistoryReplica(key: key, directory: dir.appendingPathComponent("a"), account: "test", remote: server)
        try await a.record(identity: "s", envelope: frame(sequence: 10, before: nil)); try await a.flush(identity: "s")
        let b = AgentHistoryReplica(key: key, directory: dir.appendingPathComponent("b"), account: "test", remote: server)
        _ = try await b.refreshLatest(identity: "s")
        try await a.record(identity: "s", envelope: frame(sequence: 20, before: 10)); try await a.flush(identity: "s")
        await server.setFailure(true)
        await #expect(throws: (any Error).self) { try await b.refreshLatest(identity: "s") }
        #expect(try await b.cachedLatest(identity: "s")?.sequence == 10)
        let other = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir.appendingPathComponent("b"), account: "other", remote: server)
        #expect(try await other.refreshLatest(identity: "s") == nil)
    }
    @Test func invalidDeltaCannotAdvanceCursorAndLargePagesAreChunked() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "test")
        try await replica.record(identity: "s", envelope: frame(sequence: 10, before: nil, text: String(repeating: "中", count: 200_000)))
        await #expect(throws: (any Error).self) {
            try await replica.record(identity: "s", envelope: frame("panel_delta", sequence: 30, before: nil), after: 20)
        }
        #expect(try await replica.cachedLatest(identity: "s")?.sequence == 10)
        try await replica.record(identity: "s", envelope: frame("panel_delta", sequence: 30, before: nil), after: 10)
        #expect(try await replica.cachedLatest(identity: "s")?.frames.count == 2)
        #expect(try await replica.cachedLatest(identity: "s")?.sequence == 30)
        #expect(try await replica.page(identity: "s", epoch: "different", before: 10, sequence: 30) == nil)
    }
}

private actor ChangeHistoryServer: AgentHistoryRemote {
    nonisolated var incremental: Bool { true }
    var items:[String:(String,AgentHistoryChanges.Item)]=[:]
    var sequence:Int64=0
    var objects:[String:Data]=[:]
    var uploads=0
    func head(_ id:String) throws -> (Int,Data?) {throw AgentHistoryReplica.Failure.invalid}
    func putHead(_ id:String,version:Int,blob:Data,objects:[String]) throws -> Int {throw AgentHistoryReplica.Failure.invalid}
    func object(_ id:String)->Data? {objects[id]}
    func putObject(_ id:String,blob:Data) {objects[id]=blob}
    func changes(_ id:String,after:Int64,legacy:Bool)->AgentHistoryChanges {
        .init(cursor:sequence,has_more:false,items:after==sequence ? []:items.values.filter {$0.0==id}.map {$0.1},legacy_blob:nil)
    }
    func putDescriptor(_ head:String,id:String,blob:Data,objects:[String],supersedes:[String]) throws {
        guard objects.allSatisfy({self.objects[$0] != nil}) else {throw AgentHistoryReplica.Failure.unavailable}
        if items[id] == nil {sequence+=1;uploads+=1;items[id]=(head,.init(id:id,blob:blob.base64EncodedString()))}
        for prior in supersedes {items.removeValue(forKey:prior)}
    }
}
extension AgentHistoryReplicaTests {
    @Test func incrementalDescriptorsReplaceCoveredTailAndNeverUseWholeHeads() async throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let key=SymmetricKey(size:.bits256),server=ChangeHistoryServer()
        let a=AgentHistoryReplica(key:key,directory:dir.appendingPathComponent("a"),account:"test",remote:server)
        let b=AgentHistoryReplica(key:key,directory:dir.appendingPathComponent("b"),account:"test",remote:server)
        try await a.record(identity:"host/session",envelope:frame(sequence:100,before:90))
        try await a.flush(identity:"host/session")
        #expect(try await b.refreshLatest(identity:"host/session")?.sequence == 100)
        try await a.record(identity:"host/session",envelope:frame("panel_delta",sequence:101,before:nil),after:100)
        try await a.flush(identity:"host/session")
        #expect(await server.items.count == 1,"覆盖旧尾页后只保留新的描述与分块引用")
        #expect(try await b.refreshLatest(identity:"host/session")?.sequence == 101)
        let sent=await server.uploads
        try await a.flush(identity:"host/session");_ = try await b.refreshLatest(identity:"host/session")
        #expect(await server.uploads == sent)
    }
}

extension AgentHistoryReplicaTests {
    @Test func corruptHistoryCursorIsPreservedWithoutRestartingFromZero() async throws {
        let dir=try root();defer {try? FileManager.default.removeItem(at:dir)}
        let server=ChangeHistoryServer()
        let replica=AgentHistoryReplica(key:SymmetricKey(size:.bits256),directory:dir,account:"test",remote:server)
        try await replica.record(identity:"host/session",envelope:frame(sequence:1,before:nil))
        try await replica.flush(identity:"host/session")
        let files=try FileManager.default.contentsOfDirectory(at:dir.appendingPathComponent(replica.scope),includingPropertiesForKeys:nil)
        let head=try #require(files.first {$0.pathExtension=="head"})
        let cursor=head.deletingPathExtension().appendingPathExtension("cursor")
        let damaged=Data("broken cursor".utf8);try damaged.write(to:cursor)
        await #expect(throws:(any Error).self) {try await replica.refreshLatest(identity:"host/session")}
        #expect(try Data(contentsOf:cursor) == damaged)
    }
}

extension AgentHistoryReplicaTests {
    @Test func liveDeltasEncodeOnlyNewFramesAndRestartAuthenticatesTheExistingPage() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let replica = AgentHistoryReplica(key: key, directory: dir, account: "test")
        let start = ProcessInfo.processInfo.systemUptime
        try await replica.record(identity: "s", envelope: frame(sequence: 1, before: nil,
            text: String(repeating: "中", count: 350_000)))
        for seq in UInt64(2)...81 {
            try await replica.record(identity: "s", envelope: frame("panel_delta", sequence: seq, before: nil), after: seq - 1)
        }
        #expect(await replica.historyPageDecodes == 0)
        #expect(await replica.historyFramesEncoded == 81)
        print("METRIC history liveFrames=81 pageDecodes=0 encodedFrames=81 elapsedMS=\((ProcessInfo.processInfo.systemUptime - start) * 1000)")
        let restart = AgentHistoryReplica(key: key, directory: dir, account: "test")
        try await restart.record(identity: "s", envelope: frame("panel_delta", sequence: 82, before: nil), after: 81)
        #expect(await restart.historyPageDecodes == 1)
        #expect(try await restart.cachedLatest(identity: "s")?.frames.count == 82)
        #expect(try await restart.cachedLatest(identity: "s")?.sequence == 82)
        // A separate writer advances the authoritative head: the live cache must follow it.
        try await replica.record(identity: "s", envelope: frame("panel_delta", sequence: 83, before: nil), after: 82)
        #expect(await replica.historyPageDecodes == 1)
        #expect(await replica.liveCacheStatistics.pageChanged == 1)
        #expect(try await replica.cachedLatest(identity: "s")?.frames.count == 83)
    }

    @Test func replacedOrMissingChunkCannotBeBypassedByTheLiveCache() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "test")
        try await replica.record(identity: "s", envelope: frame(sequence: 10, before: nil,
            text: String(repeating: "abcdef", count: 100_000)))
        let files = try FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent(replica.scope), includingPropertiesForKeys: nil)
        let chunk = try #require(files.first { $0.pathExtension == "chunk" && (try? Data(contentsOf: $0).count) == 256 * 1024 + 28 })
        let bytes = try Data(contentsOf: chunk)
        var corrupted = bytes; corrupted[0] ^= 0xff
        try corrupted.write(to: chunk, options: .atomic)
        await #expect(throws: (any Error).self) {
            try await replica.record(identity: "s", envelope: frame("panel_delta", sequence: 11, before: nil), after: 10)
        }
        #expect(await replica.liveCacheStatistics.chunksChanged == 1)
        try FileManager.default.removeItem(at: chunk)
        await #expect(throws: (any Error).self) {
            try await replica.record(identity: "s", envelope: frame("panel_delta", sequence: 11, before: nil), after: 10)
        }
        #expect(await replica.liveCacheStatistics.unavailableChunks == 1)
        try bytes.write(to: chunk, options: .atomic)
        #expect(try await replica.cachedLatest(identity: "s")?.sequence == 10)
        try await replica.record(identity: "s", envelope: frame("panel_delta", sequence: 11, before: nil), after: 10)
        #expect(try await replica.cachedLatest(identity: "s")?.frames.count == 2)
    }

    @Test func evictedPagesReloadAndFailedWritesDoNotAdvanceTheLiveCache() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "test",
                                          liveCacheLimits: .init(pages: 4))
        for i in 0..<5 { try await replica.record(identity: "s\(i)", envelope: frame(sequence: 1, before: nil)) }
        try await replica.record(identity: "s0", envelope: frame("panel_delta", sequence: 2, before: nil), after: 1)
        #expect(await replica.historyPageDecodes == 1)
        let scope = dir.appendingPathComponent(replica.scope)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: scope.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scope.path) }
        await #expect(throws: (any Error).self) {
            try await replica.record(identity: "s0", envelope: frame("panel_delta", sequence: 3, before: nil), after: 2)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scope.path)
        #expect(try await replica.cachedLatest(identity: "s0")?.sequence == 2)
        try await replica.record(identity: "s0", envelope: frame("panel_delta", sequence: 3, before: nil), after: 2)
        #expect(try await replica.cachedLatest(identity: "s0")?.frames.count == 3)
        #expect(try await replica.cachedLatest(identity: "s0")?.sequence == 3)
    }
}

private final class HistoryRetentionState: @unchecked Sendable {
    private let lock = NSLock()
    private var retired: Set<String> = []
    func retire(_ ids: Set<String>) { lock.lock(); defer { lock.unlock() }; retired = ids }
    func retains(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return !retired.contains(id) }
}

extension AgentHistoryReplicaTests {
    @Test func archiveEvictsOnlyInactiveHistoryAndRejectsLatePeerReplay() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let policy = HistoryRetentionState(), key = SymmetricKey(size: .bits256)
        let replica = AgentHistoryReplica(key: key, directory: dir, account: "test", retainsHistory: policy.retains)
        let shared = try frame(sequence: 10, before: nil)
        try await replica.record(identity: "host/active", envelope: shared)
        let activeChunks = try Set(FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent(replica.scope), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "chunk" }.map(\.lastPathComponent))
        try await replica.record(identity: "host/archived", envelope: shared)
        try await replica.record(identity: "host/archived", envelope: frame("panel_delta", sequence: 11, before: nil, text: "retired"), after: 10)
        let catalog = try await replica.peerChanges(epoch: nil, after: 0)
        let scope = dir.appendingPathComponent(replica.scope)
        let originals = try FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil)
        for chunk in originals where chunk.pathExtension == "chunk" {
            try await replica.importPeerObject(chunk.deletingPathExtension().lastPathComponent, blob: Data(contentsOf: chunk), archive: true)
        }
        policy.retire(["host/archived"])
        #expect(try await replica.pruneInactiveHistories() > 0)
        #expect(try await replica.cachedLatest(identity: "host/archived") == nil)
        #expect(try await replica.cachedLatest(identity: "host/active")?.sequence == 10)
        let remainingChunks = try Set(FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "chunk" }.map(\.lastPathComponent))
        #expect(remainingChunks == activeChunks)
        let archivedChunks = try Set(FileManager.default.contentsOfDirectory(at: scope.appendingPathComponent("cloud-archive/objects"), includingPropertiesForKeys: nil).map(\.lastPathComponent))
        #expect(archivedChunks == activeChunks)
        try await replica.record(identity: "host/archived", envelope: shared)
        for item in catalog.items { try await replica.importPeerItem(item) }
        #expect(try await replica.cachedLatest(identity: "host/archived") == nil)
        let heads = try FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil).filter { $0.pathExtension == "head" }
        #expect(heads.count == 1)
        let restarted = AgentHistoryReplica(key: key, directory: dir, account: "test", retainsHistory: policy.retains)
        #expect(try await restarted.cachedLatest(identity: "host/active")?.sequence == 10)
        policy.retire([])
        for item in catalog.items { try await restarted.importPeerItem(item) }
        try await restarted.record(identity: "host/archived", envelope: shared)
        #expect(try await restarted.cachedLatest(identity: "host/archived")?.sequence == 10)
    }

    @Test func corruptRetainedIndexPreventsDestructiveCollection() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let policy = HistoryRetentionState()
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "test", retainsHistory: policy.retains)
        try await replica.record(identity: "host/active", envelope: frame(sequence: 10, before: nil))
        let scope = dir.appendingPathComponent(replica.scope)
        let head = try #require(FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil).first { $0.pathExtension == "head" })
        try Data("damaged".utf8).write(to: head)
        try await replica.record(identity: "host/archived", envelope: frame(sequence: 20, before: nil))
        let before = try FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil)
        policy.retire(["host/archived"])
        await #expect(throws: (any Error).self) { try await replica.pruneInactiveHistories() }
        #expect(before.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }
}

extension AgentHistoryReplicaTests {
    @Test func collectionRetriesAfterIndexesWereRemovedButObjectCleanupFailed() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let policy = HistoryRetentionState()
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "test", retainsHistory: policy.retains)
        try await replica.record(identity: "host/active", envelope: frame(sequence: 10, before: nil))
        let scope = dir.appendingPathComponent(replica.scope)
        let active = try Set(FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil).filter { $0.pathExtension == "chunk" }.map(\.lastPathComponent))
        try await replica.record(identity: "host/archived", envelope: frame(sequence: 20, before: nil))
        let blocked = scope.appendingPathComponent("cloud-archive/objects")
        try FileManager.default.createDirectory(at: blocked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a directory".utf8).write(to: blocked)
        policy.retire(["host/archived"])
        await #expect(throws: (any Error).self) { try await replica.pruneInactiveHistories() }
        #expect(try await replica.cachedLatest(identity: "host/active")?.sequence == 10)
        try FileManager.default.removeItem(at: blocked)
        #expect(try await replica.pruneInactiveHistories() > 0)
        let remaining = try Set(FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil).filter { $0.pathExtension == "chunk" }.map(\.lastPathComponent))
        #expect(remaining == active)
    }

    @Test func cachedLatestSnapshotReadsDirectlyWithoutActorContention() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let policy = HistoryRetentionState()
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "test", retainsHistory: policy.retains)
        try await replica.record(identity: "host/cold", envelope: frame(sequence: 42, before: 10))
        let direct = try replica.cachedLatestSnapshot(identity: "host/cold")
        let actorRead = try await replica.cachedLatest(identity: "host/cold")
        #expect(direct == actorRead)
        #expect(direct?.sequence == 42)
        #expect(direct?.lower == 10)
        #expect(try replica.cachedLatestSnapshot(identity: "host/missing") == nil)
        policy.retire(["host/cold"])
        #expect(try replica.cachedLatestSnapshot(identity: "host/cold") == nil)
    }

    @Test func identicalSnapshotSkipsReencryptionAndMultiChunkDecryptsInParallel() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let replica = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "test")
        let bigText = String(repeating: "abcdef0123456789", count: 70_000) // ~1.12 MiB -> >= 5 chunks
        let snapshot = try JSONSerialization.data(withJSONObject: [
            "version": 1, "type": "panel_snapshot", "epoch": "e1", "sequence": 50, "before": 10,
            "state": [], "events": [["type": "assistant_message", "seq": 50, "text": bigText]],
        ])
        try await replica.record(identity: "host/big", envelope: snapshot)
        let scopeDir = dir.appendingPathComponent(replica.scope)
        let headFile = try #require(FileManager.default.contentsOfDirectory(at: scopeDir, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "head" })
        let headBefore = try Data(contentsOf: headFile)
        let encodedBefore = await replica.historyFramesEncoded
        #expect(encodedBefore == 1)

        // Recording the exact same snapshot again (single or batch) must skip AES-GCM sealing and head rewrite.
        try await replica.record(identity: "host/big", envelope: snapshot)
        try await replica.recordBatch(identity: "host/big", receipts: [.init(envelope: snapshot)])
        #expect(await replica.historyFramesEncoded == encodedBefore)
        #expect(try Data(contentsOf: headFile) == headBefore)

        // Parallel multi-chunk decryption path (>= 4 chunks) must round-trip cleanly.
        let loaded = try #require(try replica.cachedLatestSnapshot(identity: "host/big"))
        #expect(loaded.sequence == 50)
        #expect(loaded.lower == 10)
        #expect(loaded.frames.count == 1)
        #expect(loaded.frames[0].contains(bigText))
    }

    @Test func incrementalHeadScanSkipsUnchangedHeadsAfterDirectoryTouch() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let clock = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))
        let replica = AgentHistoryReplica(
            key: SymmetricKey(size: .bits256), directory: dir, account: "test",
            now: { clock.withLock { $0 } }
        )
        for i in 1...5 {
            try await replica.record(identity: "host/s\(i)", envelope: frame(sequence: UInt64(i * 10), before: nil))
        }
        _ = try await replica.publishPeerChanges()
        let initialChecks = await replica.publishedHeadChecks
        #expect(initialChecks == 5)

        // Mutate directory mtime and advance past the 60s reconcile window without changing any head.
        clock.withLock { $0 = $0.addingTimeInterval(120) }
        let touch = dir.appendingPathComponent(replica.scope).appendingPathComponent("unrelated.tmp")
        try Data("x".utf8).write(to: touch)
        try FileManager.default.removeItem(at: touch)

        _ = try await replica.publishPeerChanges()
        #expect(await replica.publishedHeadChecks == initialChecks)

        // Updating a single session should only re-check that 1 head.
        try await replica.record(identity: "host/s1", envelope: frame(sequence: 99, before: nil))
        clock.withLock { $0 = $0.addingTimeInterval(120) }
        _ = try await replica.publishPeerChanges()
        #expect(await replica.publishedHeadChecks == initialChecks + 1)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}
