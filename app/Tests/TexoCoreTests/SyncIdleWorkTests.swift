import CryptoKit
import Foundation
import Testing
@testable import TexoCore

struct SyncIdleWorkTests {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("sync-idle-\(UUID())") }
    private func entry<T: Encodable>(_ value: T, canonical: String, key: SymmetricKey) throws -> VaultEntryContainer.Entry {
        let keys = DerivedKeys(master: key), id = keys.id(canonical: canonical)
        let box = try #require(keys.seal(JSONEncoder().encode(value), id: id))
        return .init(id: id, box: box.base64EncodedString())
    }
    @Test func acknowledgedLocalEventsAreQuietAndNewOutboxWorkRemainsVisible() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        #expect(vault.hasPendingReplicaChanges) // not configured yet
        try vault.configureReplica(scope: "local-events")
        let journal = try #require(vault.replica)
        #expect(!vault.hasPendingReplicaChanges)
        vault.updateRemote(name: "first") { $0.displayName = "First" }
        #expect(vault.hasPendingReplicaChanges)
        let sent = journal.pending.map(\.id)
        try journal.acknowledge(sent)
        #expect(!vault.hasPendingReplicaChanges)
        vault.updateRemote(name: "second") { $0.displayName = "Second" }
        try journal.acknowledge(sent)
        #expect(vault.hasPendingReplicaChanges) // acknowledging an old batch cannot hide a new write
    }

    @Test func idleMigrationSkipsWorkAndLateLegacyDataStillMigrates() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey(), vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: key)
        for _ in 0..<30 { vault.migrateReplicaSnapshots() }
        #expect(vault.legacyMigrationChecks == 0 && vault.sidebarMaterializations == 0)
        let field = WorkspaceSyncProjection.key(["workspace", "w", "name"])
        var legacy = WorkspaceSyncRecord()
        legacy.fields[field] = .init(value: Data("\"legacy\"".utf8), time: 100, writer: "old")
        let old = try entry(legacy, canonical: WorkspaceSyncRecord.canonical, key: #require(key.vaultKey()))
        let container = VaultEntryContainer(version: 1, cipher: "AES-256-GCM", kdf: "HKDF-SHA256", entries: [old])
        #expect(vault.merge(remoteContainer: try container.encoded()))
        vault.migrateReplicaSnapshots()
        #expect(vault.legacyMigrationChecks == 1)
        #expect(vault.syncedWorkspaces()?.fields[field] == Data("\"legacy\"".utf8))
        for _ in 0..<30 { vault.migrateReplicaSnapshots() }
        #expect(vault.legacyMigrationChecks == 1)
        let restored = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: key)
        restored.migrateReplicaSnapshots()
        #expect(restored.legacyMigrationChecks == 0)
        #expect(restored.syncedWorkspaces()?.fields[field] == Data("\"legacy\"".utf8))
    }
    @Test func receivedPageHasTwoDurabilityBarriersAndEmptyPageHasNoWrite() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey(), vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: key)
        try vault.configureReplica(scope: "test")
        let journal = try #require(vault.replica)
        let peer = WebCredentialVault(url: root.appendingPathComponent("peer.json"), keySource: key)
        peer.updateRemote(name: "peer") { $0.displayName = "arrived" }
        let peerData = try #require(peer.exportContainer())
        let peerContainer = try VaultEntryContainer(data: peerData)
        let incoming = try #require(peerContainer.entries.first)
        let mutation = ReplicaMutation(key: incoming.id, box: incoming.box, parents: [])
        let record = ReplicaRecord(id: incoming.id, heads: [.init(id: mutation.id, box: incoming.box, retired: false)])
        let writes = journal.stateWrites, materializations = vault.sidebarMaterializations
        let beforeStamp = vault.changeStamp
        try vault.receiveReplicaPage([record], expected: journal, committingCursor: 19)
        #expect(vault.changeStamp.changes(since: beforeStamp) == .remotes)
        let receivedStamp = vault.changeStamp
        #expect(journal.stateWrites == writes + 2)
        #expect(journal.cursor == 19 && journal.staged.isEmpty)
        #expect(vault.sidebarMaterializations == materializations)
        #expect(vault.syncedRemotes().first?.displayName == "arrived")
        for _ in 0..<30 { try vault.receiveReplicaPage([], expected: journal, committingCursor: 19) }
        #expect(journal.stateWrites == writes + 2)
        #expect(vault.changeStamp.changes(since: receivedStamp).isEmpty)
        let restored = try VaultReplicaJournal(url: journal.url)
        #expect(restored.cursor == 19 && restored.staged.isEmpty)
    }
    @Test func lateLegacySidebarAndFailedMigrationSaveRemainRecoverable() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey(), url = root.appendingPathComponent("vault.json")
        let vault = WebCredentialVault(url: url, keySource: key)
        vault.migrateReplicaSnapshots()
        let tree = SidebarRecord(machine: "old", machineName: "Old", workspace: "w", workspaceName: "Recovered",
            current: true, nodes: [], updatedAt: 100)
        let legacy = try entry(tree, canonical: tree.canonical, key: #require(key.vaultKey()))
        let container = VaultEntryContainer(version: 1, cipher: "AES-256-GCM", kdf: "HKDF-SHA256", entries: [legacy])
        #expect(vault.merge(remoteContainer: try container.encoded()))
        let failure=try SQLiteWriteFailure(root)
        vault.migrateReplicaSnapshots()
        #expect(vault.legacyMigrationChecks == 1)
        try failure.restore()
        vault.migrateReplicaSnapshots()
        #expect(vault.legacyMigrationChecks == 1, "retry the pending write without re-running migration")
        let restored = WebCredentialVault(url: url, keySource: key)
        #expect(restored.syncedSidebars(excluding: "local").first?.workspaceName == "Recovered")
        restored.migrateReplicaSnapshots()
        #expect(restored.legacyMigrationChecks == 0)
    }
    @Test func batchRollsBackOnBodyOrWriteFailureAndNoOpDoesNotWrite() throws {
        enum Broken: Error { case expected }
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = try VaultReplicaJournal(url: root.appendingPathComponent("queue.json"))
        try journal.commit(cursor: 7)
        let initial = try Data(contentsOf: SQLiteCollections.databaseURL(for:journal.url)), writes = journal.stateWrites
        #expect(throws: Broken.self) {
            try journal.batch { try journal.commit(cursor: 8); throw Broken.expected }
        }
        #expect(journal.cursor == 7 && journal.stateWrites == writes)
        #expect(try Data(contentsOf: SQLiteCollections.databaseURL(for:journal.url)) == initial)
        for _ in 0..<30 { try journal.batch { try journal.commit(cursor: 7) } }
        #expect(journal.stateWrites == writes)
        let failure=try SQLiteWriteFailure(root)
        #expect(throws: (any Error).self) { try journal.batch { try journal.commit(cursor: 9) } }
        #expect(journal.cursor == 7 && journal.stateWrites == writes)
        try failure.restore()
        try journal.batch { try journal.commit(cursor: 9) }
        #expect(try VaultReplicaJournal(url: journal.url).cursor == 9)
    }
    @Test func failedMaterializationNeverAdvancesCursorOrDropsRecoveryData() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let journal = try VaultReplicaJournal(url: root.appendingPathComponent("queue.json"))
        try journal.commit(cursor: 2)
        try journal.received(.init(id: "key", heads: [.init(id: "head", box: "box", retired: false)]),
            values: ["key": "box"], semantic: ["key": "hash"], remoteSemantic: ["hash"], retirement: { _ in "" })
        let failure=try SQLiteWriteFailure(root)
        #expect(throws: (any Error).self) { try journal.materialized(cursor: 3) }
        #expect(journal.cursor == 2 && journal.staged == ["key": "box"])
        try failure.restore()
        let restarted = try VaultReplicaJournal(url: journal.url)
        #expect(restarted.cursor == 2 && restarted.staged == ["key": "box"])
        try restarted.materialized(cursor: 3)
        #expect(try VaultReplicaJournal(url: journal.url).cursor == 3)
    }
}

