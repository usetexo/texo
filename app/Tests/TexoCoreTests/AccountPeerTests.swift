import CryptoKit
import Foundation
import Network
import Testing
@testable import TexoCore

private actor AccountTestWire: HistoryPeerWire {
    let provider: HistoryPeerProviderSession
    var reply: Data?
    init(_ provider: HistoryPeerProviderSession) { self.provider = provider }
    func read() async throws -> Data {
        if let reply { self.reply = nil; return reply }
        return try await provider.hello()
    }
    func write(_ data: Data) async throws { reply = try await provider.receive(data) }
    func close() {}
}

@Suite("账号数据对等复制") struct AccountPeerTests {
    private func client(_ access: (any AccountPeerAccess)?, root: URL, key: SymmetricKey) async throws -> HistoryPeerConsumer {
        let crypto = HistoryPeerCrypto(vaultKey: key, account: "isolated-account")
        let name = crypto.name(device: "provider")
        let replica = AgentHistoryReplica(key: key, directory: root.appendingPathComponent("history"), account: "isolated-account")
        let provider = HistoryPeerProviderSession(replica: replica, crypto: crypto, name: name, account: access)
        let consumer = HistoryPeerConsumer(wire: AccountTestWire(provider), crypto: crypto, name: name)
        try await consumer.handshake()
        return consumer
    }
    private func node(_ dir: URL, key: FixedVaultKey, clock: Double = 100) throws -> (WebCredentialVault, VaultAccountPeerAccess) {
        let vault = WebCredentialVault(url: dir.appendingPathComponent("vault.json"), keySource: key, clock: {clock})
        try vault.configureReplica(scope: "isolated-account")
        return (vault, VaultAccountPeerAccess(vault: vault, journal: try #require(vault.replica)))
    }
    @Test func disconnectedCloudBidirectionalAndThirdNodeRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at: root)}
        let key = FixedVaultKey()
        let (a, aa) = try node(root.appendingPathComponent("a"), key: key)
        let (b, bb) = try node(root.appendingPathComponent("b"), key: key, clock: 200)
        a.updateRemote(name: "alpha") {$0.displayName = "来自 A"}
        b.updateRemote(name: "beta") {$0.displayName = "来自 B"}
        let consumer = try await client(bb, root: root, key: key.vaultKey()!)
        try await consumer.exchangeAccount(aa)
        #expect(Set(a.syncedRemotes().map(\.name)) == ["alpha", "beta"])
        #expect(Set(b.syncedRemotes().map(\.name)) == ["alpha", "beta"])
        #expect(a.replica!.cursor == 0 && b.replica!.cursor == 0)
        #expect(!a.replica!.pending.isEmpty && !b.replica!.pending.isEmpty)
        let before = try await aa.peerValues()
        try await consumer.exchangeAccount(aa)
        #expect(try await aa.peerValues() == before)
        // A is no longer a provider; B supplies A's data to a fresh third node.
        let (c, cc) = try node(root.appendingPathComponent("c"), key: key)
        try await consumer.exchangeAccount(cc)
        #expect(Set(c.syncedRemotes().map(\.name)) == ["alpha", "beta"])
        let (reopened, _) = try node(root.appendingPathComponent("c"), key: key)
        #expect(reopened.syncedRemotes() == c.syncedRemotes())
    }
    @Test func concurrentWorkspaceDomainsConvergeAndLateOldOperationsCannotUndoWinner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at: root)}
        let key = FixedVaultKey(); let crypto = DerivedKeys(master: key.vaultKey()!)
        let (a, aa) = try node(root.appendingPathComponent("a"), key: key)
        let (b, bb) = try node(root.appendingPathComponent("b"), key: key)
        let old = WorkspaceOperation(id: "old", actor: "a", counter: 1, changes: [.init(["session", "host/s", "workspace"], Data("\"old\"".utf8))])
        let moved = WorkspaceOperation(id: "move", actor: "a", counter: 8, changes: [.init(["session", "host/s", "workspace"], Data("\"new\"".utf8))])
        let renamed = WorkspaceOperation(id: "name", actor: "b", counter: 7, changes: [.init(["session", "host/s", "name"], Data("\"renamed\"".utf8))])
        // Keep #require in a closure body: Swift 6.2 module emission warns on it in a local function.
        let put = { (op: WorkspaceOperation, access: VaultAccountPeerAccess) async throws in
            let id = crypto.id(canonical: op.canonical)
            let box = try #require(crypto.seal(try WorkspaceSyncProjection.encoder.encode(op), id: id))
            try await access.mergePeerValue(key: id, box: box.base64EncodedString())
        }
        try await put(moved, aa); try await put(renamed, bb)
        let consumer = try await client(bb, root: root, key: key.vaultKey()!)
        try await consumer.exchangeAccount(aa)
        #expect(a.syncedWorkspaces() == b.syncedWorkspaces())
        try await put(old, aa)
        try await consumer.exchangeAccount(aa)
        let projection = a.syncedWorkspaces()
        #expect(projection == WorkspaceOperations.projection([moved, renamed]))
    }
    @Test func retirementSurvivesRestartAndStaleProvider() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at: root)}
        let key = FixedVaultKey()
        let (a, aa) = try node(root.appendingPathComponent("a"), key: key)
        a.updateRemote(name: "host") {$0.displayName = "old"}
        let old = try #require(try await aa.peerValues().first)
        try await aa.mergePeerValue(key: old.key, box: nil)
        let (b, bb) = try node(root.appendingPathComponent("b"), key: key)
        try await bb.mergePeerValue(key: old.key, box: old.value)
        let consumer = try await client(aa, root: root, key: key.vaultKey()!)
        try await consumer.exchangeAccount(bb)
        #expect(a.syncedRemotes().isEmpty && b.syncedRemotes().isEmpty)
        let (reopened, access) = try node(root.appendingPathComponent("b"), key: key)
        try await access.mergePeerValue(key: old.key, box: old.value)
        #expect(reopened.syncedRemotes().isEmpty)
        #expect(reopened.replica!.pending.contains {$0.key == old.key && $0.retired})
        #expect(reopened.replica!.cursor == 0)
    }
    @Test func largeEntryChunksCommitOnlyWhenCompleteAndRejectCorruption() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at: root)}
        let key = FixedVaultKey(); let crypto = DerivedKeys(master: key.vaultKey()!)
        let (_, aa) = try node(root.appendingPathComponent("a"), key: key)
        let (_, bb) = try node(root.appendingPathComponent("b"), key: key)
        let id = crypto.id(canonical: "future-entry")
        let box = try #require(crypto.seal(Data(("{\"kind\":\"future-entry\",\"text\":\"" + String(repeating: "大", count: 100_000) + "\"}").utf8), id: id)).base64EncodedString()
        let header = try AccountPeerSession.header(id, box)
        let session = AccountPeerSession(bb)
        let prefix = Data(box.utf8).prefix(AccountPeerSession.chunkSize)
        #expect(try await session.respond(.init(op: "write", entry: header, data: prefix.base64EncodedString())).accepted == false)
        #expect(try await bb.peerValues().isEmpty)
        await #expect(throws: (any Error).self) { try await session.respond(.init(op: "write", offset: 1, entry: header, data: prefix.base64EncodedString())) }
        try await aa.mergePeerValue(key: id, box: box)
        let consumer = try await client(bb, root: root, key: key.vaultKey()!)
        try await consumer.exchangeAccount(aa)
        #expect(try await bb.peerValues()[id]! == box)
        let prior = try await bb.peerValues()
        await #expect(throws: (any Error).self) { try await bb.mergePeerValue(key: id, box: Data(repeating: 0, count: 40).base64EncodedString()) }
        #expect(try await bb.peerValues() == prior)
    }
    @Test func oldPeerKeepsHistoryAndDoesNotReceiveUnknownRPC() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at: root)}
        let key = FixedVaultKey(); let (_, aa) = try node(root, key: key)
        let consumer = try await client(nil, root: root, key: key.vaultKey()!)
        #expect(await consumer.supportsAccount == false)
        try await consumer.exchangeAccount(aa)
        #expect(try await consumer.request(op: "changes").page != nil)
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TEXO_ACCOUNT_PEER_INTEROP"] != nil))
    func swiftKotlinAccountTCP() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEXO_ACCOUNT_PEER_INTEROP"]!)
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("port").path) { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        let port = UInt16(try String(contentsOf: root.appendingPathComponent("port"), encoding: .utf8))!
        let key = FixedVaultKey(SymmetricKey(data: Data(repeating: 42, count: 32)))
        let (vault, access) = try node(root.appendingPathComponent("swift"), key: key)
        vault.updateRemote(name: "swift") {$0.displayName = "Swift TCP"}
        let crypto = HistoryPeerCrypto(vaultKey: key.vaultKey()!, account: "isolated-account")
        let wire = HistoryPeerTCP(NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp))
        do {
            try await historyPeerDeadline(5, wire: wire) {try await wire.start()}
            let consumer = HistoryPeerConsumer(wire: wire, crypto: crypto, name: crypto.name(device: "provider"))
            try await consumer.handshake()
            try await consumer.exchangeAccount(access)
            #expect(Set(vault.syncedRemotes().map(\.name)) == ["kotlin", "swift"])
            let stable = try await access.peerValues()
            try await consumer.exchangeAccount(access)
            #expect(try await access.peerValues() == stable)
            try Data().write(to: root.appendingPathComponent("done"))
        } catch {await wire.close();throw error}
        await wire.close()
    }

    @Test func concurrentCredentialsKeepHistoryAndCiphertextConverges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at: root)}
        let key = FixedVaultKey()
        let (a, aa) = try node(root.appendingPathComponent("a"), key: key, clock: 100)
        let (b, bb) = try node(root.appendingPathComponent("b"), key: key, clock: 200)
        let site = WebCredentialKey(profile: nil, scheme: "https", host: "fixture.test", port: 443, realm: "isolated")
        a.save(.init(user: "test", password: "earlier"), for: site)
        b.save(.init(user: "test", password: "later"), for: site)
        let connection = try await client(bb, root: root, key: key.vaultKey()!)
        for _ in 0..<3 {try await connection.exchangeAccount(aa)}
        #expect(a.credential(for: site)?.password == "later")
        #expect(b.credential(for: site) == a.credential(for: site))
        #expect(a.history(for: site).contains(.init(user: "test", password: "earlier")))
        #expect(a.history(for: site) == b.history(for: site))
        #expect(try await aa.peerValues() == bb.peerValues())
        let pending = a.replica!.pending
        try await connection.exchangeAccount(aa)
        #expect(a.replica!.pending == pending)
    }

    @Test func peerEditsSurviveCloudCheckpointRejoin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at: root)}
        let key = FixedVaultKey()
        let (a, aa) = try node(root.appendingPathComponent("a"), key: key, clock: 200)
        let (b, bb) = try node(root.appendingPathComponent("b"), key: key, clock: 100)
        b.updateRemote(name: "host") {$0.displayName = "cloud baseline"}
        let baseline = try VaultEntryContainer(data: #require(b.exportContainer())).entries.map {entry in
            let mutation = ReplicaMutation(key: entry.id, box: entry.box, parents: [])
            return ReplicaRecord(id: entry.id, heads: [.init(id: mutation.id, box: entry.box, retired: false)])
        }
        a.updateRemote(name: "host") {$0.displayName = "peer edit"}
        try await client(bb, root: root, key: key.vaultKey()!).exchangeAccount(aa)
        let journal = try #require(b.replica)
        try b.replaceReplicaSnapshot(baseline, epoch: 2, cursor: 30, expected: journal)
        #expect(b.syncedRemotes().first?.displayName == "peer edit")
        #expect(journal.epoch == 2 && journal.cursor == 30 && !journal.pending.isEmpty)
        let id = try #require(baseline.first?.id)
        try await bb.mergePeerValue(key: id, box: nil)
        try b.replaceReplicaSnapshot(baseline, epoch: 3, cursor: 40, expected: journal)
        #expect(b.syncedRemotes().isEmpty)
        #expect(journal.pending.contains {$0.key == id && $0.retired})
    }

    @Test func signOutInvalidatesOldProviderAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at: root)}
        let (vault, access) = try node(root, key: FixedVaultKey())
        try vault.configureReplica(scope: nil)
        await #expect(throws: (any Error).self) {try await access.peerValues()}
    }
}
