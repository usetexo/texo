import CryptoKit
import Foundation
import Security

///
///
///
///
///
///
///
public enum WebVault {
    public static let version = 1
    static let hkdfSalt = "coai-context/web-vault/v1"
}


///
public struct WebCredentialKey: Hashable, Sendable {
    public var profile: String
    public var scheme: String
    public var host: String
    public var port: Int
    ///
    public var realm: String

    public init(profile: String?, scheme: String, host: String, port: Int, realm: String?) {
        self.profile = profile ?? WebProfile.defaultToken
        self.scheme = scheme.lowercased()
        self.host = host.lowercased()
        self.port = port
        self.realm = realm ?? ""
    }

    ///
    var canonical: String {
        "\(profile)\n\(scheme)\n\(host)\n\(port)\n\(realm)"
    }
}


///
public struct WebFormSite: Hashable, Sendable {
    public var profile: String
    public var scheme: String
    public var host: String
    public var port: Int

    public init(profile: String?, scheme: String, host: String, port: Int?) {
        self.profile = profile ?? WebProfile.defaultToken
        let scheme = scheme.lowercased()
        self.scheme = scheme
        self.host = host.lowercased()
        self.port = port ?? (scheme == "http" ? 80 : 443)
    }
}

///
///
///
public struct WebFormKey: Hashable, Sendable {
    public var site: WebFormSite
    public var user: String

    public init(site: WebFormSite, user: String) {
        self.site = site
        self.user = user
    }

    public var host: String { site.host }
    public var scheme: String { site.scheme }
    public var port: Int { site.port }
    public var profile: String { site.profile }

    ///
    var canonical: String {
        "form-record\n\(site.profile)\n\(site.scheme)\n\(site.host)\n\(site.port)\n\(user)"
    }
}

public struct WebCredential: Equatable, Sendable {
    public var user: String
    public var password: String

    public init(user: String, password: String) {
        self.user = user
        self.password = password
    }
}


///
public protocol WebVaultKeySource: Sendable {
    ///
    func vaultKey() -> SymmetricKey?

    ///
    func replace(with key: SymmetricKey) -> Bool
}

public extension WebVaultKeySource {
    func replace(with _: SymmetricKey) -> Bool { false }
}

///
///
///
///
///
public struct FileVaultKey: WebVaultKeySource {
    private let url: URL
    private let container: URL
    private let legacy: any LegacyVaultKey

    public init(root: String = Paths.root(),allowLegacyMigration:Bool=true) {
        self.init(root: root, legacy: allowLegacyMigration ? KeychainVaultKey(root: root) : NoBrowserLegacyKey())
    }

    init(root: String, legacy: any LegacyVaultKey) {
        url = URL(fileURLWithPath: root).appendingPathComponent("web-vault.key")
        container = URL(fileURLWithPath: root).appendingPathComponent("web-credentials.json")
        self.legacy = legacy
    }

    public func vaultKey() -> SymmetricKey? {
        if let existing = read() { return existing }

        if let old = legacy.existingKey() {
            if case .created = create(old) { legacy.discard() }
            return old
        }

        guard !FileManager.default.fileExists(atPath: container.path),
              !FileManager.default.fileExists(atPath: SQLiteCollections.databaseURL(for:container).path),
              !FileManager.default.fileExists(atPath: SQLiteCollections.databaseURL(for:container).appendingPathExtension("migrated").path) else {
            NSLog("拿不到保险库主密钥，而 \(container.lastPathComponent) 还在：这次只在内存里，不动老文件")
            return nil
        }

        let fresh = SymmetricKey(size: .bits256)
        switch create(fresh) {
        case .created: return fresh
        case .taken: return read()
        case .failed: return nil
        }
    }

    private func read() -> SymmetricKey? {
        guard let data = try? Data(contentsOf: url), data.count == 32 else { return nil }
        return SymmetricKey(data: data)
    }

    private enum Created { case created, taken, failed }

    ///
    ///
    private func create(_ key: SymmetricKey) -> Created {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        }
        if fd < 0 { return errno == EEXIST ? .taken : .failed }
        defer { close(fd) }

        let written = key.withUnsafeBytes { raw -> Bool in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n <= 0 { return false }
                done += n
            }
            return true
        }
        guard written else {
            try? FileManager.default.removeItem(at: url)
            return .failed
        }
        return .created
    }

    ///
    public func replace(with key: SymmetricKey) -> Bool {
        let tmp = url.appendingPathExtension("\(ProcessInfo.processInfo.processIdentifier).tmp")
        try? FileManager.default.removeItem(at: tmp)
        let data = key.withUnsafeBytes { Data($0) }
        guard FileManager.default.createFile(
            atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]
        ) else { return false }
        do {
            let handle = try FileHandle(forWritingTo: tmp)
            try handle.synchronize()
            try handle.close()
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            NSLog("换保险库主密钥失败：\(error)")
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }
}


struct NoBrowserLegacyKey:LegacyVaultKey {func existingKey()->SymmetricKey? {nil};func discard(){}}

protocol LegacyVaultKey: Sendable {
    func existingKey() -> SymmetricKey?
    func discard()
}

///
struct KeychainVaultKey: LegacyVaultKey {
    private let account: String
    private static let service = "com.usetexo.app"

    init(root: String) {
        account = "web-vault:\(root)"
    }

    func existingKey() -> SymmetricKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data, data.count == 32
        else { return nil }
        return SymmetricKey(data: data)
    }

    func discard() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

public struct FixedVaultKey: WebVaultKeySource {
    private let key: SymmetricKey

    public init(_ key: SymmetricKey = SymmetricKey(size: .bits256)) {
        self.key = key
    }

    public func vaultKey() -> SymmetricKey? { key }
}


///
public final class WebCredentialVault: @unchecked Sendable {
    public static func defaultURL() -> URL {
        URL(fileURLWithPath: Paths.root()).appendingPathComponent("web-credentials.json")
    }

    private let url: URL
    private let lock = NSLock()
    ///
    private var keys: DerivedKeys? {
        didSet { changeVersions.key &+= 1; localPublicationCache.removeAll() }
    }
    private var master: SymmetricKey?
    private let keySource: any WebVaultKeySource
    ///
    private var entries: [String: Data] = [:] {
        didSet { replicaInventoryCache = nil }
    }
    struct ReplicaInventory: Sendable {
        let keys: Set<String>
        let fingerprints: [String: String]?
    }
    private var replicaInventoryCache: ReplicaInventory?
    private(set) var replicaInventoryBuilds = 0
    ///
    private var records: [WebCredentialKey: VaultRecord] = [:] { didSet { changeVersions.credentials &+= 1 } }
    private var forms: [WebFormKey: FormRecord] = [:] { didSet { changeVersions.credentials &+= 1 } }
    private var profiles: [String: ProfileRecord] = [:] { didSet { changeVersions.profiles &+= 1 } }
    private var remotes: [String: RemoteRecord] = [:] {
        didSet { workspaceGeneration &+= 1; changeVersions.remotes &+= 1 }
    }
    private var tasks: [String: TaskRecord] = [:] { didSet { changeVersions.tasks &+= 1 } }
    private var tabs: [String: TabRecord] = [:] { didSet { changeVersions.tabs &+= 1 } }
    private var sidebars: [String: SidebarRecord] = [:] {
        didSet { workspaceGeneration &+= 1; changeVersions.sidebars &+= 1 }
    }
    private var sidebarFragments: [String: SidebarFragment] = [:] {
        didSet { sidebarFragmentsDirty = true; changeVersions.sidebars &+= 1; workspaceGeneration &+= 1 }
    }
    private var sidebarFragmentsDirty = false
    private var legacySidebarPending = false
    private var migrationPersistencePending = false
    private(set) var legacyMigrationChecks = 0
    private(set) var sidebarMaterializations = 0
    private var workspaceLayout = WorkspaceSyncRecord() {
        didSet { workspaceGeneration &+= 1; changeVersions.workspaces &+= 1 }
    }
    private var workspaceOperations: [String: WorkspaceOperation] = [:] {
        didSet { workspaceProjectionCache = nil; workspaceGeneration &+= 1; changeVersions.workspaces &+= 1 }
    }
    private var workspaceHistoryRetentionCache:(generation:UInt64,aliases:[String:String],inactive:Set<String>)?
    private var workspaceGeneration: UInt64 = 0
    private var changeVersions = VaultChangeStamp() {
        didSet {
            // This runs under the inner lock. Only invalidate the independent
            // projection; rebuilding/callback reads here would self-deadlock.
            if oldValue.key != changeVersions.key || oldValue.profiles != changeVersions.profiles {
                invalidateProfileReadSnapshot()
            }
            onStampChange?(changeVersions)
        }
    }
    public var onStampChange: (@Sendable (VaultChangeStamp) -> Void)?
    public var changeStamp: VaultChangeStamp {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        lock.lock(); defer { lock.unlock() }; return changeVersions
    }

    ///
    public var readSnapshot: VaultReadSnapshot {
        readSnapshotLock.lock(); defer { readSnapshotLock.unlock() }
        return publishedSnapshot
    }
    private let readSnapshotLock = NSLock()
    private var publishedSnapshot = VaultReadSnapshot()
    private let publishesRemoteLabels: Bool
    private var remoteLabelExportPending = true
    private let profileObservationEpoch = UUID().uuidString
    private func invalidateProfileReadSnapshot() {
        readSnapshotLock.lock()
        publishedSnapshot.browserProfilesReady = false
        readSnapshotLock.unlock()
    }

