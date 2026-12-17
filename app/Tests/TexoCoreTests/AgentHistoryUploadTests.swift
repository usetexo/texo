import CryptoKit
import Foundation
import Testing
@testable import TexoCore

private final class UploadClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; value.addTimeInterval(seconds) }
}
private actor CapacityHistoryServer: AgentHistoryRemote {
    let incremental: Bool
    var full = true
    var legacyQuota = false
    var transient = false
    var loseReply = false
    var probes = 0
    var puts = 0
    var commits = 0
    var objects: [String: Data] = [:]
    init(incremental: Bool) { self.incremental = incremental }
    func configure(full: Bool = false, legacyQuota: Bool = false, transient: Bool = false, loseReply: Bool = false) {
        self.full = full; self.legacyQuota = legacyQuota; self.transient = transient; self.loseReply = loseReply
    }
    func prepareObject(_ id: String, bytes: Int) throws -> Bool {
        probes += 1
        if legacyQuota { return false }
        if transient { throw SyncClient.Failure.server(status: 503, message: "unavailable") }
        if objects[id] != nil { return true }
        if full { throw SyncClient.Failure.server(status: 507, message: "历史副本存储空间已满") }
        return false
    }
    func putObject(_ id: String, blob: Data) throws {
        puts += 1
        if full { throw SyncClient.Failure.server(status: legacyQuota ? 400 : 507, message: "历史副本存储空间已满") }
        objects[id] = blob
        if loseReply { loseReply = false; throw SyncClient.Failure.transport("response lost") }
    }
    func head(_ id: String) -> (Int, Data?) { (0, nil) }
    func object(_ id: String) -> Data? { objects[id] }
    func changes(_ id: String, after: Int64, legacy: Bool) -> AgentHistoryChanges { .init(cursor: 0, has_more: false, items: []) }
    func putHead(_ id: String, version: Int, blob: Data, objects: [String]) throws -> Int {
        try commit(objects); return version + 1
    }
    func putDescriptor(_ head: String, id: String, blob: Data, objects: [String], supersedes: [String]) throws { try commit(objects) }
    private func commit(_ ids: [String]) throws {
        guard ids.allSatisfy({ objects[$0] != nil }) else { throw SyncClient.Failure.server(status: 400, message: "历史分块尚未全部上传") }
        commits += 1
    }
}

struct AgentHistoryUploadTests {
    private func root() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("history-upload-\(UUID())")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true); return path
    }
    private func frame(_ text: String = "retained history") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version":1,"type":"panel_snapshot","epoch":"e","sequence":1,"before":NSNull(),"state":[],"events":[["type":"user_message","seq":1,"text":text]]])
    }
    @Test(arguments: [false, true]) func fullStorageBlocksAllSessionsAcrossRestartAndPreservesPendingData(incremental: Bool) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let clock = UploadClock(), server = CapacityHistoryServer(incremental: incremental), key = SymmetricKey(size: .bits256)
        let a = AgentHistoryReplica(key: key, directory: dir, account: "a", remote: server, now: clock.now)
        try await a.record(identity: "one", envelope: frame("first history")); try await a.record(identity: "two", envelope: frame())
        for _ in 0..<10 { try? await a.flush(identity: "one"); try? await a.flush(identity: "two") }
        #expect(await server.probes == 1); #expect(await server.puts == 0); #expect(await server.commits == 0)
        let restarted = AgentHistoryReplica(key: key, directory: dir, account: "a", remote: server, now: clock.now)
        try? await restarted.flushPending()
        #expect(await server.probes == 1)
        #expect(try await restarted.cachedLatest(identity: "one")?.sequence == 1)
        let other = AgentHistoryReplica(key: key, directory: dir, account: "b", remote: server, now: clock.now)
        try await other.record(identity: "three", envelope: frame()); try? await other.flushPending()
        #expect(await server.probes == 2)
        await server.configure(); clock.advance(899)
        try? await restarted.flushPending(); #expect(await server.probes == 2)
        clock.advance(2); try await restarted.flushPending()
        #expect(await server.commits == 2); #expect(await server.puts == 2)
        let count = await server.probes; try await restarted.flushPending(); #expect(await server.probes == count)
        #expect(try await restarted.cachedLatest(identity: "two")?.frames.first?.contains("retained history") == true)
    }
    @Test func legacyQuotaErrorsAlsoSuppressRepeatedLargeUploads() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let server = CapacityHistoryServer(incremental: true)
        await server.configure(full: true, legacyQuota: true)
        let key = SymmetricKey(size: .bits256)
        let a = AgentHistoryReplica(key: key, directory: dir, account: "a", remote: server)
        try await a.record(identity: "s", envelope: frame(String(repeating: "x", count: 400_000)))
        for _ in 0..<20 { try? await a.flushPending() }
        let restarted = AgentHistoryReplica(key: key, directory: dir, account: "a", remote: server)
        try? await restarted.flushPending()
        #expect(await server.puts == 1)
        #expect(try await restarted.cachedLatest(identity: "s")?.frames.first?.contains(String(repeating: "x", count: 1_000)) == true)
    }
    @Test(arguments: [false, true]) func lostAcknowledgementChecksExistenceInsteadOfResendingBody(incremental: Bool) async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let clock = UploadClock(), server = CapacityHistoryServer(incremental: incremental)
        await server.configure(loseReply: true)
        let a = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "a", remote: server, now: clock.now)
        try await a.record(identity: "s", envelope: frame()); try? await a.flushPending()
        #expect(await server.puts == 1); #expect(await server.commits == 0)
        clock.advance(31); try await a.flushPending()
        #expect(await server.probes == 2); #expect(await server.puts == 1); #expect(await server.commits == 1)
    }
    @Test func serviceFailuresBackOffExponentiallyAndRecoveryResetsTheDelay() async throws {
        let dir = try root(); defer { try? FileManager.default.removeItem(at: dir) }
        let clock = UploadClock(), server = CapacityHistoryServer(incremental: true)
        await server.configure(transient: true)
        let a = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: dir, account: "a", remote: server, now: clock.now)
        try await a.record(identity: "s", envelope: frame()); try? await a.flushPending()
        clock.advance(31); try? await a.flushPending(); #expect(await server.probes == 2)
        clock.advance(31); try? await a.flushPending(); #expect(await server.probes == 2)
        await server.configure(); clock.advance(30); try await a.flushPending(); #expect(await server.commits == 1)
        await server.configure(transient: true); try await a.record(identity: "other", envelope: frame("new distinct history")); try? await a.flushPending()
        let attempts = await server.probes; clock.advance(31); try? await a.flushPending()
        #expect(await server.probes == attempts + 1)
    }
}
