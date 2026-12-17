import CryptoKit
import Foundation
import Testing
@testable import TexoCore

private final class EnergyClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: TimeInterval) { lock.lock(); defer { lock.unlock() }; date.addTimeInterval(seconds) }
}

struct SyncIncrementalWorkTests {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("sync-work-\(UUID())") }
    private func frame(_ sequence: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "type": "panel_snapshot", "epoch": "e",
            "sequence": sequence, "before": NSNull(), "events": [["type": "user_message", "seq": sequence, "text": "message \(sequence)"]], "state": []])
    }

    @Test func unchangedCompactionDoesNoEncodingAndMergesInvalidateOnlyTheirOperation() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey()
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: key)
        try vault.configureReplica(scope: "work")
        var fields = [String: Data]()
        for i in 0..<16 {
            fields[WorkspaceSyncProjection.key(["workspace", "w\(i)", "name"])] = Data("\"note\"".utf8)
            try vault.collectWorkspaceOperations(local: .init(fields: fields), writer: "mac")
        }
        vault.compactWorkspaceOperations()
        let before = vault.workspaceCompactionEncodes
        for _ in 0..<30 { vault.compactWorkspaceOperations() }
        #expect(vault.workspaceCompactionEncodes == before)
        let peer = WebCredentialVault(url: root.appendingPathComponent("peer.json"), keySource: key)
        #expect(peer.merge(remoteContainer: try #require(vault.exportContainer())))
        let old = WorkspaceSyncProjection(fields: fields)
        fields[WorkspaceSyncProjection.key(["workspace", "w0", "name"])] = Data("\"peer edit\"".utf8)
        try peer.recordWorkspaceEdit(from: old, to: .init(fields: fields), writer: "peer")
        #expect(vault.merge(remoteContainer: try #require(peer.exportContainer())))
        vault.compactWorkspaceOperations()
        #expect(vault.workspaceCompactionEncodes == before + 1)
        #expect(vault.syncedWorkspaces()?.fields == fields)
        let stable = vault.exportContainer()
        vault.compactWorkspaceOperations()
        #expect(vault.exportContainer() == stable)
    }

    @Test func failedCompactionRemainsRetryableAndPolicyChangesStillReencode() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("vault.json")
        let vault = WebCredentialVault(url: url, keySource: FixedVaultKey())
        let fields = Dictionary(uniqueKeysWithValues: (0..<1000).map {
            (WorkspaceSyncProjection.key(["session", "mac/s\($0)", "note"]), Data("\"repeated note\"".utf8))
        })
        try vault.collectWorkspaceOperations(local: .init(fields: fields), writer: "mac")
        vault.updateRemote(name: "desktop") { $0.desktop = true; $0.relayName = "desktop" }
        vault.compactWorkspaceOperations()
        vault.updateRemote(name: "desktop") { $0.workspaceOperationCompression = true }
        let original = try #require(vault.exportContainer())
        // Replace the parent directory by a file: createDirectory must fail.
        let backup = root.appendingPathExtension("backup")
        defer { try? FileManager.default.removeItem(at: backup) }
        try FileManager.default.moveItem(at: root, to: backup)
        try Data().write(to: root)
        vault.compactWorkspaceOperations()
        #expect(vault.exportContainer() == original)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.moveItem(at: backup, to: root)
        vault.compactWorkspaceOperations()
        #expect(try #require(vault.exportContainer()).count < original.count / 3)
        #expect(vault.syncedWorkspaces()?.fields == fields)
    }

    @Test func replicaInventoryIsImmutableCachedAndMatchesWireFingerprints() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        vault.updateRemote(name: "one") { $0.relayName = "one" }
        let first = try vault.replicaInventory(fingerprints: true)
        let wire = try VaultEntryContainer(data: #require(vault.exportContainer()))
        #expect(first.fingerprints == wire.fingerprints)
        let count = vault.replicaInventoryBuilds
        for _ in 0..<30 { #expect(try vault.replicaInventory().keys == first.keys) }
        #expect(vault.replicaInventoryBuilds == count)
        vault.updateRemote(name: "two") { $0.relayName = "two" }
        let next = try vault.replicaInventory(fingerprints: true)
        #expect(next.keys.count == first.keys.count + 1)
        #expect(first.fingerprints == wire.fingerprints)
        #expect(next.fingerprints == (try VaultEntryContainer(data: #require(vault.exportContainer()))).fingerprints)
    }

    @Test func inventoryRetainsContainerValidation() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        let malformed = VaultEntryContainer(version: 1, cipher: "AES-256-GCM", kdf: "HKDF-SHA256",
            entries: [.init(id: "invalid", box: Data(repeating: 0, count: 32).base64EncodedString())])
        #expect(vault.merge(remoteContainer: try malformed.encoded()))
        #expect(throws: (any Error).self) { try vault.replicaInventory() }
    }

    @Test func historyWorkTracksChangedHeadsAndRestartFindsPendingHeads() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256)
        let replica = AgentHistoryReplica(key: key, directory: root, account: "a", remote: HistoryPeerRemote())
        for i in 0..<12 { try await replica.record(identity: "s\(i)", envelope: frame(1)) }
        try await replica.flushPending()
        #expect(await replica.directoryScans == 1)
        #expect(await replica.publishedHeadChecks == 12)
        for _ in 0..<30 { try await replica.flushPending(); _ = try await replica.publishPeerChanges() }
        #expect(await replica.directoryScans == 1)
        #expect(await replica.publishedHeadChecks == 12)
        try await replica.record(identity: "s3", envelope: frame(2))
        try await replica.flushPending()
        #expect(await replica.publishedHeadChecks == 13)
        try await replica.record(identity: "s5", envelope: frame(3))
        let restarted = AgentHistoryReplica(key: key, directory: root, account: "a", remote: HistoryPeerRemote())
        try await restarted.flushPending()
        #expect(try await restarted.cachedLatest(identity: "s5")?.sequence == 3)
        let page = try await restarted.peerChanges(epoch: nil, after: 0)
        #expect(page.items.count == 12)
    }

    @Test func externalAtomicHeadsAreRecoveredByBoundedReconciliation() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let clock = EnergyClock(), key = SymmetricKey(size: .bits256)
        let a = AgentHistoryReplica(key: key, directory: root, account: "a", now: clock.now)
        _ = try await a.publishPeerChanges()
        let writer = AgentHistoryReplica(key: key, directory: root, account: "a")
        try await writer.record(identity: "external", envelope: frame(8))
        clock.advance(61)
        #expect(try await a.peerChanges(epoch: nil, after: 0).items.count == 1)
        #expect(try await a.cachedLatest(identity: "external")?.sequence == 8)
    }

    @Test func missingBodyArrivalOnlyRechecksDependentHead() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256)
        let sourceRoot = root.appendingPathComponent("source")
        let source = AgentHistoryReplica(key: key, directory: sourceRoot, account: "a")
        try await source.record(identity: "s", envelope: frame(9))
        let catalog = try await source.peerChanges(epoch: nil, after: 0)
        let receiver = AgentHistoryReplica(key: key, directory: root.appendingPathComponent("receiver"), account: "a")
        for i in 0..<5 { try await receiver.record(identity: "local\(i)", envelope: frame(1)) }
        for item in catalog.items { try await receiver.importPeerItem(item) }
        _ = try await receiver.publishPeerChanges()
        let checks = await receiver.publishedHeadChecks
        let objects = try FileManager.default.contentsOfDirectory(at: sourceRoot.appendingPathComponent(source.scope), includingPropertiesForKeys: nil)
        for object in objects where object.pathExtension == "chunk" {
            try await receiver.importPeerObject(object.deletingPathExtension().lastPathComponent, blob: Data(contentsOf: object))
        }
        _ = try await receiver.publishPeerChanges()
        #expect(await receiver.publishedHeadChecks == checks + 1)
        #expect(try await receiver.peerChanges(epoch: nil, after: 0).items.count == 6)
    }

    @Test func accountSchedulerCoalescesSessionsAndCancellationKeepsDurableWork() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256)
        let replica = AgentHistoryReplica(key: key, directory: root, account: "a", remote: HistoryPeerRemote())
        for i in 0..<8 {
            try await replica.record(identity: "s\(i)", envelope: frame(1))
            await replica.scheduleFlush(identity: "s\(i)")
        }
        // This checks coalescing/durability, not a wall-clock performance SLA.
        // A heavily loaded executor may start the scheduled task late.
        let deadline = ContinuousClock.now + .seconds(10)
        while await replica.publishedHeadChecks < 8, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await replica.scheduledFlushRounds == 1)
        #expect(await replica.directoryScans == 1)
        #expect(await replica.publishedHeadChecks == 8)
        try await replica.record(identity: "s0", envelope: frame(2))
        await replica.scheduleFlush(identity: "s0")
        await replica.stop()
        let reopened = AgentHistoryReplica(key: key, directory: root, account: "a", remote: HistoryPeerRemote())
        try await reopened.flushPending()
        #expect(try await reopened.cachedLatest(identity: "s0")?.sequence == 2)
    }
}