    ///
    /// The call sequence is `publishReadSnapshot → syncedRemotes → withRemotes`.
    private func publishReadSnapshot() {
        autoreleasepool {
            var next = publishedSnapshot
            next.browserAccountIdentity=master.map {Data(HMAC<SHA256>.authenticationCode(for:Data("coai-context/browser-account/v1".utf8),using:$0)).base64EncodedString()}
            let changed = changeVersions.changes(since: next.changeStamp)
            if changed.contains(.profiles) {
                next.browserProfiles = withProfiles { records in records.mapValues(\.isTombstone) }
            }
            // Publication is reached only after initial load or a confirmed current
            // transaction. Historical storageFailure can survive a successful retry;
            // it must not make this newly confirmed projection permanently stale.
            // Every failed validation/transaction invalidates readiness separately.
            next.browserProfilesReady = keys != nil && !readOnly && database != nil && !persistencePending
            next.browserProfilesRevision = master.map {
                let body = "coai-context/profile-observation/v1\n\(profileObservationEpoch)\n\(changeVersions.key)\n\(changeVersions.profiles)"
                return Data(HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: $0)).base64EncodedString()
            }
            if changed.contains(.remotes) {
                next.remotes = syncedRemotes()
                let labels = remoteLabels()
                if labels != next.remoteLabels { remoteLabelExportPending = true }
                next.remoteLabels = labels
            }
            // Only the desktop vault owner exports this display-only cache. A
            // locked vault or an uncommitted transaction cannot replace it.
            if publishesRemoteLabels, remoteLabelExportPending, next.browserProfilesReady {
                let path = url.deletingLastPathComponent().appendingPathComponent("remote-labels.json")
                do {
                    try VaultReplicaJournal.save(next.remoteLabels, to: path)
                    remoteLabelExportPending = false
                } catch {
                    NSLog("远端机器名称缓存暂时无法更新：%@", error.localizedDescription)
                }
            }
            if changed.contains(.tasks) { next.tasks = syncedTasks(excluding: "") }
            if changed.contains(.tabs) { next.tabs = syncedTabs(excluding: "") }
            if changed.contains(.sidebars) { next.sidebars = syncedSidebars(excluding: "") }
            if changed.contains(.workspaces) {
                let state = workspaceReadSnapshot()
                next.workspaces = state.workspaces
                next.ownedSessions = state.owned
                next.inactiveSessions = state.inactive
            }
            next.changeStamp = changeVersions
            readSnapshotLock.lock(); publishedSnapshot = next; readSnapshotLock.unlock()
        }
    }

    private func workspaceReadSnapshot() -> (workspaces: WorkspaceSyncProjection?, owned: Set<String>, inactive: Set<String>) {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        lock.lock(); defer { lock.unlock() }
        guard !workspaceOperations.isEmpty else {
            let legacy = workspaceLayout.fields.isEmpty ? nil : WorkspaceSyncProjection(fields: workspaceLayout.fields.compactMapValues(\.value))
            return (legacy, [], [])
        }
        let aliases = workspaceOperationAliases
        ensureRustVaultSynced()
        let snap: VaultSnapshotResponse = rustVault.reduce("snapshot", VaultSnapshotRequest(aliases: aliases))
        let projection = WorkspaceSyncProjection(fields: snap.fields)
        workspaceProjectionCache = (aliases, projection)
        workspaceHistoryRetentionCache = (workspaceGeneration, aliases, snap.inactive)
        return (projection, snap.owned, snap.inactive)
    }
    /// Check the authoritative durable outbox after a debounced local event.
    /// Unknown configuration retains the existing conservative sync behavior.
    public var hasPendingReplicaChanges: Bool {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        guard let journal = replicaJournal else { return true }
        return persistencePending || !journal.pending.isEmpty
    }
    private struct CachedLocalPublication {
        var key: UInt64
        var tasks: [SyncedTask]?
        var tabs: [SyncedTab]?
        var sidebars: [SyncedSidebar]?
        var tasksRevision: UInt64?
        var tabsRevision: UInt64?
        var sidebarsRevision: UInt64?
    }
    private var localPublicationCache: [String: CachedLocalPublication] = [:]
    private var publicationPasses = 0
    var localPublicationPasses: Int {
        persistenceLock.lock(); defer { persistenceLock.unlock() }; return publicationPasses
    }
    private var persistencePending = false
    private var persistenceFailures: UInt64 = 0
    /// Derived invalidation token, never persisted or used as a sync cursor.
    /// Unrelated credential/inbox records cannot invalidate workspace projection.
    public var workspaceSyncGeneration: UInt64 {
        lock.lock(); defer { lock.unlock() }; return workspaceGeneration
    }
    public var workspaceMigrationNeedsPersistence: Bool {
        persistenceLock.lock(); defer { persistenceLock.unlock() }; return migrationPersistencePending
    }
    // Derived only, protected by lock. Alias changes are validated at each read;
    // journal writes/merge/failed-write rollback invalidate through the property.
    private var workspaceProjectionCache: (aliases: [String: String], projection: WorkspaceSyncProjection)?
    private var observationCompactionGeneration: UInt64?
    // Derived work queue, never a second authority. Startup and a compression
    // policy change check all operations; normal merges only enqueue changed IDs.
    private var workspaceCompactionPolicy: Bool?
    private var workspaceCompactionDirty = Set<String>()
    private(set) var workspaceCompactionEncodes = 0

    private let rustVault = ResidentVaultKernel()
    private var rustPendingUpserts: [String: WorkspaceOperation] = [:]
    private var rustPendingRemovals = Set<String>()
    private var rustNeedsFullSync = false

    private struct VaultUpsertRequest: Encodable {
        var version = 1; var method = "upsert"; var operations: [WorkspaceOperation]
    }
    private struct VaultRemoveRequest: Encodable {
        var version = 1; var method = "remove"; var ids: [String]
    }
    private struct VaultClearRequest: Encodable {
        var version = 1; var method = "clear"
    }
    private struct VaultAliasesRequest: Encodable {
        var version = 1; var method: String; var aliases: [String: String]
    }
    private struct VaultSnapshotRequest: Encodable {
        var version = 1; var method = "snapshot"; var aliases: [String: String]
    }
    private struct VaultSnapshotResponse: Decodable {
        var fields: [String: Data]
        var owned: Set<String>
        var inactive: Set<String>
    }
    private struct VaultProjectionResponse: Decodable {
        var fields: [String: Data]
    }
    private struct VaultIdentityAliasesRequest: Encodable {
        var version = 1; var method: String; var identity: String; var aliases: [String: String]
    }
    private struct VaultIdentityRequest: Encodable {
        var version = 1; var method: String; var identity: String
    }
    private struct VaultCheckpointBasisRequest: Encodable {
        var version = 1; var method = "checkpoint_basis"; var extra: [WorkspaceOperation]
        var inactiveSessions: [String] = []
    }
    private struct VaultEmptyRequest: Encodable {
        var version = 1; var method: String
    }
    private struct VaultPrepareEditRequest: Encodable {
        var version = 1
        var method = "prepare_edit"
        var old: [String: Data]
        var new: [String: Data]
        var legacy: [String: WorkspaceSyncRecord.Field]
        var writer: String
        var automatic: Bool
        var placing: [String]
        var moving: [[String]]
        var aliases: [String: String]
        var forwardingToCore: Bool
        var coreRoot: String?
        var extraContext: [WorkspaceOperation]
    }
    private struct VaultPreparedEditResponse: Decodable {
        var added: [WorkspaceOperation]
        var forwardedIds: [String]
    }
    private struct VaultPrepareArchiveRequest: Encodable {
        var version = 1; var method = "prepare_archive"
        var session: String; var archived: Bool; var writer: String
    }
    private struct VaultCollectRequest: Encodable {
        var version = 1; var method = "collect"
        var legacy: [String: WorkspaceSyncRecord.Field]
        var local: [String: Data]
        var writer: String
        var source: [String]?
        var archived: [String]
        var removing: [String]
    }
    private struct VaultSeedRequest: Encodable {
        var version = 1; var method = "seed"
        var legacy: [String: WorkspaceSyncRecord.Field]
        var local: [String: Data]
    }
    private struct VaultSeedResponse: Decodable {
        var operation: WorkspaceOperation?
    }

    private var localInactiveSessions: Set<String> = []

    private func setWorkspaceOperation(_ operation: WorkspaceOperation) {
        workspaceOperations[operation.id] = operation
        workspaceCompactionDirty.insert(operation.id)
        if !rustNeedsFullSync {
            rustPendingRemovals.remove(operation.id)
            rustPendingUpserts[operation.id] = operation
        }
    }

    private func removeWorkspaceOperation(id: String) {
        guard workspaceOperations.removeValue(forKey: id) != nil else { return }
        workspaceCompactionDirty.remove(id)
        if !rustNeedsFullSync {
            rustPendingUpserts.removeValue(forKey: id)
            rustPendingRemovals.insert(id)
        }
    }

    private func clearWorkspaceOperations() {
        workspaceOperations = [:]
        workspaceCompactionDirty = []
        rustNeedsFullSync = true
        rustPendingUpserts.removeAll(keepingCapacity: false)
        rustPendingRemovals.removeAll(keepingCapacity: false)
    }

    /// Synchronizes any pending operation deltas into the resident Rust engine.
    /// Must be called while holding `lock`.
    private func ensureRustVaultSynced() {
        let chunkSize = 2048
        if rustNeedsFullSync {
            let _: Bool = rustVault.reduce("clear", VaultClearRequest())
            let all = Array(workspaceOperations.values)
            var index = 0
            while index < all.count {
                let end = min(index + chunkSize, all.count)
                let chunk = Array(all[index..<end])
                autoreleasepool {
                    let _: Bool = rustVault.reduce("upsert", VaultUpsertRequest(operations: chunk))
                }
                index = end
            }
            rustNeedsFullSync = false
            rustPendingUpserts.removeAll(keepingCapacity: false)
            rustPendingRemovals.removeAll(keepingCapacity: false)
            return
        }
        if !rustPendingRemovals.isEmpty {
            let ids = Array(rustPendingRemovals)
            rustPendingRemovals.removeAll(keepingCapacity: true)
            let _: Bool = rustVault.reduce("remove", VaultRemoveRequest(ids: ids))
        }
        if !rustPendingUpserts.isEmpty {
            let ops = Array(rustPendingUpserts.values)
            rustPendingUpserts.removeAll(keepingCapacity: true)
            var index = 0
            while index < ops.count {
                let end = min(index + chunkSize, ops.count)
                let chunk = Array(ops[index..<end])
                autoreleasepool {
                    let _: Bool = rustVault.reduce("upsert", VaultUpsertRequest(operations: chunk))
                }
                index = end
            }
        }
    }

    private let persistenceLock = NSRecursiveLock()
    private var storageFailure: Error?
    private var database: SQLiteCollections?
    private var dirtyEntries = Set<String>()
    private func setCiphertext(_ id:String,_ data:Data?) {entries[id]=data;dirtyEntries.insert(id)}
    @discardableResult private func removeCiphertext(_ id:String) -> Data? {dirtyEntries.insert(id);return entries.removeValue(forKey:id)}
    private func restoreCiphertexts(_ previous:[String:Data]) {for (id,data) in previous {setCiphertext(id,data)}}
    private var readOnly = false
    private var replicaJournal: VaultReplicaJournal?
    private var receivingReplica = false
    private var deferringReplicaPersistence = false
    private var replicaSetupError: Error?
    private var replicaNeedsFullCapture = true
    // A publication replaces a whole machine list. Persist its changed records
    // together, so each tab does not reserialize the entire vault and outbox.
    private var publicationDepth = 0
    private var publicationNeedsPersistence = false
    // Derived under persistenceLock. Ciphertext equality validates reuse even
    // after merges/re-encoding; rekey clears it and removed entries are pruned.
    private var replicaValueCache: [String: (box: Data, semantic: String)] = [:]


    ///
    private final class SharedOwnership: @unchecked Sendable {
        let lock=NSLock()
        var owner:BrowserVaultOwnership?
        var root:String?
        var allowLegacyMigration=true
        var validation:(@Sendable () throws -> Void)?
        func reserve(root:String,handoff:Bool) throws {
            lock.lock();defer{lock.unlock()}
            if owner != nil {guard self.root==root else {throw CocoaError(.fileLocking)};return}
            owner=try BrowserVaultOwnership.acquire(root:root,handoff:handoff)
            self.root=root
        }
    }
    private static let sharedOwnership=SharedOwnership()
    /// Startup reservation, before any Model or SyncCoordinator touches .shared.
    /// The same lease is consumed by the one process-wide Vault; no second cache.
    public static func reserveSharedOwnership(root:String,allowLegacyMigration:Bool=true,validation:(@Sendable () throws -> Void)? = nil) throws {
        try sharedOwnership.reserve(root:root,handoff:false)
        sharedOwnership.lock.lock();defer{sharedOwnership.lock.unlock()}
        sharedOwnership.allowLegacyMigration=allowLegacyMigration
        sharedOwnership.validation=validation
    }
    public static let shared: WebCredentialVault = {
        guard (try? sharedOwnership.reserve(root:Paths.root(),handoff:true)) != nil else {
            // Refuse a second durable cache; never overwrite the live owner's data.
            return WebCredentialVault(keySource:UnavailableBrowserVaultKey())
        }
        return WebCredentialVault(keySource:FileVaultKey(root:Paths.root(),allowLegacyMigration:sharedOwnership.allowLegacyMigration),publishesRemoteLabels:true, validatePersistence:sharedOwnership.validation)
    }()

    public var isEphemeral: Bool { keys == nil }

    enum BrowserMutationOutcome {case saved,stale,unavailable,unknown}
    var browserVersion:String {
        let stamp=readSnapshot.changeStamp
        return "\(stamp.key):\(stamp.credentials):\(stamp.profiles)"
    }
    /// Compare real native/sync mutation counters under the original Vault writer
    /// lock. A→B→A still increments, regardless of final value/hash equality.
    func browserMutation(expectedVersion:String,_ body:()->Void)->BrowserMutationOutcome {
        persistenceLock.lock();defer{persistenceLock.unlock()}
        let version="\(changeVersions.key):\(changeVersions.credentials):\(changeVersions.profiles)"
        guard version==expectedVersion else {return .stale}
        do {try validatePersistence?()} catch {return .unavailable}
        guard keys != nil,!readOnly,!deferringReplicaPersistence,publicationDepth==0 else {return .unavailable}
        body()
        // This same-thread recursive barrier must not jump to flushNow's queue.
        return flushToDisk() ? .saved : .unknown
    }

    ///
    public var onChange: (@Sendable () -> Void)?

    private let clock: @Sendable () -> Double
    private let validatePersistence:(@Sendable () throws -> Void)?

    public init(
        url: URL = defaultURL(),
        keySource: any WebVaultKeySource = FileVaultKey(),
        publishesRemoteLabels: Bool = false,
        validatePersistence:(@Sendable () throws -> Void)? = nil,
        clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }
    ) {
        self.url = url
        self.clock = clock
        self.publishesRemoteLabels = publishesRemoteLabels
        self.validatePersistence=validatePersistence
        self.keySource = keySource
        persistenceQueue.setSpecific(key: Self.persistenceQueueKey, value: ())
        do {try validatePersistence?()} catch {
            master=nil;keys=nil;readOnly=true;storageFailure=error
            publishReadSnapshot();return
        }
        master = keySource.vaultKey()
        keys = master.map(DerivedKeys.init(master:))
        autoreleasepool {
            load()
            publishReadSnapshot()
        }
    }


    public func credential(for key: WebCredentialKey) -> WebCredential? {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        guard let record = records[key], !record.isTombstone else { return nil }
        return record.credential
    }

    ///
    public func history(for key: WebCredentialKey) -> [WebCredential] {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        guard let record = records[key], !record.isTombstone else { return [] }
        return (record.previous ?? []).map { WebCredential(user: $0.user, password: $0.password) }
    }

    ///
    public func save(_ credential: WebCredential, for key: WebCredentialKey) {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        let alreadySealed = keys.map { entries[$0.id(for: key)] != nil } ?? true
        let existing = records[key]
        if existing?.isTombstone == false, existing?.credential == credential, alreadySealed {
            lock.unlock()
            return
        }
        var record = VaultRecord(key: key, credential: credential, updatedAt: clock())
        if let existing, !existing.isTombstone, existing.credential != credential {
            record.previous = ([VaultRecord.Superseded(
                user: existing.user, password: existing.password, updatedAt: existing.updatedAt
            )] + (existing.previous ?? [])).prefix(VaultRecord.historyLimit).map { $0 }
        }
        store(record, for: key)
        lock.unlock()
        persist()
    }

    ///
    public func remove(_ key: WebCredentialKey) {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        guard records[key]?.isTombstone != true else {
            lock.unlock()
            return
        }
        store(VaultRecord.tombstone(for: key, at: clock()), for: key)
        lock.unlock()
        persist()
    }

    public func savedKeys() -> [WebCredentialKey] {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return records.filter { !$0.value.isTombstone }.map(\.key)
    }

    ///
    public func forget(profile: String) {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        let doomed = records.filter { $0.key.profile == profile && !$0.value.isTombstone }
        for (key, _) in doomed {
            store(VaultRecord.tombstone(for: key, at: clock()), for: key)
        }
        let doomedForms = forms.filter { $0.key.profile == profile && !$0.value.isTombstone }
        for (key, _) in doomedForms {
            storeForm(FormRecord.tombstone(for: key, at: clock()))
        }
        lock.unlock()
        guard !doomed.isEmpty || !doomedForms.isEmpty else { return }
        persist()
    }

    private func store(_ record: VaultRecord, for key: WebCredentialKey) {
        records[key] = record
        if let keys { setCiphertext(keys.id(for: key), keys.seal(record)) }
    }

    private func storeForm(_ record: FormRecord) {
        forms[record.formKey] = record
        sealForm(record)
    }

    private func sealForm(_ record: FormRecord) {
        guard let keys, let plain = try? JSONEncoder().encode(record) else { return }
        let id = keys.id(canonical: record.formKey.canonical)
        setCiphertext(id, keys.seal(plain, id: id))
    }



    private struct Container: Codable {
        var version: Int
        var cipher: String
        var kdf: String
        var entries: [Entry]

        struct Entry: Codable {
            var id: String
            var box: String
        }
    }

    private func openDatabase() throws -> SQLiteCollections {
        let db = try SQLiteCollections(url:SQLiteCollections.databaseURL(for:url),kind:"vault")
        try db.transaction {
            if try db.metadata("imported") == nil {
                let data:Data
                if FileManager.default.fileExists(atPath:url.path) {data = try Data(contentsOf:url)}
                else {data = try Self.encoder().encode(Container(version:WebVault.version,cipher:"AES-256-GCM",kdf:"HKDF-SHA256",entries:[]))}
                let file = try JSONDecoder().decode(Container.self,from:data)
                guard file.version <= WebVault.version else {throw SQLiteCollections.Failure(message:"保险库来自更新的版本，已保留原文件")}
                var root = try SQLiteCollections.object(data)
                let raw = root.removeValue(forKey:"entries") as? [[String:Any]] ?? []
                var seen = Set<String>()
                for entry in raw {
                    guard let id=entry["id"] as? String,let box=entry["box"] as? String,seen.insert(id).inserted else {
                        throw SQLiteCollections.Failure(message:"保险库包含重复或无效记录，已保留原文件")
                    }
                    try db.put("vault.entries",id,Data(box.utf8))
                    var extra=entry;extra.removeValue(forKey:"id");extra.removeValue(forKey:"box")
                    if !extra.isEmpty {try db.put("vault.extra",id,JSONSerialization.data(withJSONObject:extra,options:.sortedKeys))}
                }
                try db.setMetadata("header",JSONSerialization.data(withJSONObject:root,options:.sortedKeys))
                try db.setMetadata("imported",Data("1".utf8))
            }
        }
        let header = try SQLiteCollections.object(db.metadata("header") ?? Data("{}".utf8))
        guard let version=header["version"] as? Int,version <= WebVault.version else {throw SQLiteCollections.Failure(message:"保险库版本不兼容，已保留原数据")}
        return db
    }
    private func load() {
        guard keys != nil else {return}
        let dbURL=SQLiteCollections.databaseURL(for:url)
        let existing = [url,dbURL,dbURL.appendingPathExtension("migrated")].contains {FileManager.default.fileExists(atPath:$0.path)}
        do {
            let db=try openDatabase()
            database=db
            for row in try db.rows("vault.entries") {
                autoreleasepool {
                    ingest(Container.Entry(id:row.key,box:String(decoding:row.body,as:UTF8.self)))
                }
            }
            rebuildSidebarFragments()
            dirtyEntries.removeAll()
            pruneTombstones()
        } catch {
            storageFailure=error
            // A new store may retry a temporary directory/permission failure.
            // Existing data must never be re-created or replaced after a failed read.
            readOnly=existing
            NSLog("读取保险库失败，保留原数据：\(error)")
        }
    }

    private func hydrate(_ file: Container) {
        guard keys != nil else { return }
        for entry in file.entries {
            autoreleasepool { ingest(entry) }
        }
        rebuildSidebarFragments()
    }
    private func ingest(_ entry: Container.Entry) {
        guard replicaJournal?.retiredKeys.contains(entry.id) != true else { return }
        guard let keys else { return }
            guard let box = Data(base64Encoded: entry.box) else { return }
            setCiphertext(entry.id, box)
            guard let plain = keys.openRaw(box: box, id: entry.id) else { return }
            switch Self.kind(of: plain) {
            case "sidebar-fragment-v2":
                if let part = try? JSONDecoder().decode(SidebarFragment.self, from: plain), entry.id == keys.id(canonical: part.canonical) {
                    sidebarFragments[part.canonical] = part
                }
            case "inbox":
                return
            case VaultEnvelope.profile:
                if let record = try? JSONDecoder().decode(ProfileRecord.self, from: plain) {
                    profiles[record.id.lowercased()] = record
                }
            case VaultEnvelope.remote:
                if let record = try? JSONDecoder().decode(RemoteRecord.self, from: plain) {
                    remotes[record.name.lowercased()] = record
                }
            case VaultEnvelope.task:
                if let record = try? JSONDecoder().decode(TaskRecord.self, from: plain) {
                    tasks["\(record.machine.lowercased())/\(record.session)"] = record
                }
            case VaultEnvelope.tab:
                if let record = try? JSONDecoder().decode(TabRecord.self, from: plain) {
                    tabs["\(record.machine.lowercased())/\(record.session)"] = record
                }
            case VaultEnvelope.sidebar:
                if let record = try? JSONDecoder().decode(SidebarRecord.self, from: plain) {
                    sidebars["\(record.machine.lowercased())/\(record.workspace)"] = record
                    legacySidebarPending = true
                }
            case "workspace-operation-v1", "workspace-operation-zlib-v1":
                if let op = WorkspaceOperation.fromVault(plain), op.valid,
                   entry.id == keys.id(canonical: op.canonical) { setWorkspaceOperation(op) }
            case VaultEnvelope.workspaceLayout, VaultEnvelope.compressedWorkspaceLayout:
                if let record = WorkspaceSyncRecord.fromVault(plain, kind: Self.kind(of: plain)) {
                    workspaceLayout = workspaceLayout.merging(record)
                }
            case VaultEnvelope.retiredItem:
                return
            case VaultEnvelope.form:
                if let record = try? JSONDecoder().decode(FormRecord.self, from: plain) {
                    forms[record.formKey] = record
                }
            default:
                if let record = try? JSONDecoder().decode(VaultRecord.self, from: plain) {
                    records[record.credentialKey] = record
                }
            }
    }



    ///
    private static let tombstoneTTL: TimeInterval = 180 * 24 * 3600

    private func pruneTombstones() {
        let cutoff = clock() - Self.tombstoneTTL
        let stale = records.filter { $0.value.isTombstone && $0.value.time < cutoff }
        for (key, _) in stale {
            records.removeValue(forKey: key)
            if let keys { removeCiphertext( keys.id(for: key)) }
        }
        let staleForms = forms.filter {
            $0.value.isTombstone && !$0.value.isBlock && $0.value.time < cutoff
        }
        for (key, _) in staleForms {
            forms.removeValue(forKey: key)
            if let keys { removeCiphertext( keys.id(canonical: key.canonical)) }
        }
    }


    func withProfiles<T>(_ body: ([String: ProfileRecord]) -> T) -> T {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return body(profiles)
    }

    ///
    func updateProfile(id: String, _ mutate: (inout ProfileRecord) -> Void) {
        let key = id.lowercased()
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        var record = profiles[key] ?? ProfileRecord(id: key, name: "")
        let before = record
        mutate(&record)
        record.updatedAt = clock()
        var comparable = record
        comparable.updatedAt = before.updatedAt
        guard comparable != before || entries[keys?.id(canonical: record.canonical) ?? ""] == nil
        else {
            lock.unlock()
            return
        }
        profiles[key] = record
        sealProfile(record)
        lock.unlock()
        persist()
    }

    static func kind(of plain: Data) -> String {
        (try? JSONDecoder().decode(VaultEnvelope.self, from: plain))?.kind
            ?? VaultEnvelope.credential
    }

    enum Incoming {
        case credential(VaultRecord)
        case form(FormRecord)
        case profile(ProfileRecord)
        case remote(RemoteRecord)
        case task(TaskRecord)
        case tab(TabRecord)
        case sidebar(SidebarRecord)
        case workspaceLayout(WorkspaceSyncRecord)
    }

    static func decode(_ plain: Data, as kind: String) -> Incoming? {
        switch kind {
        case VaultEnvelope.form:
            return (try? JSONDecoder().decode(FormRecord.self, from: plain)).map(Incoming.form)
        case VaultEnvelope.profile:
            return (try? JSONDecoder().decode(ProfileRecord.self, from: plain)).map(Incoming.profile)
        case VaultEnvelope.remote:
            return (try? JSONDecoder().decode(RemoteRecord.self, from: plain)).map(Incoming.remote)
        case VaultEnvelope.task:
            return (try? JSONDecoder().decode(TaskRecord.self, from: plain)).map(Incoming.task)
        case VaultEnvelope.tab:
            return (try? JSONDecoder().decode(TabRecord.self, from: plain)).map(Incoming.tab)
        case VaultEnvelope.sidebar:
            return (try? JSONDecoder().decode(SidebarRecord.self, from: plain))
                .map(Incoming.sidebar)
        case VaultEnvelope.workspaceLayout, VaultEnvelope.compressedWorkspaceLayout:
            return WorkspaceSyncRecord.fromVault(plain, kind: kind)
                .map(Incoming.workspaceLayout)
        case VaultEnvelope.credential:
            return (try? JSONDecoder().decode(VaultRecord.self, from: plain))
                .map(Incoming.credential)
        default: return nil
        }
    }

    private func sealProfile(_ record: ProfileRecord) {
        guard let keys, let plain = try? JSONEncoder().encode(record) else { return }
        let id = keys.id(canonical: record.canonical)
        setCiphertext(id, keys.seal(plain, id: id))
    }


    func withRemotes<T>(_ body: ([String: RemoteRecord]) -> T) -> T {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return body(remotes)
    }

    func updateRemote(name: String, _ mutate: (inout RemoteRecord) -> Void) {
        let key = name.lowercased()
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        var record = remotes[key] ?? RemoteRecord(name: name, host: "", auto: true)
        let before = record
        mutate(&record)
        record.updatedAt = clock()
        var comparable = record
        comparable.updatedAt = before.updatedAt
        guard comparable != before || entries[keys?.id(canonical: record.canonical) ?? ""] == nil
        else {
            lock.unlock()
            return
        }
        remotes[key] = record
        sealRemote(record)
        lock.unlock()
        persist()
    }

    private func sealRemote(_ record: RemoteRecord) {
        guard let keys, let plain = try? JSONEncoder().encode(record) else { return }
        let id = keys.id(canonical: record.canonical)
        setCiphertext(id, keys.seal(plain, id: id))
    }


    func withTasks<T>(_ body: ([String: TaskRecord]) -> T) -> T {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return body(tasks)
    }

    func updateTask(machine: String, session: String, _ mutate: (inout TaskRecord) -> Void) {
        let key = "\(machine.lowercased())/\(session)"
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        var record = tasks[key] ?? TaskRecord(
            machine: machine, session: session, machineName: "", task: "", cwd: ""
        )
        let before = record
        mutate(&record)
        record.updatedAt = clock()
        var comparable = record
        comparable.updatedAt = before.updatedAt
        guard comparable != before || entries[keys?.id(canonical: record.canonical) ?? ""] == nil
        else {
            lock.unlock()
            return
        }
        tasks[key] = record
        sealTask(record)
        lock.unlock()
        persistLater()
    }

    private func sealTask(_ record: TaskRecord) {
        guard let keys, let plain = try? JSONEncoder().encode(record) else { return }
        let id = keys.id(canonical: record.canonical)
        setCiphertext(id, keys.seal(plain, id: id))
    }


    func withTabs<T>(_ body: ([String: TabRecord]) -> T) -> T {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return body(tabs)
    }

    func updateTab(machine: String, session: String, _ mutate: (inout TabRecord) -> Void) {
        let key = "\(machine.lowercased())/\(session)"
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        var record = tabs[key] ?? TabRecord(
            machine: machine, session: session, machineName: "", url: "", title: ""
        )
        let before = record
        mutate(&record)
        record.updatedAt = clock()
        var comparable = record
        comparable.updatedAt = before.updatedAt
        guard comparable != before || entries[keys?.id(canonical: record.canonical) ?? ""] == nil
        else {
            lock.unlock()
            return
        }
        tabs[key] = record
        sealTab(record)
        lock.unlock()
        persistLater()
    }

    func withSidebars<T>(_ body: ([String: SidebarRecord]) -> T) -> T {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return body(sidebars)
    }

    func updateSidebar(
        machine: String, workspace: String, _ mutate: (inout SidebarRecord) -> Void
    ) {
        let key = "\(machine.lowercased())/\(workspace)"
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        var record = sidebars[key] ?? SidebarRecord(
            machine: machine, machineName: "", workspace: workspace, workspaceName: "",
            current: nil, nodes: []
        )
        let before = record
        mutate(&record)
        record.updatedAt = clock()
        var comparable = record
        comparable.updatedAt = before.updatedAt
        // V2 stores the header/nodes individually and retires the aggregate.
        // Its missing aggregate must not make an unchanged tree look unsaved.
        let header = SidebarFragment(machine: record.machine, workspace: record.workspace,
                                     slot: "header", updatedAt: 0)
        let sealed = keys.map {
            entries[$0.id(canonical: record.canonical)] != nil
                || entries[$0.id(canonical: header.canonical)] != nil
        } ?? false
        guard comparable != before || !sealed
        else {
            lock.unlock()
            return
        }
        sidebars[key] = record
        splitSidebar(record)
        lock.unlock()
        persistLater()
    }

    private func sealSidebar(_ record: SidebarRecord) { splitSidebar(record) }
    private func sealSidebarFragment(_ part: SidebarFragment) {
        guard let keys, let plain = try? JSONEncoder().encode(part) else { return }
        let id = keys.id(canonical: part.canonical); setCiphertext(id, keys.seal(plain, id: id))
    }
    private func rebuildSidebarFragments() {
        guard sidebarFragmentsDirty else { return }
        sidebarFragmentsDirty = false
        sidebarMaterializations += 1
        for record in SidebarFragment.materialize(Array(sidebarFragments.values)) {
            sidebars["\(record.machine.lowercased())/\(record.workspace)"] = record
        }
    }
    private func splitSidebar(_ record: SidebarRecord) {
        let old = sidebarFragments.values.filter { $0.machine.lowercased() == record.machine.lowercased() && $0.workspace == record.workspace }
        let prior = Dictionary(uniqueKeysWithValues: old.map { ($0.slot, $0) })
        func put(_ part: SidebarFragment) {
            var comparable = part
            if let before = prior[part.slot] {
                if before.updatedAt > part.updatedAt { return }
                comparable.updatedAt = before.updatedAt; if comparable == before { return }
            }
            sidebarFragments[part.canonical] = part; sealSidebarFragment(part)
        }
        var header = record; header.nodes = []; header.updatedAt = nil
        put(.init(machine: record.machine, workspace: record.workspace, slot: "header", header: header,
            updatedAt: record.time, deleted: record.deleted))
        var position = -1.0
        let nodes = record.isTombstone ? [] : record.nodes
        let live = Set(nodes.map(SidebarFragment.slot))
        for (index, node) in nodes.enumerated() {
            let slot = SidebarFragment.slot(node)
            let next = nodes.dropFirst(index + 1).compactMap { prior[SidebarFragment.slot($0)]?.position }.first { $0 > position }
            var rank = prior[slot]?.position ?? (next.map { (position + $0) / 2 } ?? position + 1)
            if rank <= position || next.map({ rank >= $0 }) == true { rank = next.map { (position + $0) / 2 } ?? position + 1 }
            put(.init(machine: record.machine, workspace: record.workspace, slot: slot, node: node,
                position: rank, updatedAt: record.time))
            position = rank
        }
        for stale in old where stale.slot != "header" && !live.contains(stale.slot) && stale.deleted != true {
            var removed = stale; removed.node = nil; removed.deleted = true; removed.updatedAt = record.time; put(removed)
        }
        if let keys { removeCiphertext( keys.id(canonical: record.canonical)) }
    }

    /// One-time import of legacy aggregate records. All future edits use immutable
    /// workspace operations and individual sidebar fragments.
    public func migrateReplicaSnapshots(legacy: WorkspaceSyncProjection? = nil) {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        lock.lock()
        guard legacySidebarPending || !workspaceLayout.fields.isEmpty || legacy != nil else {
            let retry = migrationPersistencePending
            lock.unlock()
            if retry { migrationPersistencePending = !persist() }
            return
        }
        legacyMigrationChecks += 1
        let old = sidebars.values.filter { record in keys.map { entries[$0.id(canonical: record.canonical)] != nil } ?? false }
        let hadLayout = !workspaceLayout.fields.isEmpty
        for tree in old { splitSidebar(tree) }
        var seeded = false
        if !workspaceLayout.fields.isEmpty || !(legacy?.fields.isEmpty ?? true) {
            ensureRustVaultSynced()
            if let seed = rustVault.reduce("seed", VaultSeedRequest(
                legacy: workspaceLayout.fields, local: legacy?.fields ?? [:]
            ), as: VaultSeedResponse.self).operation {
                setWorkspaceOperation(seed); sealWorkspaceOperation(seed); seeded = true
            }
        }
        if !workspaceLayout.fields.isEmpty {
            if let keys { removeCiphertext( keys.id(canonical: WorkspaceSyncRecord.canonical)) }
            workspaceLayout = WorkspaceSyncRecord()
        }
        rebuildSidebarFragments()
        legacySidebarPending = false
        lock.unlock()
        if !old.isEmpty || hadLayout || seeded || migrationPersistencePending {
            migrationPersistencePending = !persist()
        }
    }

    private func sealTab(_ record: TabRecord) {
        guard let keys, let plain = try? JSONEncoder().encode(record) else { return }
        let id = keys.id(canonical: record.canonical)
        setCiphertext(id, keys.seal(plain, id: id))
    }

    /// Shared workspace/group fields are encrypted in the same account vault as credentials.
    /// First use only seeds absent fields; subsequent publications stamp actual local differences.
    /// Broker broadcasts are provisional observations, not user moves. Seed their absent fields
    /// at logical time zero so a disconnected peer's later broadcast cannot undo explicit placement.
    /// Session sets use canonical machine/session identities, independent of local remote aliases.
    public func publishWorkspaces(
        _ projection: WorkspaceSyncProjection, previous: WorkspaceSyncProjection?, writer: String,
        excludingSessions: Set<String> = [],
        automaticallyAdopting: Set<String> = [], placingSessions: Set<String> = [],
        sourceSessions: Set<String>? = nil
    ) {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        let before = workspaceLayout
        let observed = workspaceLayout.fields.values.map(\.time).max() ?? 0
        let time = max(clock(), observed.nextUp)
        var changedKeys = Set(projection.fields.keys.filter { workspaceLayout.fields[$0] == nil })
        var placements = placingSessions
        if let previous {
            for key in Set(previous.fields.keys).union(projection.fields.keys)
                where previous.fields[key] != projection.fields[key] {
                let path = WorkspaceSyncProjection.path(key)
                // A persisted baseline may be newer than the local tree (restart, cache,
                // or an unavailable peer). Absence is not a broker deletion. Only an
                // explicit exclusion below may withdraw a whole session; otherwise one
                // stale snapshot can erase a live tab on every Mac.
                if path.count == 3, path[0] == "session",
                   projection.fields[WorkspaceSyncProjection.key(["session", path[1], "workspace"])] == nil {
                    continue
                }
                changedKeys.insert(key)
                // Grouping/reordering a provisional tab is also explicit placement, even
                // if its workspace is unchanged. Promote its whole placement atomically.
                if path.count == 3, path[0] == "session", ["workspace", "folder", "order", "temporary"].contains(path[2]),
                   !automaticallyAdopting.contains(path[1]),
                   projection.fields[WorkspaceSyncProjection.key(["session", path[1], "workspace"])] != nil {
                    placements.insert(path[1])
                }
            }
        }
        // A create response can confirm the same workspace already claimed by its broadcast.
        // Publish that intent even when the workspace value has not changed. Restrict this to
        // placement fields: concurrent notes/status/priority remain independent edits.
        for session in placements {
            for field in ["workspace", "folder", "order", "temporary"] {
                changedKeys.insert(WorkspaceSyncProjection.key(["session", session, field]))
            }
        }
        // A complete source broker inventory is also authority after an offline deletion.
        // Its scope is this writer's machine, never another machine's unavailable rows.
        let archivedKeys = Set(workspaceLayout.fields.keys.filter { key in
            let path = WorkspaceSyncProjection.path(key)
            guard path.count == 3, path[0] == "session" else { return false }
            return excludingSessions.contains(path[1]) || sourceSessions.map {
                path[1].hasPrefix(writer + "/") && !$0.contains(path[1])
            } == true
        })
        changedKeys.formUnion(archivedKeys.filter { workspaceLayout.fields[$0]?.value != nil })
        for key in changedKeys {
            let path = WorkspaceSyncProjection.path(key)
            let automatic = path.count == 3 && path[0] == "session"
                && automaticallyAdopting.contains(path[1]) && !placements.contains(path[1])
                && !archivedKeys.contains(key)
            // Existing fields include tombstones and placements not yet materialized locally.
            if automatic && workspaceLayout.fields[key] != nil { continue }
            workspaceLayout.fields[key] = WorkspaceSyncRecord.Field(
                value: archivedKeys.contains(key) ? nil : projection.fields[key],
                time: automatic ? 0 : time, writer: writer
            )
        }
        guard workspaceLayout != before else { lock.unlock(); return }
        sealWorkspaceLayout()
        lock.unlock()
        persist()
    }

    private var workspaceOperationAliases: [String:String] {
        Dictionary(uniqueKeysWithValues: remotes.values.filter { !$0.isTombstone && $0.relayName != nil }.map {($0.name,$0.relayName!)})
    }
    private func workspaceOperationProjection() -> WorkspaceSyncProjection {
        let aliases = workspaceOperationAliases
        if let cached = workspaceProjectionCache, cached.aliases == aliases { return cached.projection }
        ensureRustVaultSynced()
        let result: VaultProjectionResponse = rustVault.reduce("projection", VaultAliasesRequest(method: "projection", aliases: aliases))
        let projection = WorkspaceSyncProjection(fields: result.fields)
        workspaceProjectionCache = (aliases, projection)
        return projection
    }
    public func hasExplicitWorkspacePlacement(_ identity:String)->Bool {
        persistenceLock.lock();defer{persistenceLock.unlock()}
        lock.lock();defer{lock.unlock()}
        ensureRustVaultSynced()
        return rustVault.reduce("has_explicit_placement", VaultIdentityRequest(method: "has_explicit_placement", identity: identity), as: Bool.self)
    }
    public func hasWorkspaceSessionOwnership(_ identity: String) -> Bool {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        lock.lock(); defer { lock.unlock() }
        ensureRustVaultSynced()
        return rustVault.reduce("has_session_ownership", VaultIdentityAliasesRequest(method: "has_session_ownership", identity: identity, aliases: workspaceOperationAliases), as: Bool.self)
    }

    /// Exact observation duplicates need no new checkpoint format: the surviving
    /// higher-ranked operation already contains every fact being retired. Both
    /// sides must be acknowledged first; the existing permanent encrypted retire
    /// records protect offline peers and crash/retry recovery.
    @discardableResult func compactRedundantWorkspaceObservations() throws -> Int {
        try autoreleasepool {
            persistenceLock.lock(); defer { persistenceLock.unlock() }
            guard let journal = replicaJournal, journal.initialized, let keys else { return 0 }
            lock.lock()
            guard observationCompactionGeneration != workspaceGeneration else { lock.unlock(); return 0 }
            let settled = journal.settledKeys
            ensureRustVaultSynced()
            let redundant: [String: String] = rustVault.reduce("redundant_observations", VaultEmptyRequest(method: "redundant_observations"))
            var removed = Set<String>()
            for (id, keeper) in redundant {
                let key = keys.id(canonical: "workspace-operation\nv1\n" + id)
                let keepKey = keys.id(canonical: "workspace-operation\nv1\n" + keeper)
                guard settled.contains(key), settled.contains(keepKey) else { continue }
                removeWorkspaceOperation(id: id); removeCiphertext(key); removed.insert(id)
            }
            let checkedGeneration = workspaceGeneration
            lock.unlock()
            // persist fsyncs retirement events before replacing the materialized cache.
            // On failure the acknowledged keeper is still durable on every restart.
            if !removed.isEmpty && !persist() { throw WorkspaceOperationFailure.persistence }
            lock.lock()
            if removed.count == redundant.count { observationCompactionGeneration = checkedGeneration }
            lock.unlock()
            return removed.count
        }
    }
    private var canCompressWorkspaceOperations: Bool {
        let desktops = remotes.values.filter { !$0.isTombstone && $0.desktop == true && $0.relayName != nil }
        return !desktops.isEmpty && desktops.allSatisfy { $0.workspaceOperationCompression == true }
    }

    /// Re-encode old large operations once after every desktop advertises support.
    /// Comparing plaintext first keeps encryption nonces stable on idle rounds.
    func compactWorkspaceOperations() {
        autoreleasepool {
            guard let keys else { return }
            persistenceLock.lock()
            defer { persistenceLock.unlock() }
            lock.lock()
            let compress = replicaJournal != nil || canCompressWorkspaceOperations
            let candidates = workspaceCompactionPolicy == compress
                ? workspaceCompactionDirty : Set(workspaceOperations.keys)
            guard !candidates.isEmpty else {
                workspaceCompactionPolicy = compress
                lock.unlock()
                return
            }
            var reencoded: [String: String] = [:]
            var previous: [String: Data] = [:]
            var changed = false
            for operationID in candidates {
                autoreleasepool {
                    guard let op = workspaceOperations[operationID] else { return }
                    let id = keys.id(canonical: op.canonical)
                    workspaceCompactionEncodes += 1
                    guard let desired = op.vaultData(compress: compress), let box = entries[id],
                          let current = keys.openRaw(box: box, id: id), desired != current else { return }
                    previous[id] = box
                    setCiphertext(id, keys.seal(desired, id: id))
                    reencoded[id] = entries[id]!.base64EncodedString()
                    changed = true
                }
            }
            lock.unlock()
            if changed {
                do { try replicaJournal?.reencoded(reencoded) }
                catch { lock.lock(); restoreCiphertexts(previous); lock.unlock(); return }
                guard flushToDisk() else {
                    lock.lock(); restoreCiphertexts(previous); lock.unlock()
                    return
                }
            }
            lock.lock()
            workspaceCompactionDirty.subtract(candidates)
            workspaceCompactionPolicy = compress
            lock.unlock()
        }
    }

    public func syncedWorkspaces() -> WorkspaceSyncProjection? {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        if !workspaceOperations.isEmpty { return workspaceOperationProjection() }
        guard !workspaceLayout.fields.isEmpty else { return nil }
        return WorkspaceSyncProjection(fields: workspaceLayout.fields.compactMapValues(\.value))
    }

    /// Only explicit lifecycle facts retire history. Missing/offline inventories do not.
    public func retainsAgentHistory(identity: String) -> Bool {
        !isWorkspaceSessionInactive(identity: identity)
    }

    /// The shared lifecycle winner also gates placement repair. An old broker
    /// broadcast cannot resurrect a permanent deletion or undo a user archive.
    public func isWorkspaceSessionInactive(identity: String) -> Bool {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        lock.lock(); defer { lock.unlock() }
        let aliases=workspaceOperationAliases
        if workspaceHistoryRetentionCache?.generation != workspaceGeneration || workspaceHistoryRetentionCache?.aliases != aliases {
            ensureRustVaultSynced()
            let inactive: Set<String> = rustVault.reduce("inactive", VaultAliasesRequest(method: "inactive", aliases: aliases))
            workspaceHistoryRetentionCache = (workspaceGeneration, aliases, inactive)
        }
        var canonical=identity
        if let slash=identity.firstIndex(of:"/"),identity.hasPrefix("remote:"),let machine=aliases[String(identity[identity.index(identity.startIndex,offsetBy:7)..<slash])] {
            canonical=machine+String(identity[slash...])
        }
        return workspaceHistoryRetentionCache?.inactive.contains(canonical) == true
    }

    public enum WorkspaceOperationFailure: Error { case persistence }

    private func sealWorkspaceOperation(_ op: WorkspaceOperation) {
        guard let keys, let plain = op.vaultData(compress: replicaJournal != nil || canCompressWorkspaceOperations) else { return }
        let id = keys.id(canonical: op.canonical)
        setCiphertext(id, keys.seal(plain, id: id))
        // New local records already use the current representation. Existing
        // records still need checking if the negotiated policy has changed.
        if workspaceCompactionPolicy == (replicaJournal != nil || canCompressWorkspaceOperations) {
            workspaceCompactionDirty.remove(op.id)
        }
    }

    /// Called only for an immediate local mutation, never by comparing a cached baseline
    /// after pulling a snapshot. The encrypted journal is the durable outbox and replay cache.
    @discardableResult
    public func recordWorkspaceEdit(from old: WorkspaceSyncProjection, to new: WorkspaceSyncProjection,
        writer: String, automatic: Bool = false, placing: Set<String> = [], moving: Set<[String]> = [],
        context: [WorkspaceOperation] = [], forwardingToCore: Bool = false, coreRoot: String? = nil) throws -> [WorkspaceOperation] {
        try autoreleasepool {
            persistenceLock.lock()
            defer { persistenceLock.unlock() }
            lock.lock()
            ensureRustVaultSynced()
            let prepared: VaultPreparedEditResponse = try rustVault.call(VaultPrepareEditRequest(
                old: old.fields,
                new: new.fields,
                legacy: workspaceLayout.fields,
                writer: writer,
                automatic: automatic,
                placing: placing.sorted(),
                moving: Array(moving),
                aliases: workspaceOperationAliases,
                forwardingToCore: forwardingToCore,
                coreRoot: coreRoot,
                extraContext: coreRoot == nil ? context : []
            ))
            let added = prepared.added
            var newlyAdded: [WorkspaceOperation] = []
            var changed = false
            for op in added {
                if workspaceOperations[op.id] == nil {
                    newlyAdded.append(op)
                    changed = true
                } else if workspaceOperations[op.id] != op {
                    changed = true
                }
                setWorkspaceOperation(op)
                sealWorkspaceOperation(op)
            }
            // The combined checkpoint retains ownership/container dependencies too.
            // Copy original operations only; never manufacture edits from a snapshot.
            let forwarded = prepared.forwardedIds.compactMap { workspaceOperations[$0] }
            lock.unlock()
            if changed && !persist() {
                persistenceLock.lock()
                defer { persistenceLock.unlock() }
                lock.lock()
                for op in newlyAdded {
                    removeWorkspaceOperation(id: op.id)
                    if let keys { removeCiphertext(keys.id(canonical: op.canonical)) }
                }
                lock.unlock()
                throw WorkspaceOperationFailure.persistence
            }
            return forwarded
        }
    }

    public func recordWorkspaceArchive(session: String, archived: Bool, writer: String) throws {
        try autoreleasepool {
            persistenceLock.lock()
            defer { persistenceLock.unlock() }
            lock.lock()
            if archived {
                localInactiveSessions.insert(session)
            } else {
                localInactiveSessions.remove(session)
            }
            ensureRustVaultSynced()
            let added: [WorkspaceOperation] = rustVault.reduce("prepare_archive", VaultPrepareArchiveRequest(
                session: session, archived: archived, writer: writer
            ))
            for op in added { setWorkspaceOperation(op); sealWorkspaceOperation(op) }
            lock.unlock()
            if !added.isEmpty && !persist() {
                lock.lock()
                for op in added { removeWorkspaceOperation(id: op.id); if let keys { removeCiphertext(keys.id(canonical: op.canonical)) } }
                lock.unlock(); throw WorkspaceOperationFailure.persistence
            }
        }
    }

    /// Migration and lifecycle collection do not infer user moves from a local snapshot.
    public func collectWorkspaceOperations(local: WorkspaceSyncProjection, writer: String,
        sourceSessions: Set<String>? = nil, archived: Set<String> = [], removing: Set<String> = []) throws {
        try autoreleasepool {
            persistenceLock.lock()
            defer { persistenceLock.unlock() }
            lock.lock()
            localInactiveSessions.formUnion(archived)
            localInactiveSessions.formUnion(removing)
            if let sourceSessions {
                let prefix = writer + "/"
                for op in workspaceOperations.values {
                    for change in op.changes where change.path.count >= 2 && change.path[0] == "session" {
                        let sid = change.path[1]
                        if sid.hasPrefix(prefix), !sourceSessions.contains(sid) {
                            localInactiveSessions.insert(sid)
                        }
                    }
                }
                for sid in sourceSessions where !archived.contains(sid) && !removing.contains(sid) {
                    localInactiveSessions.remove(sid)
                }
            }
            ensureRustVaultSynced()
            let added: [WorkspaceOperation] = rustVault.reduce("collect", VaultCollectRequest(
                legacy: workspaceLayout.fields,
                local: local.fields,
                writer: writer,
                source: sourceSessions.map { Array($0) },
                archived: archived.sorted(),
                removing: removing.sorted()
            ))
            var newlyAdded: [WorkspaceOperation] = []
            for op in added {
                if workspaceOperations[op.id] == nil { newlyAdded.append(op) }
                setWorkspaceOperation(op)
                sealWorkspaceOperation(op)
            }
            let changed = !added.isEmpty
            lock.unlock()
            if changed && !persist() {
                persistenceLock.lock()
                defer { persistenceLock.unlock() }
                lock.lock()
                for op in newlyAdded {
                    removeWorkspaceOperation(id: op.id)
                    if let keys { removeCiphertext(keys.id(canonical: op.canonical)) }
                }
                lock.unlock()
                throw WorkspaceOperationFailure.persistence
            }
        }
    }

    private func sealWorkspaceLayout() {
        let desktops = remotes.values.filter { !$0.isTombstone && $0.desktop == true && $0.relayName != nil }
        let compatible = !desktops.isEmpty && desktops.allSatisfy { $0.workspaceCompression == true }
        guard let keys, let plain = workspaceLayout.vaultData(compress: compatible) else { return }
        let id = keys.id(canonical: WorkspaceSyncRecord.canonical)
        setCiphertext(id, keys.seal(plain, id: id))
    }


    func withForms<T>(_ body: ([WebFormKey: FormRecord]) -> T) -> T {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return body(forms)
    }

    ///
    ///
    func updateForm(_ key: WebFormKey, _ mutate: (inout FormRecord, FormRecord?) -> Void) {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        let existing = forms[key]
        var record = existing ?? FormRecord(
            key: key, credential: WebCredential(user: key.user, password: ""), updatedAt: 0
        )
        let before = record
        mutate(&record, existing)
        record.updatedAt = clock()
        var comparable = record
        comparable.updatedAt = before.updatedAt
        guard comparable != before || existing == nil
            || entries[keys?.id(canonical: key.canonical) ?? ""] == nil
        else {
            lock.unlock()
            return
        }
        storeForm(record)
        lock.unlock()
        persist()
    }


    ///
    ///
    ///
    @discardableResult
    public func merge(remoteContainer data: Data) -> Bool {
        autoreleasepool {
            mergeDecoded(remoteContainer: data)
        }
    }

    private func mergeDecoded(remoteContainer data: Data) -> Bool {
        guard let keys else { return false }
        guard let file = try? JSONDecoder().decode(Container.self, from: data),
              file.version <= WebVault.version
        else { return false }

        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        var changed = false
        let retiredKeys = replicaJournal?.retiredKeys ?? []
        for entry in file.entries {
            guard !retiredKeys.contains(entry.id) else { continue }
            guard let box = Data(base64Encoded: entry.box) else { continue }
            if let plain = keys.openRaw(box: box, id: entry.id), Self.kind(of: plain) == "sidebar-fragment-v2",
               let part = try? JSONDecoder().decode(SidebarFragment.self, from: plain), entry.id == keys.id(canonical: part.canonical) {
                let merged = sidebarFragments[part.canonical].map { SidebarFragment.merge($0, part) } ?? part
                if merged != sidebarFragments[part.canonical] || (merged == part && entries[entry.id] != box) {
                    sidebarFragments[part.canonical] = merged
                    if merged == part { setCiphertext(entry.id, box) } else { sealSidebarFragment(merged) }
                    changed = true; rebuildSidebarFragments()
                }
                continue
            }
            if let plain = keys.openRaw(box: box, id: entry.id),
               let op = WorkspaceOperation.fromVault(plain), op.valid,
               entry.id == keys.id(canonical: op.canonical) {
                let old = workspaceOperations[op.id]
                let oldData = old.flatMap { try? WorkspaceSyncProjection.encoder.encode($0) }
                let newData = try? WorkspaceSyncProjection.encoder.encode(op)
                if old == nil || oldData!.lexicographicallyPrecedes(newData!) {
                    setWorkspaceOperation(op); setCiphertext(entry.id, box); changed = true
                } else if old == op, entries[entry.id] == nil
                    || box.count < entries[entry.id]!.count
                    || (box.count == entries[entry.id]!.count && box.lexicographicallyPrecedes(entries[entry.id]!)) {
                    setCiphertext(entry.id, box); workspaceCompactionDirty.insert(op.id); changed = true
                }
                continue
            }
            guard let plain = keys.openRaw(box: box, id: entry.id),
                  let incoming = Self.decode(plain, as: Self.kind(of: plain))
            else {
                if entries[entry.id] == nil {
                    setCiphertext(entry.id, box)
                    changed = true
                }
                continue
            }
            // If the incoming record already is the merge result, keep its authenticated
            // ciphertext, including when our plaintext was already equal. Re-sealing it
            // changes the random nonce and makes two idle devices PUT their own ciphertext
            // back forever. Only a merge that adds local content needs new encryption.
            switch incoming {
            case let .profile(record):
                let key = record.id.lowercased()
                let merged = profiles[key].map { ProfileRecord.merge($0, record) } ?? record
                guard merged != profiles[key] || (merged == record && entries[entry.id] != box) else { continue }
                profiles[key] = merged
                if merged == record { setCiphertext(entry.id, box) } else { sealProfile(merged) }
                changed = true
            case let .remote(record):
                let key = record.name.lowercased()
                let merged = remotes[key].map { RemoteRecord.merge($0, record) } ?? record
                guard merged != remotes[key] || (merged == record && entries[entry.id] != box) else { continue }
                remotes[key] = merged
                if merged == record { setCiphertext(entry.id, box) } else { sealRemote(merged) }
                changed = true
            case let .task(record):
                let key = "\(record.machine.lowercased())/\(record.session)"
                let merged = tasks[key].map { TaskRecord.merge($0, record) } ?? record
                guard merged != tasks[key] || (merged == record && entries[entry.id] != box) else { continue }
                tasks[key] = merged
                if merged == record { setCiphertext(entry.id, box) } else { sealTask(merged) }
                changed = true
            case let .tab(record):
                let key = "\(record.machine.lowercased())/\(record.session)"
                let merged = tabs[key].map { TabRecord.merge($0, record) } ?? record
                guard merged != tabs[key] || (merged == record && entries[entry.id] != box) else { continue }
                tabs[key] = merged
                if merged == record { setCiphertext(entry.id, box) } else { sealTab(merged) }
                changed = true
            case let .sidebar(record):
                let key = "\(record.machine.lowercased())/\(record.workspace)"
                let merged = sidebars[key].map { SidebarRecord.merge($0, record) } ?? record
                guard merged != sidebars[key] || (merged == record && entries[entry.id] != box) else { continue }
                sidebars[key] = merged
                if merged == record { setCiphertext(entry.id, box); legacySidebarPending = true } else { sealSidebar(merged) }
                changed = true
            case let .workspaceLayout(record):
                let merged = workspaceLayout.merging(record)
                if merged == record {
                    // Preserve the winning wire ciphertext too, so idle sync converges bytewise.
                    guard merged != workspaceLayout || entries[entry.id] != box else { continue }
                    workspaceLayout = merged
                    setCiphertext(entry.id, box)
                } else {
                    guard merged != workspaceLayout else { continue }
                    workspaceLayout = merged
                    sealWorkspaceLayout()
                }
                changed = true
            case let .credential(record):
                let key = record.credentialKey
                let merged = records[key].map { VaultRecord.merge($0, record) } ?? record
                guard merged != records[key] || (merged == record && entries[entry.id] != box) else { continue }
                records[key] = merged
                if merged == record { setCiphertext(entry.id, box) } else { store(merged, for: key) }
                changed = true
            case let .form(record):
                let key = record.formKey
                let merged = forms[key].map { FormRecord.merge($0, record) } ?? record
                guard merged != forms[key] || (merged == record && entries[entry.id] != box) else { continue }
                forms[key] = merged
                if merged == record { setCiphertext(entry.id, box) } else { sealForm(merged) }
                changed = true
            }
        }
        if changed { pruneTombstones() }
        lock.unlock()
        if changed { persist() }
        return changed
    }

    ///
    var currentKey: SymmetricKey? {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        return master
    }

    ///
    ///
    ///
    @discardableResult
    func rekey(to key: SymmetricKey) -> Bool {
        guard !readOnly, database != nil else {return false}
        invalidateProfileReadSnapshot()
        guard keySource.replace(with: key) else {
            NSLog("换保险库主密钥失败，容器保持原样")
            return false
        }
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        let known = records.count + forms.count + profiles.count
            + remotes.count + tasks.count + tabs.count + sidebars.count
            + (workspaceLayout.fields.isEmpty ? 0 : 1) + workspaceOperations.count
        let unreadable = entries.count - known
        if unreadable > 0 {
            NSLog("换保险库主密钥：\(unreadable) 条读不懂的条目带不过去（多半是更新的版本写的）")
        }
        master = key
        keys = DerivedKeys(master: key)
        dirtyEntries.formUnion(entries.keys); entries = [:]
        workspaceCompactionPolicy = nil
        replicaValueCache = [:]
        replicaNeedsFullCapture = true
        for (recordKey, record) in records {
            store(record, for: recordKey)
        }
        for record in profiles.values {
            sealProfile(record)
        }
        for record in remotes.values {
            sealRemote(record)
        }
        for record in tasks.values {
            sealTask(record)
        }
        for record in tabs.values {
            sealTab(record)
        }
        for record in forms.values {
            sealForm(record)
        }
        for record in sidebarFragments.values { sealSidebarFragment(record) }
        for record in sidebars.values where !sidebarFragments.values.contains(where: { $0.machine == record.machine && $0.workspace == record.workspace }) { sealSidebar(record) }
        if !workspaceLayout.fields.isEmpty { sealWorkspaceLayout() }
        for op in workspaceOperations.values { sealWorkspaceOperation(op) }
        lock.unlock()
        persist()
        return true
    }

    /// Immutable inventory derived from the current ciphertext, without a JSON
    /// round trip. Hashes are needed only during initial server reconciliation.
    func replicaInventory(fingerprints: Bool = false) throws -> ReplicaInventory {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        lock.lock(); defer { lock.unlock() }
        if let cached = replicaInventoryCache, !fingerprints || cached.fingerprints != nil { return cached }
        // Preserve the wire container's validation without serializing it.
        guard entries.count <= 50_000, entries.allSatisfy({
            Data(base64Encoded: $0.key)?.count == 32 && $0.value.count >= 28
        }) else { throw SyncClient.Failure.malformedResponse }
        let snapshot = ReplicaInventory(keys: Set(entries.keys), fingerprints: fingerprints
            ? entries.mapValues { replicaHash(Data($0.base64EncodedString().utf8)) } : nil)
        replicaInventoryCache = snapshot
        replicaInventoryBuilds += 1
        return snapshot
    }

    public func exportContainer() -> Data? {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        let file = container()
        lock.unlock()
        return try? Self.encoder().encode(file)
    }

    ///
    ///
    public func syncSnapshot() -> (container: Data, entries: Int)? {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Self.encoder().encode(container()) else { return nil }
        return (data, entries.count)
    }

    private func container() -> Container {
        Container(
            version: WebVault.version,
            cipher: "AES-256-GCM",
            kdf: "HKDF-SHA256",
            entries: entries.keys.sorted().map {
                Container.Entry(id: $0, box: entries[$0]!.base64EncodedString())
            }
        )
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    @discardableResult
    private func persist() -> Bool {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        guard keys != nil, !readOnly else { return false }
        persistencePending = true
        return flushToDisk()
    }

    @discardableResult
    private func persistLater() -> Bool {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        guard keys != nil, !readOnly else { return false }
        persistencePending = true
        if deferringReplicaPersistence { return true }
        if publicationDepth > 0 {
            publicationNeedsPersistence = true
            return true
        }
        scheduleFlush()
        return true
    }

    ///
    private let persistenceQueue = DispatchQueue(
        label: "com.usetexo.app.vault-persist", qos: .utility, autoreleaseFrequency: .workItem
    )
    private static let persistenceQueueKey = DispatchSpecificKey<Void>()
    private var flushQueued = false

    private func scheduleFlush() {
        guard !flushQueued else { return }
        flushQueued = true
        persistenceQueue.async { [weak self] in
            guard let self else { return }
            self.persistenceLock.lock()
            self.flushQueued = false
            self.persistenceLock.unlock()
            _ = self.flushToDisk()
        }
    }

    ///
    @discardableResult
    public func flushNow() -> Bool {
        if DispatchQueue.getSpecific(key: Self.persistenceQueueKey) != nil { return flushToDisk() }
        persistenceLock.lock()
        persistencePending = true
        persistenceLock.unlock()
        return persistenceQueue.sync { flushToDisk() }
    }

    @discardableResult
    private func flushToDisk() -> Bool {
        autoreleasepool {
            persistenceLock.lock()
            defer { persistenceLock.unlock() }
            guard keys != nil, !readOnly else { return false }
            do {try validatePersistence?()} catch {storageFailure=error;persistencePending=true;invalidateProfileReadSnapshot();return false}
            if deferringReplicaPersistence { return true }
            if publicationDepth > 0 {
                publicationNeedsPersistence = true
                return true
            }
            lock.lock()
            let changed = dirtyEntries.map { (id:$0,body:entries[$0]) }
            lock.unlock()

            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                if database == nil {database=try openDatabase();storageFailure=nil}
                if let replicaSetupError { throw replicaSetupError }
                if !receivingReplica, let journal = replicaJournal {
                    if replicaNeedsFullCapture {
                        let (values, semantic) = try replicaValues()
                        try journal.capture(values, semantic: semantic, removals: true, retirement: replicaRetirement)
                        replicaNeedsFullCapture = false
                    } else if !changed.isEmpty {
                        var updated: [(id: String, box: String, semantic: String)] = []
                        var removed: [String] = []
                        for row in changed {
                            if let box = row.body {
                                let value = box.base64EncodedString()
                                let semantic = replicaSemanticCached(box: box, value: value, id: row.id)
                                updated.append((row.id, value, semantic))
                            } else {
                                replicaValueCache.removeValue(forKey: row.id)
                                removed.append(row.id)
                            }
                        }
                        try journal.captureChanges(updated: updated, removed: removed, retirement: replicaRetirement)
                    }
                }
                guard let database else {throw SQLiteCollections.Failure(message:"保险库数据库不可用")}
                try database.transaction {
                    for row in changed {
                        if let body=row.body {try database.put("vault.entries",row.id,Data(body.base64EncodedString().utf8))}
                        else {try database.remove("vault.entries",row.id);try database.remove("vault.extra",row.id)}
                    }
                }
                lock.lock();dirtyEntries.subtract(changed.map(\.id));lock.unlock()
                persistencePending = false
                publishReadSnapshot()
                onChange?()
                return true
            } catch {
                persistenceFailures &+= 1
                invalidateProfileReadSnapshot()
                NSLog("保存网页凭据失败：\(error)")
                return false
            }
        }
    }

    private func beginPublication() {
        persistenceLock.lock()
        publicationDepth += 1
    }

    private func endPublication() {
        defer { persistenceLock.unlock() }
        publicationDepth -= 1
        if publicationDepth == 0, publicationNeedsPersistence {
            publicationNeedsPersistence = false
            persist()
        }
    }

    /// Configure before local writes, including offline writes. Journals are keyed by
    /// service, account and vault key; logging out keeps the unsent encrypted events.
    func configureReplica(scope: String?) throws {
        try autoreleasepool {
            persistenceLock.lock(); defer { persistenceLock.unlock() }
            let previousError = replicaSetupError
            replicaSetupError = nil
            guard let scope else { replicaJournal = nil; replicaNeedsFullCapture = true; return }
            if let storageFailure {throw storageFailure}
            guard let master else { throw SyncEngine.Failure.vaultUnavailable }
            let key = master.withUnsafeBytes { Data($0) }
            let name = replicaHash(Data(scope.utf8) + key)
            let path = url.deletingLastPathComponent().appendingPathComponent("replica/\(url.lastPathComponent)/\(name).json")
            if replicaJournal?.url == path, previousError == nil { return }
            do {
                let journal = try VaultReplicaJournal(url: path)
                replicaJournal = journal
                replicaNeedsFullCapture = true
                // A crash between outbox fsync and cache rename replays the pending values.
                receivingReplica = true
                defer { receivingReplica = false }
                deferringReplicaPersistence = true
                defer { deferringReplicaPersistence = false }
                if journal.stagedFull { clearReplicaView() }
                for event in journal.pending {
                    autoreleasepool {
                        if event.retired { removeReplicaEntry(event.key) }
                        else { ingest(.init(id: event.key, box: event.box)) }
                    }
                }
                for id in journal.retiredKeys { autoreleasepool { removeReplicaEntry(id) } }
                for id in journal.stagedRetired { autoreleasepool { removeReplicaEntry(id) } }
                for (id, box) in journal.staged { autoreleasepool { ingest(.init(id: id, box: box)) } }
                rebuildSidebarFragments()
                let (values, semantic) = try replicaValues()
                try journal.capture(values, semantic: semantic, removals: false, retirement: replicaRetirement)
                deferringReplicaPersistence = false
                guard flushToDisk() else { throw WorkspaceOperationFailure.persistence }
                try journal.materialized()
                replicaNeedsFullCapture = !journal.baselineKeys.isSubset(of: entries.keys)
            } catch { replicaSetupError = error; throw error }
        }
    }
    var replica: VaultReplicaJournal? {
        persistenceLock.lock(); defer { persistenceLock.unlock() }; return replicaJournal
    }
    private func replicaSemantic(_ box: String, id: String) throws -> String {
        try autoreleasepool {
            guard let data = Data(base64Encoded: box), let plain = keys?.openRaw(box: data, id: id) else {
                throw SyncClient.Failure.malformedResponse
            }
            if let op = WorkspaceOperation.fromVault(plain) {
                return replicaHash(try WorkspaceSyncProjection.encoder.encode(op))
            }
            if let json = try? JSONSerialization.jsonObject(with: plain),
               let canonical = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes]) {
                return replicaHash(canonical)
            }
            return replicaHash(plain)
        }
    }
    private func replicaSemanticCached(box: Data, value: String, id: String) -> String {
        if let previous = replicaValueCache[id], previous.box == box {
            return previous.semantic
        }
        let semantic = (try? replicaSemantic(value, id: id)) ?? replicaHash(box)
        replicaValueCache[id] = (box, semantic)
        return semantic
    }
    private func replicaValues() throws -> ([String: String], [String: String]) {
        var values: [String: String] = [:], semantic: [String: String] = [:]
        values.reserveCapacity(entries.count)
        semantic.reserveCapacity(entries.count)
        var current: [String: (box: Data, semantic: String)] = [:]
        current.reserveCapacity(entries.count)
        for (id, box) in entries {
            let value = box.base64EncodedString()
            let hash: String
            if let previous = replicaValueCache[id], previous.box == box {
                hash = previous.semantic
            } else {
                // Older unknown ciphertext must remain locally even when unreadable.
                hash = autoreleasepool { (try? replicaSemantic(value, id: id)) ?? replicaHash(box) }
            }
            current[id] = (box, hash)
            values[id] = value
            semantic[id] = hash
        }
        replicaValueCache = current
        return (values, semantic)
    }
    private func replicaRetirement(_ id: String) -> String {
        keys!.seal(Data("{\"kind\":\"replica-retired-v2\"}".utf8), id: id)!.base64EncodedString()
    }
    func receiveReplicaPage(_ records: [ReplicaRecord], expected: VaultReplicaJournal, committingCursor: Int64? = nil) throws {
        try autoreleasepool {
            persistenceLock.lock(); defer { persistenceLock.unlock() }
            guard replicaJournal === expected else { throw SyncEngine.Failure.notLoggedIn }
            guard !records.isEmpty else {
                if let cursor = committingCursor { try expected.commit(cursor: cursor) }
                return
            }
            deferringReplicaPersistence = true
            defer { deferringReplicaPersistence = false }
            try expected.batch {
                for record in records {
                    try autoreleasepool { try receiveReplica(record, expected: expected) }
                }
            }
            deferringReplicaPersistence = false
            receivingReplica = true; defer { receivingReplica = false }
            guard flushToDisk() else { throw WorkspaceOperationFailure.persistence }
            // Cache is durable before advancing the read cursor. Keep the staged
            // replay barrier, but clear it and commit the cursor in one atomic write.
            try expected.materialized(cursor: committingCursor)
        }
    }
    func peerValues(expected: VaultReplicaJournal, accountKey: SymmetricKey?) throws -> [String: String?] {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        guard replicaJournal === expected, keys != nil, master == accountKey else { throw SyncEngine.Failure.notLoggedIn }
        lock.lock(); defer { lock.unlock() }
        var result = entries.mapValues { Optional($0.base64EncodedString()) }
        let state = expected.snapshot
        for key in state.retired { result.updateValue(nil, forKey: key) }
        for event in state.pending where event.retired { result.updateValue(nil, forKey: event.key) }
        return result
    }
    func mergePeerValue(key: String, box: String?, expected: VaultReplicaJournal, accountKey: SymmetricKey?) throws {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        guard replicaJournal === expected, let keys, master == accountKey else { throw SyncEngine.Failure.notLoggedIn }
        guard Data(base64Encoded: key)?.count == 32 else { throw HistoryPeerError.invalid }
        let state = expected.snapshot
        if let box {
            guard let data = Data(base64Encoded: box), let plain = keys.openRaw(box: data, id: key),
                  Self.kind(of: plain) != "replica-retired-v2" else { throw HistoryPeerError.invalid }
            if state.retired.contains(key) || state.pending.contains(where: { $0.key == key && $0.retired }) { return }
            let old = lock.withLock { entries[key] }
            if let old {
                if old == data { return }
                // Equal values select a stable ciphertext, preventing nonce ping-pong.
                if try replicaSemantic(old.base64EncodedString(), id: key) == replicaSemantic(box, id: key) {
                    if old.base64EncodedString() <= box { return }
                    lock.lock(); setCiphertext(key, data); lock.unlock()
                    guard flushToDisk() else { throw WorkspaceOperationFailure.persistence }
                    return
                }
            }
            let value = VaultEntryContainer(version: 1, cipher: "AES-256-GCM", kdf: "HKDF-SHA256", entries: [.init(id: key, box: box)])
            let encoded = try value.encoded()
            deferringReplicaPersistence = true
            _ = merge(remoteContainer: encoded)
            deferringReplicaPersistence = false
            guard flushToDisk() else { throw WorkspaceOperationFailure.persistence }
        } else {
            // The retirement is authenticated by the peer envelope and immediately
            // re-sealed into the durable cloud outbox. Absence never reaches here.
            try expected.retireFromPeer(key: key, box: replicaRetirement(key))
            lock.lock(); removeReplicaEntry(key); lock.unlock()
            receivingReplica = true; defer { receivingReplica = false }
            guard flushToDisk() else { throw WorkspaceOperationFailure.persistence }
            try expected.materialized()
        }
    }
    private func clearReplicaView() {
        dirtyEntries.formUnion(entries.keys); entries = [:]; replicaValueCache = [:]; legacySidebarPending = false
        replicaNeedsFullCapture = true
        records = [:]; forms = [:]; profiles = [:]; remotes = [:]; tasks = [:]; tabs = [:]
        sidebars = [:]; sidebarFragments = [:]; clearWorkspaceOperations(); workspaceLayout = WorkspaceSyncRecord()
        observationCompactionGeneration = nil
    }
    /// Download first; switch the complete view and rebase the latest fsynced
    /// outbox under the persistence lock. No network request holds that lock.
    func replaceReplicaSnapshot(_ records: [ReplicaRecord], epoch: Int64, cursor: Int64, expected: VaultReplicaJournal) throws {
        try autoreleasepool {
            persistenceLock.lock(); defer { persistenceLock.unlock() }
            guard replicaJournal === expected, let keys else { throw SyncEngine.Failure.vaultUnavailable }
            let old = expected.snapshot, oldEntries = entries
            let remote = Dictionary(uniqueKeysWithValues: records.map { ($0.id,$0) })
            let pending = Dictionary(old.pending.map { ($0.key,$0) }, uniquingKeysWith: { _,new in new })
            // A missing known non-workspace key is not evidence that an offline edit
            // was deleted. Checkpoints retain these keys or their deletion frontiers.
            for event in pending.values where !event.retired && remote[event.key] == nil && old.heads[event.key] != nil {
                guard let box = Data(base64Encoded:event.box), let plain = keys.openRaw(box:box,id:event.key),
                      let op = WorkspaceOperation.fromVault(plain), op.valid, keys.id(canonical:op.canonical) == event.key else {
                    throw SyncClient.Failure.server(status:412,message:"检查点缺少待发送条目的当前状态，已保留本地修改")
                }
            }
            receivingReplica = true; deferringReplicaPersistence = true
            defer { receivingReplica = false; deferringReplicaPersistence = false }
            do {
                try expected.batch {
                    try expected.replace(.init(epoch:epoch, initialized:true, cursor:cursor))
                    clearReplicaView()
                    for record in records { try autoreleasepool { try receiveReplica(record, expected:expected) } }
                    var pendingOperations: [String:WorkspaceOperation] = [:]
                    for event in pending.values where !event.retired && remote[event.key] == nil {
                        if let box=Data(base64Encoded:event.box),let plain=keys.openRaw(box:box,id:event.key),
                           let op=WorkspaceOperation.fromVault(plain),op.valid,keys.id(canonical:op.canonical)==event.key { pendingOperations[event.key]=op }
                    }
                    let basis: Set<String> = lock.withLock {
                        ensureRustVaultSynced()
                        return rustVault.reduce("checkpoint_basis", VaultCheckpointBasisRequest(
                            extra: Array(pendingOperations.values),
                            inactiveSessions: localInactiveSessions.sorted()
                        ))
                    }
                    for event in pending.values.sorted(by: { $0.key < $1.key }) {
                        if expected.retiredKeys.contains(event.key) { continue }
                        if event.retired {
                            if remote[event.key] != nil { removeReplicaEntry(event.key) }
                        } else {
                            if let op=pendingOperations[event.key], !basis.contains(op.id) { continue }
                            let value=VaultEntryContainer(version:1,cipher:"AES-256-GCM",kdf:"HKDF-SHA256",entries:[.init(id:event.key,box:event.box)])
                            _ = merge(remoteContainer:try value.encoded())
                        }
                    }
                    let (values,semantic)=try replicaValues()
                    try expected.capture(values,semantic:semantic,removals:true,retirement:replicaRetirement)
                    try expected.stageFull(values)
                }
            } catch {
                clearReplicaView(); entries=oldEntries; hydrate(container()); throw error
            }
            deferringReplicaPersistence = false
            guard flushToDisk() else { throw WorkspaceOperationFailure.persistence }
            try expected.materialized()
            replicaNeedsFullCapture = false
        }
    }
    func replicaCheckpointKeep(forgetRetired: Set<String> = []) throws -> Set<String>? {
        autoreleasepool {
            persistenceLock.lock(); defer { persistenceLock.unlock() }
            guard let journal=replicaJournal, journal.pending.isEmpty, let keys else { return nil }
            let state=journal.snapshot
            guard state.heads.values.allSatisfy({ $0.count == 1 }) else { return nil }
            let drop: Set<String> = lock.withLock {
                ensureRustVaultSynced()
                let basis: Set<String> = rustVault.reduce("checkpoint_basis", VaultCheckpointBasisRequest(
                    extra: [], inactiveSessions: localInactiveSessions.sorted()
                ))
                return Set(workspaceOperations.values.filter { !basis.contains($0.id) }.map { keys.id(canonical:$0.canonical) })
            }
            // Only an explicit, separately verified migration can forget old internal
            // retirement markers. Ordinary object deletion frontiers always stay.
            return Set(state.heads.keys).subtracting(drop).subtracting(forgetRetired.intersection(state.retired))
        }
    }
    private func removeReplicaEntry(_ id: String) {
        guard entries[id] != nil else { return }
        if let box = entries[id], let keys, let plain = keys.openRaw(box: box, id: id),
           let op = WorkspaceOperation.fromVault(plain), op.valid,
           keys.id(canonical: op.canonical) == id, workspaceOperations[op.id] == op {
            removeCiphertext( id)
            removeWorkspaceOperation(id: op.id)
            return
        }
        removeCiphertext( id)
        legacySidebarPending = false
        records = [:]; forms = [:]; profiles = [:]; remotes = [:]; tasks = [:]; tabs = [:]
        sidebars = [:]; sidebarFragments = [:]; clearWorkspaceOperations(); workspaceLayout = WorkspaceSyncRecord()
        hydrate(container())
    }
    func receiveReplica(_ record: ReplicaRecord, expected: VaultReplicaJournal) throws {
        persistenceLock.lock(); defer { persistenceLock.unlock() }
        guard let journal = replicaJournal, journal === expected, let keys else { throw SyncEngine.Failure.vaultUnavailable }
        guard Data(base64Encoded: record.id)?.count == 32,
              !record.heads.isEmpty, Set(record.heads.map(\.id)).count == record.heads.count else {
            throw SyncClient.Failure.malformedResponse
        }
        var remoteSemantic = Set<String>()
        for head in record.heads {
            guard ReplicaMutation.matchesStoredHead(head.id, key: record.id, boxHash: replicaHash(Data(head.box.utf8)), retired: head.retired),
                  let box = Data(base64Encoded: head.box), let plain = keys.openRaw(box: box, id: record.id),
                  (Self.kind(of: plain) == "replica-retired-v2") == head.retired else { throw SyncClient.Failure.malformedResponse }
            if !head.retired { remoteSemantic.insert(try replicaSemantic(head.box, id: record.id)) }
        }
        let wasReceiving=receivingReplica
        receivingReplica = true; defer { receivingReplica = wasReceiving }
        let removed = record.heads.contains(where: \.retired)
        if removed {
            lock.lock()
            removeReplicaEntry(record.id)
            lock.unlock()
        } else {
            var first = !journal.pending.contains(where: { $0.key == record.id })
            for head in record.heads.sorted(by: { $0.id < $1.id }) {
                if first {
                    lock.lock(); ingest(.init(id: record.id, box: head.box)); rebuildSidebarFragments(); lock.unlock()
                    first = false; continue
                }
                let container = VaultEntryContainer(version: 1, cipher: "AES-256-GCM", kdf: "HKDF-SHA256",
                    entries: [.init(id: record.id, box: head.box)])
                _ = merge(remoteContainer: try container.encoded())
            }
            let hash = try entries[record.id].map { try replicaSemantic($0.base64EncodedString(), id: record.id) }
            if record.heads.count > 1 || !remoteSemantic.contains(hash ?? "")
                || journal.pending.contains(where: { $0.key == record.id }) {
                // A resolution is a new event, never a mutation of an existing event ID.
                if let box = entries[record.id], let plain = keys.openRaw(box: box, id: record.id) {
                    setCiphertext(record.id, keys.seal(plain, id: record.id))
                }
            }
        }
        let value = entries[record.id]?.base64EncodedString()
        let values = value.map { [record.id: $0] } ?? [:]
        let semantic = try value.map { [record.id: try replicaSemantic($0, id: record.id)] } ?? [:]
        try journal.received(record, values: values, semantic: semantic, remoteSemantic: remoteSemantic, retirement: replicaRetirement)
        guard flushToDisk() else { throw WorkspaceOperationFailure.persistence }
    }

}