private final class NetworkObservations: @unchecked Sendable {
    let lock = NSLock()
    var time = Date(timeIntervalSince1970: 1_800_000_000)
    var values: [NetworkConfiguration.Status] = []
    func now() -> Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time.addTimeInterval(seconds) } }
    func append(_ value: NetworkConfiguration.Status) { lock.withLock { values.append(value) } }
    func snapshot() -> [NetworkConfiguration.Status] { lock.withLock { values } }
}

struct NetworkStatusMonitorTests {
    private func wait(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<100 { if condition() { return true }; try await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }
    @Test func directoryEventsTrackAtomicReplacementExpiryAndRecreationWithoutHeartbeatRepaints() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("network-monitor-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let observations = NetworkObservations()
        let monitor = NetworkStatusMonitor(root: root, now: { observations.now() }, changed: { observations.append($0) })
        monitor.start(); defer { monitor.stop() }
        #expect(try await wait { observations.snapshot().last?.phase == "SignedOut" })
        let device = String(repeating: "a", count: 32)
        try NetworkConfiguration.write(.init(server: "https://example.test", token: "test", name: "mac", device: device,
            hostname: "texo-\(device)", generation: "g"), root: root.path)
        #expect(try await wait { observations.snapshot().last?.phase == "Connecting" })
        let directory = root.appendingPathComponent("network"), status = directory.appendingPathComponent("status.json")
        func heartbeat(_ phase: String = "Connected") throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["phase": phase, "message": phase, "addresses": [],
                "device": device, "generation": "g", "updated_at": Int(observations.now().timeIntervalSince1970)]).write(to: status, options: .atomic)
        }
        try heartbeat()
        #expect(try await wait { observations.snapshot().last?.phase == "Connected" })
        let count = observations.snapshot().count
        observations.advance(3); try heartbeat()
        try await Task.sleep(for: .milliseconds(250))
        #expect(observations.snapshot().count == count)
        observations.advance(46); monitor.refresh()
        #expect(try await wait { observations.snapshot().last?.phase == "Connecting" })
        try FileManager.default.removeItem(at: directory)
        try heartbeat("NeedsPermission")
        #expect(try await wait { observations.snapshot().last?.phase == "NeedsPermission" })
        NetworkConfiguration.clear(root: root.path)
        #expect(try await wait { observations.snapshot().last?.phase == "SignedOut" })
        monitor.stop()
        let stopped = observations.snapshot().count
        monitor.refresh(); try await Task.sleep(for: .milliseconds(150))
        #expect(observations.snapshot().count == stopped)
    }
}
