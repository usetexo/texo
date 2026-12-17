import CryptoKit
import Foundation

///
///
///
///
public final class SyncEngine: @unchecked Sendable {
    private let vault: WebCredentialVault
    private let client: SyncClient
    private let stateURL: URL
    private let lock = NSLock()
    private var state: State
    private let replicaGate = ReplicaSyncGate()

    ///
    struct State: Codable, Equatable {
        var email: String?
        var token: String?
        var version: Int = 0
        ///
        ///
        var digest: String?
        /// See [`WebCredentialVault.syncSnapshot`].
        var entryCount: Int?
        /// Fingerprints of the last converged encrypted entries; no plaintext or keys.
        var entryDigests: [String: String]?
        /// The exact server version these fingerprints describe. Old state files
        /// fall back to a manifest once rather than guessing their association.
        var entryDigestsVersion: Int?
        var entryHistorySupported: Bool?
        var server: String?
    }

    public enum Failure: Error, Equatable {
        case vaultUnavailable
        case notLoggedIn
        case cannotUnwrap
        case client(SyncClient.Failure)
    }

    public init(
        vault: WebCredentialVault = .shared,
        client: SyncClient,
        stateURL: URL? = nil
    ) {
        self.vault = vault
        self.client = client
        self.stateURL = stateURL
            ?? URL(fileURLWithPath: Paths.root()).appendingPathComponent("sync-account.json")
        state = Self.load(from: self.stateURL)
        if let email = state.email, state.token != nil {
            autoreleasepool {
                try? vault.configureReplica(scope: "\(client.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")))\n\(email)")
            }
        }
    }

    ///
    public private(set) var hasRecovery: Bool?

    public var account: String? {
        lock.lock()
        defer { lock.unlock() }
        return state.token == nil ? nil : state.email
    }


    /// Capture this account's key and authorization together. An old service is
    /// stopped by the coordinator before a sign-out or account change.
    public var historyGeneration: String? {
        guard let token = try? currentToken(), let key = vault.currentKey, let account else { return nil }
        return PeerHistoryService.generation(key: key, server: client.baseURL, token: token, email: account)
    }
    public func peerHistoryService() throws -> PeerHistoryService {
        let token = try currentToken()
        guard let key = vault.currentKey, let account, let journal = vault.replica else { throw Failure.vaultUnavailable }
        return try PeerHistoryService(key: key, root: URL(fileURLWithPath: Paths.root()).appendingPathComponent("agent-history"),
            server: client.baseURL, token: token, email: account, device: MachineIdentity.id(),
            retainsHistory: { [vault] in vault.retainsAgentHistory(identity: $0) },
            retentionStamp: { [vault] in vault.changeStamp }, account: VaultAccountPeerAccess(vault: vault, journal: journal))
    }

    ///
    @discardableResult
    public func register(email: String, password: String) async throws -> RecoveryKey {
        let derived = try SyncAccount.derive(password: password, email: email)
        guard let key = vault.currentKey else { throw Failure.vaultUnavailable }
        let wrapped = try SyncAccount.wrap(vaultKey: key, with: derived.kek)

        let recovery = RecoveryKey.generate()
        let recoveryDerived = SyncAccount.derive(recovery: recovery)
        let recoveryWrapped = try SyncAccount.wrap(vaultKey: key, with: recoveryDerived.kek)

        let account = try await run {
            try await client.register(
                email: SyncAccount.normalizeEmail(email),
                authHash: derived.authHash,
                wrappedKey: wrapped,
                recoveryAuthHash: recoveryDerived.authHash,
                recoveryWrappedKey: recoveryWrapped
            )
        }
        write(State(email: SyncAccount.normalizeEmail(email), token: account.token, version: 0, server: client.baseURL.absoluteString))
        try await push()
        return recovery
    }

    ///
    ///
    public func recover(email: String, recoveryKey: RecoveryKey, newPassword: String) async throws {
        let normalized = SyncAccount.normalizeEmail(email)
        let recoveryDerived = SyncAccount.derive(recovery: recoveryKey)
        let account = try await run {
            try await client.recover(
                email: normalized, recoveryAuthHash: recoveryDerived.authHash
            )
        }
        guard let vaultKey = try? SyncAccount.unwrap(
            account.wrappedKey, with: recoveryDerived.kek
        ) else { throw Failure.cannotUnwrap }

        let fresh = try SyncAccount.derive(password: newPassword, email: normalized)
        let rewrapped = try SyncAccount.wrap(vaultKey: vaultKey, with: fresh.kek)
        try await run {
            try await client.changeKey(
                token: account.token, newAuthHash: fresh.authHash, newWrappedKey: rewrapped
            )
        }

        let signedIn = try await run {
            try await client.login(email: normalized, authHash: fresh.authHash)
        }
        try vault.configureReplica(scope: nil)
        if vault.currentKey != vaultKey {
            guard vault.rekey(to: vaultKey) else { throw Failure.vaultUnavailable }
        }
        write(State(email: normalized, token: signedIn.token, version: 0, server: client.baseURL.absoluteString))
        try await sync()
    }

    ///
    public func addRecovery(password: String) async throws -> RecoveryKey {
        let token = try currentToken()
        guard let email = lock.withLock({ state.email }) else { throw Failure.notLoggedIn }
        let derived = try SyncAccount.derive(password: password, email: email)
        let remote = try await run { try await client.replicaMetadata(token: token) }
        guard let vaultKey = try? SyncAccount.unwrap(remote.wrappedKey, with: derived.kek) else {
            throw Failure.cannotUnwrap
        }

        let recovery = RecoveryKey.generate()
        let recoveryDerived = SyncAccount.derive(recovery: recovery)
        let wrapped = try SyncAccount.wrap(vaultKey: vaultKey, with: recoveryDerived.kek)
        try await run {
            try await client.setRecovery(
                token: token,
                recoveryAuthHash: recoveryDerived.authHash,
                recoveryWrappedKey: wrapped
            )
        }
        hasRecovery = true
        return recovery
    }

    ///
    public func login(email: String, password: String) async throws {
        let derived = try SyncAccount.derive(password: password, email: email)
        let normalized = SyncAccount.normalizeEmail(email)
        let account = try await run {
            try await client.login(email: normalized, authHash: derived.authHash)
        }
        guard let accountKey = try? SyncAccount.unwrap(account.wrappedKey, with: derived.kek) else {
            throw Failure.cannotUnwrap
        }

        try vault.configureReplica(scope: nil)
        if vault.currentKey != accountKey {
            guard vault.rekey(to: accountKey) else { throw Failure.vaultUnavailable }
        }
        write(State(email: normalized, token: account.token, version: 0, server: client.baseURL.absoluteString))
        try await sync()
    }

    ///
    public func logout() async {
        let token = lock.withLock { state.token }
        if let token { try? await client.logout(token: token) }
        write(State())
    }


    /// Every producer writes its encrypted event to the local outbox first. Reads
    /// advance a durable cursor only after the received records have reached disk.
    public func sync() async throws { try await syncCheckpoint(force:false) }
    /// Explicit first activation is used after every supported client is upgraded.
    public func checkpointNow(forgetRetiredKeys: Set<String> = []) async throws {
        try await syncCheckpoint(force:true, forgetRetired:forgetRetiredKeys)
    }
    private func syncCheckpoint(force: Bool, forgetRetired: Set<String> = []) async throws {
        await replicaGate.acquire()
        do {
            for attempt in 0..<4 {
                do { try await syncReplica(force:force,forgetRetired:forgetRetired); break }
                catch Failure.client(.server(status:412,message:_)) where attempt < 3 { continue }
                catch SyncClient.Failure.server(status:412,message:_) where attempt < 3 { continue }
            }
            await replicaGate.release()
        } catch { await replicaGate.release(); throw error }
    }
    private func syncReplica(force: Bool = false, forgetRetired: Set<String> = []) async throws {
        let token = try currentToken()
        guard let email = account else { throw Failure.notLoggedIn }
        let scope = "\(client.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")))\n\(email)"
        try autoreleasepool { try vault.configureReplica(scope: scope) }
        guard let journal = vault.replica else { throw Failure.vaultUnavailable }
        func active() throws {
            guard vault.replica === journal, try currentToken() == token else { throw Failure.notLoggedIn }
        }
        func receive(_ page: ReplicaPage, committingCursor: Int64? = nil) throws {
            try autoreleasepool {
                try active()
                try vault.receiveReplicaPage(page.records, expected: journal, committingCursor: committingCursor)
                hasRecovery = page.has_recovery
            }
        }
        let status = try await run { try await client.replicaStatus(token:token) }
        let epoch = status.epoch ?? 1
        if journal.epoch != epoch {
            var records: [ReplicaRecord] = [], after: Int64 = 0, upper: Int64?
            repeat {
                let page = try await run { try await client.replicaPage(token:token,after:after,upper:upper,epoch:epoch) }
                guard page.cursor >= after, page.upper >= page.cursor, !page.has_more || page.cursor > after else { throw Failure.client(.malformedResponse) }
                records.append(contentsOf:page.records); after=page.cursor; upper=page.upper
                if !page.has_more { break }
            } while true
            try autoreleasepool {
                try active()
                try vault.replaceReplicaSnapshot(records,epoch:epoch,cursor:after,expected:journal)
            }
        }
        if !journal.initialized {
            let fingerprints = try autoreleasepool { try vault.replicaInventory(fingerprints: true).fingerprints! }
            if !fingerprints.isEmpty {
                // Existing installations upgrade by fingerprints. Matching ciphertext
                // establishes causal heads without downloading or re-uploading it.
                let delta = try await run { try await client.replicaReconcile(token: token, fingerprints: fingerprints, epoch:epoch) }
                try autoreleasepool {
                    try active()
                    try journal.matched(fingerprints, except: Set(delta.changed + delta.missing))
                }
                for keys in delta.changed.chunked(200) {
                    try receive(await run { try await client.replicaKeys(token: token, keys: keys, epoch:epoch) })
                }
                try autoreleasepool { try journal.commit(cursor: delta.cursor) }
            }
        }
        // Repair missing local records by key, without resetting the cursor or
        // pretending a missing cache file was an intentional deletion.
        let local = try autoreleasepool { try vault.replicaInventory() }
        let missing = journal.expectedKeys.subtracting(local.keys).sorted()
        for keys in missing.chunked(200) {
            try receive(await run { try await client.replicaKeys(token: token, keys: keys, epoch:epoch) })
        }
        var upper: Int64?
        repeat {
            let after = journal.cursor
            let page = try await run { try await client.replicaPage(token: token, after: after, upper: upper, epoch:epoch) }
            guard page.cursor >= after, page.upper >= page.cursor,
                  !page.has_more || page.cursor > after else { throw Failure.client(.malformedResponse) }
            upper = page.upper
            try receive(page, committingCursor: page.cursor)
            if !page.has_more { break }
        } while true
        autoreleasepool {
            vault.migrateReplicaSnapshots()
            vault.compactWorkspaceOperations()
        }
        // A batch is topologically ordered. New writes made while this request is
        // in flight stay in the outbox; only the returned immutable IDs are removed.
        var didUpload=false
        func upload() async throws {
          while !journal.pending.isEmpty {
            try active()
            var batch: [ReplicaMutation] = []; var bytes = 0
            for event in journal.pending.prefix(200) {
                if !batch.isEmpty && bytes + event.box.utf8.count > 4 * 1024 * 1024 { break }
                batch.append(event); bytes += event.box.utf8.count
            }
            if batch.isEmpty {break}
            let acked = try await run { try await client.replicaPush(token: token, mutations: batch, epoch:epoch) }
            try active(); try journal.acknowledge(acked); didUpload=true
          }
        }
        try await upload()
        try active()
        // Pull ACKed writes and concurrent changes before proving the whole
        // frontier. ACK cursors never skip records from other devices.
        if didUpload {
        upper = nil
        repeat {
            let after=journal.cursor
            let page=try await run { try await client.replicaPage(token:token,after:after,upper:upper,epoch:epoch) }
            guard page.cursor >= after, page.upper >= page.cursor, !page.has_more || page.cursor > after else { throw Failure.client(.malformedResponse) }
            upper=page.upper; try receive(page,committingCursor:page.cursor)
            if !page.has_more { break }
        } while true
        }
        if status.checkpoints == true, (force || epoch > 1), let keep=try vault.replicaCheckpointKeep(forgetRetired:forgetRetired) {
            let snapshot=journal.snapshot
            let removable=snapshot.heads.count-keep.count
            if snapshot.pending.isEmpty && (force || removable >= 128 || (status.events ?? 0) > (status.keys ?? 0)*2+2048) {
                do {
                    try await run { try await client.replicaCheckpoint(token:token,epoch:epoch,cursor:snapshot.cursor,heads:snapshot.heads,keep:keep) }
                } catch Failure.client(.conflict) { return } // another writer won; retry next sync
                // A successful or response-lost epoch change uses the same full
                // snapshot rebase, including edits made while the request ran.
                try await syncReplica()
            }
        }
    }
    private func push() async throws { try await sync() }


    /// Register the local host and prepare per-device keys for the desktop transport.
    @discardableResult
    public func prepareRelay(name: String) async throws -> Bool {
        let token = try currentToken()
        guard let vaultKey = vault.currentKey else { throw Failure.vaultUnavailable }
        let server = client.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = RelayConfiguration.channelKey(vaultKey: vaultKey, name: name).base64EncodedString()
        let generation = Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString()
        let root = stateURL.deletingLastPathComponent().path
        let existing = RelayConfiguration.host(root: root)
        let host: RelayConfiguration.Host
        if let existing, existing.server == server, existing.name == name,
           existing.key == key, existing.generation == generation {
            host = existing
        } else {
            let scoped = try await run { try await client.enrollRelay(token: token, name: name) }
            host = .init(server: server, name: name, token: scoped, key: key, generation: generation)
        }
        var names = Set(vault.syncedRemotes().compactMap(\.relayName))
        names.insert(name)
        let keys = Dictionary(uniqueKeysWithValues: names.map {
            ($0, RelayConfiguration.channelKey(vaultKey: vaultKey, name: $0).base64EncodedString())
        })
        return try RelayConfiguration.write(host: host, access: .init(server: server, token: token, keys: keys), root: root)
    }

    @discardableResult public func prepareNetwork(name: String) async throws -> Bool {
        let token = try currentToken()
        let generation = Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString()
        let server = client.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let root = stateURL.deletingLastPathComponent().path
        if let existing = NetworkConfiguration.load(root: root), existing.server == server, existing.name == name, existing.generation == generation, NetworkConfiguration.status(root: root).phase != "NeedsLogin" { return false }
        let enrolled = try await run { try await client.enrollNetwork(token: token, name: name) }
        return try NetworkConfiguration.write(.init(server: server, token: enrolled.token, name: name, device: enrolled.device, hostname: enrolled.hostname, generation: generation), root: root)
    }

    public func stopRelay() async {
        let root = stateURL.deletingLastPathComponent().path
        let host = RelayConfiguration.host(root: root)
        RelayConfiguration.clear(root: root)
        if let host { try? await client.logout(token: host.token) }
    }

    public func subscriptionAutomation(for email: String, changing previous: SyncClient.AutomationDecision?) async throws -> SyncClient.AutomationDecision {
        let (token, issuer): (String, String?) = try lock.withLock {
            guard state.email == email, let token = state.token else { throw Failure.notLoggedIn }
            return (token, state.server)
        }
        let normalized = client.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let issuer {
            guard issuer.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == normalized else { throw Failure.notLoggedIn }
        } else {
            let relay = RelayConfiguration.host(root: stateURL.deletingLastPathComponent().path)
            let generation = Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString()
            guard relay?.server == normalized, relay?.generation == generation else { throw Failure.notLoggedIn }
        }
        let decision = try await client.subscriptionAutomation(token: token, changing: previous)
        guard lock.withLock({ state.token == token && state.email == email }) else { throw Failure.notLoggedIn }
        return decision
    }

    private func currentToken() throws -> String {
        guard let token = lock.withLock({ state.token }) else { throw Failure.notLoggedIn }
        return token
    }

    private func run<T>(_ body: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        do {
            return try await body()
        } catch let error as SyncClient.Failure {
            throw Failure.client(error)
        }
    }

    private func write(_ new: State) {
        lock.withLock { state = new }
        persistState()
        let scope = new.token == nil ? nil : new.email.map { "\(client.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")))\n\($0)" }
        try? vault.configureReplica(scope: scope)
    }

    private func persistState() {
        let snapshot = lock.withLock { state }
        do {
            try FileManager.default.createDirectory(
                at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(snapshot)
            let tmp = stateURL.appendingPathExtension(
                "\(ProcessInfo.processInfo.processIdentifier).tmp"
            )
            try? FileManager.default.removeItem(at: tmp)
            guard FileManager.default.createFile(
                atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]
            ) else { return }
            if FileManager.default.fileExists(atPath: stateURL.path) {
                _ = try FileManager.default.replaceItemAt(stateURL, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: stateURL)
            }
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: stateURL.path
            )
        } catch {
            NSLog("保存同步账号状态失败：\(error)")
        }
    }

    private static func load(from url: URL) -> State {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(State.self, from: data)
        else { return State() }
        return state
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

private extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