///
///
struct DerivedKeys {
    let index: SymmetricKey
    let entry: SymmetricKey

    init(master: SymmetricKey) {
        let salt = Data(WebVault.hkdfSalt.utf8)
        index = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: master, salt: salt,
            info: Data("index".utf8), outputByteCount: 32
        )
        entry = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: master, salt: salt,
            info: Data("entry".utf8), outputByteCount: 32
        )
    }

    func id(canonical: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: index)
        return Data(mac).base64EncodedString()
    }

    func id(for key: WebCredentialKey) -> String { id(canonical: key.canonical) }

    func seal(_ plain: Data, id: String) -> Data? {
        try? AES.GCM.seal(plain, using: entry, authenticating: Data(id.utf8)).combined
    }

    func openRaw(box: Data, id: String) -> Data? {
        guard let sealed = try? AES.GCM.SealedBox(combined: box) else { return nil }
        return try? AES.GCM.open(sealed, using: entry, authenticating: Data(id.utf8))
    }

    func seal(_ record: VaultRecord) -> Data? {
        guard let plain = try? JSONEncoder().encode(record) else { return nil }
        guard let box = try? AES.GCM.seal(
            plain, using: entry, authenticating: Data(id(for: record.credentialKey).utf8)
        ) else { return nil }
        return box.combined
    }

    func open(box: Data, id: String) -> VaultRecord? {
        guard let sealed = try? AES.GCM.SealedBox(combined: box),
              let plain = try? AES.GCM.open(sealed, using: entry, authenticating: Data(id.utf8)),
              let record = try? JSONDecoder().decode(VaultRecord.self, from: plain)
        else { return nil }
        return record
    }

}

///
struct VaultEnvelope: Codable {
    var kind: String?

    static let credential = "credential"
    static let form = "form"
    static let profile = "profile"
    static let remote = "remote"
    static let task = "task"
    static let tab = "tab"
    static let sidebar = "sidebar"
    static let workspaceLayout = "workspace-layout"
    static let compressedWorkspaceLayout = "workspace-layout-zlib-v1"
    static let retiredItem = "item"
}

///
///
///
struct VaultRecord: Codable, Equatable {
    var profile: String
    var scheme: String
    var host: String
    var port: Int
    var realm: String
    var user: String
    var password: String

    ///
    var updatedAt: Double?

    ///
    var deleted: Bool?

    ///
    var previous: [Superseded]?

    struct Superseded: Codable, Equatable {
        var user: String
        var password: String
        var updatedAt: Double?
    }

    init(key: WebCredentialKey, credential: WebCredential, updatedAt: Double) {
        profile = key.profile
        scheme = key.scheme
        host = key.host
        port = key.port
        realm = key.realm
        user = credential.user
        password = credential.password
        self.updatedAt = updatedAt
    }

    static func tombstone(for key: WebCredentialKey, at when: Double) -> VaultRecord {
        var record = VaultRecord(
            key: key, credential: WebCredential(user: "", password: ""), updatedAt: when
        )
        record.deleted = true
        return record
    }

    var credentialKey: WebCredentialKey {
        WebCredentialKey(profile: profile, scheme: scheme, host: host, port: port, realm: realm)
    }

    var credential: WebCredential { WebCredential(user: user, password: password) }
    var isTombstone: Bool { deleted == true }
    var time: Double { updatedAt ?? 0 }

    ///
    static let historyLimit = 4

    static func merge(_ a: VaultRecord, _ b: VaultRecord) -> VaultRecord {
        let (winner, loser) = a.time > b.time || a.time == b.time && replicaOrdered(a, b) ? (a, b) : (b, a)

        guard !winner.isTombstone else {
            var result = winner
            result.previous = nil
            return result
        }

        var result = winner
        result.previous = mergedHistory(
            winnerCredential: winner.credential, winnerHistory: winner.previous,
            loserCredential: loser.isTombstone ? nil : loser.credential,
            loserTime: loser.updatedAt, loserHistory: loser.previous
        )
        return result
    }

    ///
    static func mergedHistory(
        winnerCredential: WebCredential, winnerHistory: [Superseded]?,
        loserCredential: WebCredential?, loserTime: Double?, loserHistory: [Superseded]?
    ) -> [Superseded]? {
        var history = (winnerHistory ?? []) + (loserHistory ?? [])
        if let loserCredential, loserCredential != winnerCredential {
            history.append(Superseded(
                user: loserCredential.user, password: loserCredential.password,
                updatedAt: loserTime
            ))
        }
        var seen = Set<String>()
        let merged = history
            .sorted { ($0.updatedAt ?? 0) != ($1.updatedAt ?? 0) ? ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) : replicaOrdered($0, $1) }
            .filter { seen.insert("\($0.user)\u{0}\($0.password)").inserted }
            .prefix(historyLimit)
            .map { $0 }
        return merged.isEmpty ? nil : merged
    }
}


///
///
///
///
struct FormRecord: Codable, Equatable {
    var kind: String = VaultEnvelope.form
    var profile: String
    var scheme: String
    var host: String
    var port: Int
    var user: String
    var password: String
    var updatedAt: Double?
    var deleted: Bool?
    var never: Bool?
    var previous: [VaultRecord.Superseded]?

    init(key: WebFormKey, credential: WebCredential, updatedAt: Double) {
        profile = key.site.profile
        scheme = key.site.scheme
        host = key.site.host
        port = key.site.port
        user = credential.user
        password = credential.password
        self.updatedAt = updatedAt
    }

    static func tombstone(for key: WebFormKey, at when: Double) -> FormRecord {
        var record = FormRecord(
            key: key, credential: WebCredential(user: key.user, password: ""), updatedAt: when
        )
        record.deleted = true
        record.password = ""
        return record
    }

    static func block(for site: WebFormSite, at when: Double) -> FormRecord {
        var record = FormRecord(
            key: WebFormKey(site: site, user: ""),
            credential: WebCredential(user: "", password: ""), updatedAt: when
        )
        record.deleted = true
        record.never = true
        return record
    }

    var formKey: WebFormKey {
        WebFormKey(
            site: WebFormSite(profile: profile, scheme: scheme, host: host, port: port), user: user
        )
    }

    var credential: WebCredential { WebCredential(user: user, password: password) }
    var isTombstone: Bool { deleted == true }
    var isBlock: Bool { never == true }
    var time: Double { updatedAt ?? 0 }

    static func merge(_ a: FormRecord, _ b: FormRecord) -> FormRecord {
        let (winner, loser) = a.time > b.time || a.time == b.time && replicaOrdered(a, b) ? (a, b) : (b, a)
        guard !winner.isTombstone else {
            var result = winner
            result.previous = nil
            return result
        }
        var result = winner
        result.previous = VaultRecord.mergedHistory(
            winnerCredential: winner.credential, winnerHistory: winner.previous,
            loserCredential: loser.isTombstone ? nil : loser.credential,
            loserTime: loser.updatedAt, loserHistory: loser.previous
        )
        return result
    }
}

public extension WebCredentialVault {
    ///
    func formCredentials(for site: WebFormSite) -> [WebCredential] {
        withForms { forms in
            forms.values
                .filter { !$0.isTombstone && $0.formKey.site == site }
                .sorted { ($0.time, $0.user) > ($1.time, $1.user) }
                .map(\.credential)
        }
    }

    func formCredential(for key: WebFormKey) -> WebCredential? {
        withForms { forms in
            forms[key].flatMap { $0.isTombstone ? nil : $0.credential }
        }
    }

    func formHistory(for key: WebFormKey) -> [WebCredential] {
        withForms { forms in
            guard let record = forms[key], !record.isTombstone else { return [] }
            return (record.previous ?? []).map {
                WebCredential(user: $0.user, password: $0.password)
            }
        }
    }

    ///
    ///
    func saveForm(_ credential: WebCredential, for site: WebFormSite) {
        guard !credential.user.isEmpty else { return }
        let key = WebFormKey(site: site, user: credential.user)
        updateForm(key) { record, existing in
            record.password = credential.password
            record.deleted = nil
            record.never = nil
            if let existing, !existing.isTombstone, existing.credential != credential {
                record.previous = ([VaultRecord.Superseded(
                    user: existing.user, password: existing.password, updatedAt: existing.updatedAt
                )] + (existing.previous ?? [])).prefix(VaultRecord.historyLimit).map { $0 }
            }
        }
        unblockForm(site)
    }

    func removeForm(_ key: WebFormKey) {
        guard !key.user.isEmpty else { return }
        updateForm(key) { record, _ in
            record.deleted = true
            record.password = ""
            record.previous = nil
        }
    }

    func isFormBlocked(_ site: WebFormSite) -> Bool {
        withForms { $0[WebFormKey(site: site, user: "")]?.isBlock == true }
    }

    func blockForm(_ site: WebFormSite) {
        updateForm(WebFormKey(site: site, user: "")) { record, _ in
            record.deleted = true
            record.never = true
            record.password = ""
            record.previous = nil
        }
    }

    func unblockForm(_ site: WebFormSite) {
        let key = WebFormKey(site: site, user: "")
        guard withForms({ $0[key]?.isBlock == true }) else { return }
        updateForm(key) { record, _ in
            record.never = nil
            record.deleted = true
        }
    }

    func savedFormKeys() -> [WebFormKey] {
        withForms { forms in
            forms.values.filter { !$0.isTombstone }.map(\.formKey)
        }
    }

    func blockedFormSites() -> [WebFormSite] {
        withForms { forms in
            forms.values.filter(\.isBlock).map { $0.formKey.site }
        }
    }
}


///
///
///
struct ProfileRecord: Codable, Equatable {
    var kind: String = VaultEnvelope.profile
    var id: String
    var name: String
    var updatedAt: Double?
    var deleted: Bool?

    ///
    static func canonical(id: String) -> String { "profile-record\n\(id.lowercased())" }
    var canonical: String { Self.canonical(id: id) }

    var isTombstone: Bool { deleted == true }
    var time: Double { updatedAt ?? 0 }

    static func merge(_ a: ProfileRecord, _ b: ProfileRecord) -> ProfileRecord {
        a.time > b.time || a.time == b.time && replicaOrdered(a, b) ? a : b
    }
}

public extension WebCredentialVault {
    ///
    func syncedProfiles() -> [WebProfile] {
        withProfiles { profiles in
            profiles.values
                .filter { !$0.isTombstone }
                .compactMap { record in
                    UUID(uuidString: record.id).map { WebProfile(id: $0, name: record.name) }
                }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    func putProfile(_ profile: WebProfile) {
        updateProfile(id: profile.token) { record in
            record.name = profile.name
            record.deleted = nil
        }
    }

    func removeProfile(id: String) {
        updateProfile(id: id) { record in
            record.deleted = true
            record.name = ""
        }
    }

    ///
    func seedProfiles(from existing: [WebProfile]) {
        let empty = withProfiles { $0.isEmpty }
        guard empty, !existing.isEmpty else { return }
        for profile in existing { putProfile(profile) }
    }
}


///
///
///
///
///
struct RemoteRecord: Codable, Equatable {
    var kind: String = VaultEnvelope.remote
    var name: String
    var host: String
    var texoHome: String?
    var texoBin: String?
    var relayName: String?
    ///
    ///
    var displayName: String?
    ///
    var machineName: String?
    ///
    ///
    var sshHost: String?
    var sshUser: String?
    var sshPort: Int?
    ///
    var desktop: Bool?
    /// The publishing Mac can read compressed shared layouts. Nil means use the old wire format.
    var workspaceCompression: Bool?
    var workspaceOperationCompression: Bool?
    var coreInstance: String?
    var mobileUrl: String?
    var mobileToken: String?
    var auto: Bool
    var updatedAt: Double?
    var deleted: Bool?

    static func canonical(name: String) -> String { "remote-record\n\(name.lowercased())" }
    var canonical: String { Self.canonical(name: name) }

    ///
    var label: String {
        for candidate in [displayName, machineName] {
            let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty { return trimmed }
        }
        return name
    }

    static func ordered(_ records: [Self], for target: String) -> [Self] {
        records.sorted { lhs, rhs in
            let a = lhs.name.lowercased(), b = rhs.name.lowercased()
            if (a == target) != (b == target) { return a == target }
            return a < b
        }
    }

    var isTombstone: Bool { deleted == true }
    var time: Double { updatedAt ?? 0 }

    static func merge(_ a: RemoteRecord, _ b: RemoteRecord) -> RemoteRecord {
        a.time > b.time || a.time == b.time && replicaOrdered(a, b) ? a : b
    }
}

// Older Android records omitted auto; preserve their other fields on import.
extension RemoteRecord {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try c.decode(String.self, forKey: .name),
            host: try c.decode(String.self, forKey: .host),
            auto: try c.decodeIfPresent(Bool.self, forKey: .auto) ?? false)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? VaultEnvelope.remote
        texoHome = try c.decodeIfPresent(String.self, forKey: .texoHome)
        texoBin = try c.decodeIfPresent(String.self, forKey: .texoBin)
        relayName = try c.decodeIfPresent(String.self, forKey: .relayName)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        machineName = try c.decodeIfPresent(String.self, forKey: .machineName)
        sshHost = try c.decodeIfPresent(String.self, forKey: .sshHost)
        sshUser = try c.decodeIfPresent(String.self, forKey: .sshUser)
        sshPort = try c.decodeIfPresent(Int.self, forKey: .sshPort)
        desktop = try c.decodeIfPresent(Bool.self, forKey: .desktop)
        workspaceCompression = try c.decodeIfPresent(Bool.self, forKey: .workspaceCompression)
        workspaceOperationCompression = try c.decodeIfPresent(Bool.self, forKey: .workspaceOperationCompression)
        coreInstance = try c.decodeIfPresent(String.self, forKey: .coreInstance)
        mobileUrl = try c.decodeIfPresent(String.self, forKey: .mobileUrl)
        mobileToken = try c.decodeIfPresent(String.self, forKey: .mobileToken)
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted)
    }
}

private func nonemptyRemoteName(_ value: String?) -> String? {
    guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !text.isEmpty else { return nil }
    return text
}

private extension RemoteRecord {
    var accountTarget: String {
        let hostTarget = host.hasPrefix("relay:") ? String(host.dropFirst("relay:".count)) : nil
        return (nonemptyRemoteName(relayName) ?? nonemptyRemoteName(hostTarget) ?? name).lowercased()
    }

    /// Two legacy SSH records with distinct addresses can have a relay hint
    /// that happens to match the other connection's short name.
    func hasLegacyCollision(in records: [String: Self]) -> Bool {
        guard let relay = nonemptyRemoteName(relayName),
              !host.isEmpty, !host.hasPrefix("relay:"),
              let peer = records[relay.lowercased()],
              nonemptyRemoteName(peer.relayName) == nil,
              !peer.host.isEmpty, !peer.host.hasPrefix("relay:") else { return false }
        return peer.host != host
    }

    func labelTarget(in records: [String: Self]) -> String {
        hasLegacyCollision(in: records) ? name.lowercased() : accountTarget
    }
}

public struct SyncedRemote: Equatable, Sendable {
    public var name: String
    public var host: String
    public var texoHome: String?
    public var auto: Bool
    public var sshHost: String?
    public var sshUser: String?
    public var sshPort: Int?
    public var texoBin: String?
    public var relayName: String?
    ///
    public var displayName: String?
    public var machineName: String?
    public var desktop: Bool
    public var workspaceCompression: Bool?
    public var workspaceOperationCompression: Bool?
    public var mobileUrl: String?
    public var mobileToken: String?

    public init(name: String, host: String, texoHome: String?, auto: Bool,
                sshHost: String? = nil, sshUser: String? = nil, sshPort: Int? = nil,
                texoBin: String? = nil, relayName: String? = nil, desktop: Bool = false,
                mobileUrl: String? = nil, mobileToken: String? = nil,
                workspaceCompression: Bool? = nil,
                workspaceOperationCompression: Bool? = nil,
                displayName: String? = nil, machineName: String? = nil) {
        self.name = name
        self.host = host
        self.texoHome = texoHome
        self.auto = auto
        self.sshHost = sshHost
        self.sshUser = sshUser
        self.sshPort = sshPort
        self.texoBin = texoBin
        self.relayName = relayName
        self.desktop = desktop
        self.workspaceCompression = workspaceCompression
        self.workspaceOperationCompression = workspaceOperationCompression
        self.mobileUrl = mobileUrl
        self.mobileToken = mobileToken
        self.displayName = displayName
        self.machineName = machineName
    }
}

public extension WebCredentialVault {
    func syncedRemotes() -> [SyncedRemote] {
        withRemotes { remotes in
            remotes.values
                .filter { !$0.isTombstone }
                .map {
                    SyncedRemote(name: $0.name, host: $0.host, texoHome: $0.texoHome, auto: $0.auto,
                                 sshHost: $0.sshHost, sshUser: $0.sshUser, sshPort: $0.sshPort,
                                 texoBin: $0.texoBin, relayName: $0.relayName, desktop: $0.desktop == true,
                                 mobileUrl: $0.mobileUrl, mobileToken: $0.mobileToken,
                                 workspaceCompression: $0.workspaceCompression,
                                 workspaceOperationCompression: $0.workspaceOperationCompression,
                                 displayName: $0.displayName, machineName: $0.machineName)
                }
                .sorted { $0.name < $1.name }
        }
    }

    func putRemote(_ remote: SyncedRemote) {
        updateRemote(name: remote.name) { record in
            if record.host != remote.host || record.texoHome != remote.texoHome {
                record.mobileUrl = nil
                record.mobileToken = nil
            }
            record.name = remote.name
            record.host = remote.host
            record.texoHome = remote.texoHome
            record.auto = remote.auto
            record.sshHost = remote.sshHost
            record.sshUser = remote.sshUser
            record.sshPort = remote.sshPort
            record.texoBin = remote.texoBin
            record.relayName = remote.relayName
            record.desktop = remote.desktop ? true : nil
            record.workspaceCompression = remote.workspaceCompression
            record.workspaceOperationCompression = remote.workspaceOperationCompression
            //
            if let machineName = remote.machineName { record.machineName = machineName }
            record.displayName = remote.displayName ?? record.displayName
            record.deleted = nil
        }
    }

    func setMobileConnection(name: String, url: String?, token: String?) {
        guard withRemotes({ $0[name.lowercased()].map { !$0.isTombstone } ?? false }) else { return }
        updateRemote(name: name) { record in
            guard !record.isTombstone, !record.host.isEmpty else { return }
            record.mobileUrl = url
            record.mobileToken = token
        }
    }

    func removeRemote(name: String) {
        updateRemote(name: name) { record in
            record.deleted = true
            record.host = ""
            record.texoHome = nil
            record.texoBin = nil
            record.relayName = nil
            record.sshHost = nil
            record.sshUser = nil
            record.sshPort = nil
            record.desktop = nil
            record.workspaceCompression = nil
            record.workspaceOperationCompression = nil
            record.mobileUrl = nil
            record.mobileToken = nil
        }
    }

    ///
    ///
    ///
    func publishSelf(name: String, texoBin: String, relayName: String? = nil) {
        let host = SSHTarget.selfHost()
        let resolved = SSHTarget.resolve(host)
        publishSelf(name: name, texoBin: texoBin, relayName: relayName,
                    endpoint: .init(target: host, resolved: resolved))
    }

    /// Pure projection of an already discovered endpoint; safe for a UI owner.
    func publishSelf(name: String, texoBin: String, relayName: String? = nil,
                     endpoint: SSHTarget.LocalEndpoint) {
        let short = relayName ?? SSHTarget.sanitize(name: name)
        let host = endpoint.target
        let resolved = endpoint.resolved
        putRemote(
            SyncedRemote(
                name: short, host: host, texoHome: nil, auto: false,
                sshHost: resolved?.host ?? host.split(separator: "@").last.map(String.init),
                sshUser: resolved?.user ?? (host.contains("@") ? String(host.split(separator: "@")[0]) : nil),
                sshPort: resolved?.port,
                texoBin: texoBin, relayName: relayName, desktop: true, workspaceCompression: true, workspaceOperationCompression: true,
                machineName: name
            )
        )
    }

    ///
    func setRemoteDisplayName(name: String, displayName: String?, connection: Remote? = nil) {
        let label = nonemptyRemoteName(displayName)
        let key = name.lowercased()
        // Reconcile legacy duplicate rename fields as one local transaction and
        // publish the cleared fields to peers along with the canonical rename.
        beginPublication()
        defer { endPublication() }
        let all = withRemotes { $0 }
        let records = all.filter { !$0.value.isTombstone }
        let target: String
        if let connection, connection.isRelay {
            let relay = String(connection.host.dropFirst("relay:".count)).lowercased()
            if let direct = records[key], direct.accountTarget == relay, direct.hasLegacyCollision(in: records) {
                target = key
            } else {
                target = relay
            }
        } else {
            target = records[key]?.labelTarget(in: records) ?? key
        }
        let group = RemoteRecord.ordered(records.values.filter {
            $0.labelTarget(in: records) == target
        }, for: target)
        if let owner = group.first {
            updateRemote(name: owner.name) { $0.displayName = label }
            for alias in group.dropFirst() where alias.displayName != nil {
                updateRemote(name: alias.name) { $0.displayName = nil }
            }
        } else if let connection, connection.isRelay, let label {
            // A local-only route may share its alias with a different vault
            // connection. Leave that record intact and use the stable target.
            let newKey = all[key] == nil ? key : target
            guard all[newKey] == nil else { return }
            putRemote(SyncedRemote(name: newKey, host: connection.host, texoHome: connection.texoHome,
                auto: connection.auto, texoBin: connection.texoBin, relayName: target, displayName: label))
        } else if all[key] == nil, connection == nil, let label {
            updateRemote(name: name) { $0.displayName = label }
        }
    }

    func remoteLabels() -> [String: String] {
        withRemotes { remotes in
            let active = remotes.filter { !$0.value.isTombstone }
            let groups = Dictionary(grouping: active.values) { $0.labelTarget(in: active) }
            var out: [String: String] = [:]
            for (target, records) in groups {
                let ordered = RemoteRecord.ordered(records, for: target)
                let rename = ordered.lazy.compactMap { nonemptyRemoteName($0.displayName) }.first
                let hostname = ordered.lazy.compactMap { nonemptyRemoteName($0.machineName) }.first
                for record in ordered {
                    let key = record.name.lowercased()
                    let label = rename ?? nonemptyRemoteName(record.machineName) ?? hostname
                    out[key] = label
                    if record.hasLegacyCollision(in: active) {
                        out[key + "@relay:" + record.accountTarget] = label ?? record.name
                    }
                }
                // Keep transport targets distinct from connection keys when aliases collide.
                let collides = active[target].map { $0.labelTarget(in: active) != target } ?? false
                out["relay:" + target] = rename ?? hostname ?? (collides ? target : nil)
                if active[target] == nil { out[target] = rename ?? hostname }
            }
            return out
        }
    }

    func label(forRemote name: String) -> String? {
        let snapshot = readSnapshot
        return snapshot.remoteLabels[name.lowercased()] ?? snapshot.remotes.first {
            $0.name.caseInsensitiveCompare(name) == .orderedSame
        }?.name
    }

    func seedRemotes(from existing: [SyncedRemote]) {
        let empty = withRemotes { $0.isEmpty }
        guard empty, !existing.isEmpty else { return }
        for remote in existing { putRemote(remote) }
    }
}


///
///
///
///
///
///
struct TaskRecord: Codable, Equatable {
    var kind: String = VaultEnvelope.task
    var machine: String
    var session: String
    var machineName: String
    var task: String
    var cwd: String
    var updatedAt: Double?
    var deleted: Bool?

    static func canonical(machine: String, session: String) -> String {
        "task-record\n\(machine.lowercased())\n\(session)"
    }

    var canonical: String { Self.canonical(machine: machine, session: session) }
    var isTombstone: Bool { deleted == true }
    var time: Double { updatedAt ?? 0 }

    static func merge(_ a: TaskRecord, _ b: TaskRecord) -> TaskRecord {
        a.time > b.time || a.time == b.time && replicaOrdered(a, b) ? a : b
    }
}

public struct SyncedTask: Equatable, Sendable, Identifiable {
    public var machine: String
    public var machineName: String
    public var session: String
    public var task: String
    public var cwd: String

    public var id: String { "\(machine)/\(session)" }

    public init(machine: String, machineName: String, session: String, task: String, cwd: String) {
        self.machine = machine
        self.machineName = machineName
        self.session = session
        self.task = task
        self.cwd = cwd
    }
}

public extension WebCredentialVault {
    func syncedTasks(excluding machine: String) -> [SyncedTask] {
        withTasks { tasks in
            tasks.values
                .filter { !$0.isTombstone && $0.machine.lowercased() != machine.lowercased() }
                .sorted { $0.time > $1.time }
                .map {
                    SyncedTask(
                        machine: $0.machine, machineName: $0.machineName,
                        session: $0.session, task: $0.task, cwd: $0.cwd
                    )
                }
        }
    }

    ///
    ///
    func publishTasks(_ current: [SyncedTask], from machine: String) {
        beginPublication()
        defer { endPublication() }
        let mine = withTasks { tasks in
            tasks.values.filter { $0.machine.lowercased() == machine.lowercased() }
        }
        let live = Set(current.map(\.session))

        for task in current {
            updateTask(machine: machine, session: task.session) { record in
                record.machine = machine
                record.session = task.session
                record.machineName = task.machineName
                record.task = task.task
                record.cwd = task.cwd
                record.deleted = nil
            }
        }
        for stale in mine where !live.contains(stale.session) && !stale.isTombstone {
            updateTask(machine: machine, session: stale.session) { record in
                record.deleted = true
                record.task = ""
                record.cwd = ""
            }
        }
    }
}


///
///
///
///
struct TabRecord: Codable, Equatable {
    var onHost: Bool? = nil
    var kind: String = VaultEnvelope.tab
    var machine: String
    var session: String
    var machineName: String
    var url: String
    var title: String
    var updatedAt: Double?
    var deleted: Bool?

    static func canonical(machine: String, session: String) -> String {
        "tab-record\n\(machine.lowercased())\n\(session)"
    }

    var canonical: String { Self.canonical(machine: machine, session: session) }
    var isTombstone: Bool { deleted == true }
    var time: Double { updatedAt ?? 0 }

    static func merge(_ a: TabRecord, _ b: TabRecord) -> TabRecord {
        a.time > b.time || a.time == b.time && replicaOrdered(a, b) ? a : b
    }
}

///
///
///
///
///
///
struct SidebarRecord: Codable, Equatable {
    var kind: String = VaultEnvelope.sidebar
    var machine: String
    var machineName: String
    var workspace: String
    var workspaceName: String
    var current: Bool?
    var order: Int?
    var nodes: [Node]
    var updatedAt: Double?
    var deleted: Bool?

    struct Node: Codable, Equatable {
        var k: String
        var id: String
        var n: String
        var d: Int
        var c: Bool?
        var cnt: Int?
        var r: Int?
        var kd: String?
        var u: String?
        var a: Bool?
        var onHost: Bool? = nil
        var parent: String? = nil
    }

    static func canonical(machine: String, workspace: String) -> String {
        "sidebar-record\n\(machine.lowercased())\n\(workspace)"
    }

    var canonical: String { Self.canonical(machine: machine, workspace: workspace) }
    var isTombstone: Bool { deleted == true }
    var time: Double { updatedAt ?? 0 }

    static func merge(_ a: SidebarRecord, _ b: SidebarRecord) -> SidebarRecord {
        a.time > b.time || a.time == b.time && replicaOrdered(a, b) ? a : b
    }
}

public struct SyncedSidebar: Equatable, Sendable, Identifiable {
    public var machine: String
    public var machineName: String
    public var workspace: String
    public var workspaceName: String
    public var current: Bool
    public var order: Int?
    public var nodes: [Node]

    public struct Node: Equatable, Sendable {
        public var isFolder: Bool
        public var id: String
        public var name: String
        public var depth: Int
        public var collapsed: Bool
        public var count: Int
        public var rank: Int
        public var kind: String
        public var url: String
        public var archived: Bool
        public var parent: String? = nil
        public var onHost: Bool

        public init(
            isFolder: Bool, id: String, name: String, depth: Int, collapsed: Bool = false,
            count: Int = 0, rank: Int = 3, kind: String = "", url: String = "",
            archived: Bool = false, onHost: Bool = false, parent: String? = nil
        ) {
            self.isFolder = isFolder
            self.id = id
            self.name = name
            self.depth = depth
            self.collapsed = collapsed
            self.count = count
            self.rank = rank
            self.kind = kind
            self.url = url
            self.archived = archived
            self.parent = parent
            self.onHost = onHost
        }
    }

    public var id: String { "\(machine)/\(workspace)" }

    public init(
        machine: String, machineName: String, workspace: String, workspaceName: String,
        current: Bool, order: Int? = nil, nodes: [Node]
    ) {
        self.machine = machine
        self.machineName = machineName
        self.workspace = workspace
        self.workspaceName = workspaceName
        self.current = current
        self.order = order
        self.nodes = nodes
    }
}

public struct SyncedTab: Equatable, Sendable, Identifiable {
    public var onHost: Bool
    public var machine: String
    public var machineName: String
    public var session: String
    public var url: String
    public var title: String

    public var id: String { "\(machine)/\(session)" }

    public init(
        machine: String, machineName: String, session: String, url: String, title: String, onHost: Bool = false
    ) {
        self.machine = machine
        self.machineName = machineName
        self.session = session
        self.url = url
        self.title = title
        self.onHost = onHost
    }
}

public extension WebCredentialVault {
    /// Hold one ownership boundary across the captured lists so rekey/account
    /// configuration cannot split them. Keep the existing per-list fsync rules.
    internal func publishLocalSnapshot(_ snapshot: SyncLocalPublisher.Snapshot,
                                      isCurrent: () -> Bool) -> Bool {
        persistenceLock.lock()
        defer { persistenceLock.unlock() }
        guard isCurrent() else { return false }
        let machine = snapshot.machine.lowercased()
        var cached = localPublicationCache[machine] ?? CachedLocalPublication(key: changeVersions.key)
        if cached.key != changeVersions.key { cached = CachedLocalPublication(key: changeVersions.key) }
        let failures = persistenceFailures
        // A remote edit, rekey or failed save must never be hidden by reuse.
        if let tasks = snapshot.tasks,
           persistencePending || cached.tasksRevision != changeVersions.tasks || cached.tasks != tasks {
            publicationPasses += 1; publishTasks(tasks, from: snapshot.machine)
        }
        if let tabs = snapshot.tabs,
           persistencePending || cached.tabsRevision != changeVersions.tabs || cached.tabs != tabs {
            publicationPasses += 1; publishTabs(tabs, from: snapshot.machine)
        }
        if let sidebars = snapshot.sidebars,
           persistencePending || cached.sidebarsRevision != changeVersions.sidebars || cached.sidebars != sidebars {
            publicationPasses += 1; publishSidebars(sidebars, from: snapshot.machine)
        }
        // Existing in-memory records may already match after an earlier failed save.
        // Retry that durable write once on a later publication, not in a failure loop.
        if persistencePending && persistenceFailures == failures { _ = persist() }
        if keys != nil, !readOnly, !persistencePending {
            if let tasks = snapshot.tasks { cached.tasks = tasks; cached.tasksRevision = changeVersions.tasks }
            if let tabs = snapshot.tabs { cached.tabs = tabs; cached.tabsRevision = changeVersions.tabs }
            if let sidebars = snapshot.sidebars { cached.sidebars = sidebars; cached.sidebarsRevision = changeVersions.sidebars }
            localPublicationCache[machine] = cached
        }
        return true
    }

    func syncedTabs(excluding machine: String) -> [SyncedTab] {
        withTabs { tabs in
            tabs.values
                .filter { !$0.isTombstone && $0.machine.lowercased() != machine.lowercased() }
                .sorted { $0.time > $1.time }
                .map {
                    SyncedTab(
                        machine: $0.machine, machineName: $0.machineName,
                        session: $0.session, url: $0.url, title: $0.title, onHost: $0.onHost ?? false
                    )
                }
        }
    }

    func syncedSidebars(excluding machine: String) -> [SyncedSidebar] {
        withSidebars { sidebars in
            sidebars.values
                .filter { !$0.isTombstone && $0.machine.lowercased() != machine.lowercased() }
                .sorted {
                    ($0.machineName, $0.order ?? .max, $0.workspaceName)
                        < ($1.machineName, $1.order ?? .max, $1.workspaceName)
                }
                .map { record in
                    SyncedSidebar(
                        machine: record.machine, machineName: record.machineName,
                        workspace: record.workspace, workspaceName: record.workspaceName,
                        current: record.current ?? false, order: record.order,
                        nodes: record.nodes.map {
                            SyncedSidebar.Node(
                                isFolder: $0.k == "f", id: $0.id, name: $0.n, depth: $0.d,
                                collapsed: $0.c ?? false, count: $0.cnt ?? 0, rank: $0.r ?? 3,
                                kind: $0.kd ?? "", url: $0.u ?? "", archived: $0.a ?? false, onHost: $0.onHost ?? false, parent: $0.parent
                            )
                        }
                    )
                }
        }
    }

    ///
    func publishSidebars(_ current: [SyncedSidebar], from machine: String) {
        beginPublication()
        defer { endPublication() }
        let mine = withSidebars { sidebars in
            sidebars.values.filter { $0.machine.lowercased() == machine.lowercased() }
        }
        let live = Set(current.map(\.workspace))

        for tree in current {
            updateSidebar(machine: machine, workspace: tree.workspace) { record in
                record.machine = machine
                record.workspace = tree.workspace
                record.machineName = tree.machineName
                record.workspaceName = tree.workspaceName
                record.current = tree.current ? true : nil
                record.order = tree.order
                record.nodes = tree.nodes.map {
                    SidebarRecord.Node(
                        k: $0.isFolder ? "f" : "s", id: $0.id, n: $0.name, d: $0.depth,
                        c: $0.collapsed ? true : nil,
                        cnt: $0.count > 0 ? $0.count : nil,
                        r: $0.isFolder ? nil : $0.rank,
                        kd: $0.kind.isEmpty ? nil : $0.kind,
                        u: $0.url.isEmpty ? nil : $0.url,
                        a: $0.archived ? true : nil, onHost: $0.onHost ? true : nil, parent: $0.parent
                    )
                }
                record.deleted = nil
            }
        }
        for stale in mine where !live.contains(stale.workspace) && !stale.isTombstone {
            updateSidebar(machine: machine, workspace: stale.workspace) { record in
                record.deleted = true
                record.nodes = []
                record.workspaceName = ""
                record.order = nil
            }
        }
    }

    ///
    func publishTabs(_ current: [SyncedTab], from machine: String) {
        beginPublication()
        defer { endPublication() }
        let mine = withTabs { tabs in
            tabs.values.filter { $0.machine.lowercased() == machine.lowercased() }
        }
        let live = Set(current.map(\.session))

        for tab in current {
            updateTab(machine: machine, session: tab.session) { record in
                record.machine = machine
                record.session = tab.session
                record.machineName = tab.machineName
                record.onHost = tab.onHost ? true : nil
                record.url = tab.url
                record.title = tab.title
                record.deleted = nil
            }
        }
        for stale in mine where !live.contains(stale.session) && !stale.isTombstone {
            updateTab(machine: machine, session: stale.session) { record in
                record.deleted = true
                record.url = ""
                record.title = ""
            }
        }
    }
}
