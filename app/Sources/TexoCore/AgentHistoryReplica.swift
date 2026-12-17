import CryptoKit
import Darwin
import Foundation

/// A page covers [lower, upper). A missing interval is never a deletion and
/// cannot be acknowledged by advancing the latest cursor.
public struct AgentHistoryPage: Codable, Equatable, Sendable {
    public var epoch: String
    public var sequence: UInt64
    public var lower: UInt64
    public var upper: UInt64
    public var frames: [String]

    /// Keep cache installation and index selection on the same generation order.
    public static func isNewerEpoch(_ candidate: String, than current: String) -> Bool {
        if let left = candidate.split(separator: "-").first.flatMap({ UInt64($0, radix: 16) }),
           let right = current.split(separator: "-").first.flatMap({ UInt64($0, radix: 16) }), left != right { return left > right }
        return candidate > current
    }

    public func historyEnvelope(before: UInt64, at sequence: UInt64, gapUntil: UInt64? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: historyObject(before: before, at: sequence, gapUntil: gapUntil))
    }

    /// The transcript consumes the decoded events directly, without a JSON round trip.
    public func historyObject(before: UInt64, at sequence: UInt64, gapUntil: UInt64? = nil) throws -> [String: Any] {
        var events: [[String: Any]] = []
        for frame in frames {
            guard let value = try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any] else { continue }
            events += value["events"] as? [[String: Any]] ?? []
        }
        if let gapUntil, upper < gapUntil {
            events.append(["type": "notice", "seq": upper, "message": L10n.tr("Some history has not synced. Connect to the origin machine to retrieve it.")])
        }
        return [
            "type": "panel_history", "version": 1, "epoch": epoch,
            "sequence": sequence, "before": lower == 0 ? NSNull() : NSNumber(value: lower),
            "events": events, "state": [], "cached_upper": before,
        ]
    }
}

public struct AgentHistoryChanges: Codable, Sendable {
    public struct Item: Codable, Sendable { public var id: String; public var blob: String }
    public var cursor: Int64; public var has_more: Bool; public var items: [Item]; public var legacy_blob: String?
}
public protocol AgentHistoryRemote: Sendable {
    var deviceOnly: Bool { get }
    func synchronize() async throws
    var incremental: Bool { get }
    func changes(_ id: String, after: Int64, legacy: Bool) async throws -> AgentHistoryChanges
    func putDescriptor(_ head: String, id: String, blob: Data, objects: [String], supersedes: [String]) async throws
    func head(_ id: String) async throws -> (Int, Data?)
    func putHead(_ id: String, version: Int, blob: Data, objects: [String]) async throws -> Int
    func object(_ id: String) async throws -> Data?
    func putObject(_ id: String, blob: Data) async throws
    func prepareObject(_ id: String, bytes: Int) async throws -> Bool
}

public extension AgentHistoryRemote {
    var deviceOnly: Bool { false }
    func synchronize() async throws {}
    func prepareObject(_ id: String, bytes: Int) async throws -> Bool { false }
    var incremental: Bool { false }
    func changes(_ id: String, after: Int64, legacy: Bool) async throws -> AgentHistoryChanges { throw AgentHistoryReplica.Failure.unavailable }
    func putDescriptor(_ head: String, id: String, blob: Data, objects: [String], supersedes: [String]) async throws { throw AgentHistoryReplica.Failure.unavailable }
}

public struct SyncAgentHistoryRemote: AgentHistoryRemote {
    let client: SyncClient
    let token: String
    public init(client: SyncClient, token: String) { self.client = client; self.token = token }
    public var incremental: Bool { true }
    public func changes(_ id: String, after: Int64, legacy: Bool) async throws -> AgentHistoryChanges {
        try await client.historyChanges(token: token, id: id, after: after, legacy: legacy)
    }
    public func putDescriptor(_ head: String, id: String, blob: Data, objects: [String], supersedes: [String]) async throws {
        try await client.putHistoryDescriptor(token: token, head: head, id: id, blob: blob, objects: objects, supersedes: supersedes)
    }
    public func head(_ id: String) async throws -> (Int, Data?) { try await client.historyHead(token: token, id: id) }
    public func putHead(_ id: String, version: Int, blob: Data, objects: [String]) async throws -> Int {
        try await client.putHistoryHead(token: token, id: id, version: version, blob: blob, objects: objects)
    }
    public func object(_ id: String) async throws -> Data? { try await client.historyObject(token: token, id: id) }
    public func putObject(_ id: String, blob: Data) async throws { try await client.putHistoryObject(token: token, id: id, blob: blob) }
    public func prepareObject(_ id: String, bytes: Int) async throws -> Bool {
        try await client.prepareHistoryObject(token: token, id: id, bytes: bytes)
    }
}

/// Independent from the small CAS vault and from evictable UI caches. Only
/// authenticated manifests refer to chunks; incomplete transfers publish nothing.
public actor AgentHistoryReplica {
    /// Limits derived append state, never durable history. Keep the old global
    /// chunk-reference ceiling while allowing more concurrently active tails.
    public struct LiveCacheLimits: Sendable {
        public static let standard = Self(pages: 32)
        let pages: Int
        let chunkReferences: Int
        public init(pages: Int, chunkReferences: Int = 4096) {
            self.pages = min(32, max(0, pages))
            self.chunkReferences = min(4096, max(0, chunkReferences))
        }
    }
    struct LiveCacheStatistics: Sendable {
        var hits = 0
        var absent = 0
        var pageChanged = 0
        var chunksChanged = 0
        var unavailableChunks = 0
        var evictions = 0
        var admissionSkips = 0
    }
    public struct Receipt: Sendable {
        public let envelope: Data
        public let after: UInt64?
        public let before: UInt64?
        public init(envelope: Data, after: UInt64? = nil, before: UInt64? = nil) {
            self.envelope = envelope; self.after = after; self.before = before
        }
    }
    public func recordBatch(identity: String, receipts: [Receipt]) throws {
        var pending: [String: Any]?
        var firstAfter: UInt64?
        func commit() throws {
            if let pending {
                try recordDecoded(identity: identity, envelope: try JSONSerialization.data(withJSONObject: pending), value: pending, after: firstAfter)
            }
            pending = nil
        }
        for receipt in receipts {
            let value = try JSONSerialization.jsonObject(with: receipt.envelope) as? [String: Any] ?? [:]
            if value["type"] as? String == "panel_delta" {
                if let old = pending, old["epoch"] as? String == value["epoch"] as? String,
                   (old["sequence"] as? NSNumber)?.uint64Value == receipt.after {
                    pending?["events"] = (old["events"] as? [[String: Any]] ?? []) + (value["events"] as? [[String: Any]] ?? [])
                    pending?["sequence"] = value["sequence"]
                } else { try commit(); pending = value; firstAfter = receipt.after }
            } else {
                try commit()
                try recordDecoded(identity: identity, envelope: receipt.envelope, value: value, after: receipt.after, requestedBefore: receipt.before)
            }
        }
        try commit()
    }
    struct PageRef: Codable, Equatable, Sendable {
        var epoch: String
        var sequence: UInt64
        var lower: UInt64
        var upper: UInt64
        var chunks: [String]
        var digest: String
        var frameCount: Int?
    }
    struct Index: Codable, Equatable, Sendable {
        var version = 1
        var identity: String
        var latest: PageRef?
        var pages: [PageRef] = []
    }
    struct Local: Codable { var version: Int; var blob: Data; var pending: Bool }
    private let indexKey: SymmetricKey
    private let entryKey: SymmetricKey
    private let directory: URL
    private let localCacheRoot: URL
    private let remote: (any AgentHistoryRemote)?
    private let retainsHistory: @Sendable (String) -> Bool
    private var stopped = false
    private var fetchingPages: [UUID: (identity: String, ref: PageRef)] = [:]
    private var flushing = Set<String>()
    private var saves = 0
    private struct ChunkStamp: Equatable {
        let path: String
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modified: timespec
        let changed: timespec
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path == rhs.path && lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
                && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
                && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
        }
    }
    private struct LivePage {
        var ref: PageRef
        var appender: HistoryPageAppender
        var stamps: [ChunkStamp]
        var used: UInt64
    }
    // Derived only from authenticated, durable pages. At most 32 <=256 KiB
    // tails (8 MiB), with <=1,024 chunk refs per page and <=4,096 in total.
    // The tail allowance is not a measurement of the entire cache's heap size.
    private let liveCacheLimits: LiveCacheLimits
    private var livePages: [String: LivePage] = [:]
    private var pageUse: UInt64 = 0
    private(set) var liveCacheStatistics = LiveCacheStatistics()
    var liveCacheUsage: (pages: Int, chunkReferences: Int) {
        (livePages.count, livePages.values.reduce(0) { $0 + $1.ref.chunks.count })
    }
    private(set) var historyPageDecodes = 0
    private(set) var historyFramesEncoded = 0
    private struct UploadRetry: Codable {
        var failures: Int
        var not_before_ms: Int64
    }
    private let now: @Sendable () -> Date
    private var uploadRetry: UploadRetry?
    private var retryLoaded = false
    private var peerJournal: HistoryPeerJournal?
    private var peerSeeded = false
    private struct FileStamp: Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modified: timespec
        let changed: timespec
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
                && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
                && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
        }
    }
    private var indexedHeads: Set<String>?
    private var headFileStamps: [String: FileStamp] = [:]
    private var verifiedDescriptors: [String: (stamp: FileStamp, digest: String)] = [:]
    private var verifiedChunks: [String: (chunk: String, stamp: FileStamp, used: UInt64)] = [:]
    private var verifiedChunkUse: UInt64 = 0
    private static let verifiedChunkLimit = 512
    private var pendingHeads = Set<String>()
    private var peerDirtyHeads = Set<String>()
    private var missingChunkHeads: [String: Set<String>] = [:]
    private var headMissingChunks: [String: Set<String>] = [:]
    private var nextHeadReconcile = Date.distantPast
    private var pruneWindow = PruneWindow()
    private var pruneChunks = Set<String>()
    private var pruneDescriptors = Set<String>()
    private var nextPruneSweep = Date.distantPast
    private var pruneCache: [String: PrunedHead] = [:]
    static let pruneSweepInterval: TimeInterval = 6 * 60 * 60

    private struct PrunedHead {
        var mtime: Date?
        var size: Int?
        var identity: String
        var chunks: [String]
        var descriptors: [String]
        func matches(mtime: Date?, size: Int?) -> Bool {
            self.mtime == mtime && self.size == size
        }
    }
    private var headDirectoryStamp: Date?
    private var scheduledFlush: Task<Void, Never>?
    private var scheduledIdentities = Set<String>()
    private(set) var directoryScans = 0
    private(set) var publishedHeadChecks = 0
    private(set) var scheduledFlushRounds = 0
    public nonisolated let scope: String
    private static let chunkBytes = HistoryPageAppender.chunkBytes
    private static let chunkAAD = Data("agent-history-chunk\nv1".utf8)

    public init(key: SymmetricKey, directory: URL, account: String, remote: (any AgentHistoryRemote)? = nil,
                now: @escaping @Sendable () -> Date = { Date() }, liveCacheLimits: LiveCacheLimits = .standard,
                retainsHistory: @escaping @Sendable (String) -> Bool = { _ in true }) {
        let salt = Data("coai-context/agent-history/v1".utf8)
        indexKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Data("index".utf8), outputByteCount: 32)
        entryKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Data("entry".utf8), outputByteCount: 32)
        scope = Self.hex(Data(HMAC<SHA256>.authenticationCode(for: Data(account.utf8), using: indexKey)))
        self.directory = directory.appendingPathComponent(scope)
        localCacheRoot = directory
        self.remote = remote
        self.now = now
        self.liveCacheLimits = liveCacheLimits
        self.retainsHistory = retainsHistory
    }
    public func stop() {
        stopped = true
        scheduledFlush?.cancel(); scheduledFlush = nil
        scheduledIdentities.removeAll()
        livePages.removeAll()
        verifiedChunks.removeAll()
        verifiedDescriptors.removeAll()
        headFileStamps.removeAll()
    }

    /// One timer per account, bounded from the first change (continuous output
    /// cannot postpone it forever). Durable pending bits survive stop/restart.
    public func scheduleFlush(identity: String) {
        guard !stopped, remote != nil else { return }
        scheduledIdentities.insert(identity)
        guard scheduledFlush == nil else { return }
        scheduledFlush = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            await self.runScheduledFlush()
        }
    }
    private func runScheduledFlush() async {
        let identities = scheduledIdentities
        scheduledIdentities.removeAll()
        scheduledFlushRounds += 1
        var failed = false
        if remote?.deviceOnly == true {
            do { _ = try publishPeerChanges() }
            catch { failed = true; scheduledIdentities.formUnion(identities) }
        } else {
            for identity in identities {
                guard !stopped, !Task.isCancelled else { return }
                do {
                    try await flush(identity: identity)
                    if try local(identity)?.pending == true { scheduledIdentities.insert(identity) }
                } catch { failed = true; scheduledIdentities.insert(identity) }
            }
        }
        scheduledFlush = nil
        guard !stopped, !scheduledIdentities.isEmpty else { return }
        // Retry work is bounded and shares the account's existing upload backoff.
        let delay = failed ? max(30, uploadRetry.map {
            Double($0.not_before_ms) / 1000 - now().timeIntervalSince1970
        } ?? 30) : 2
        scheduledFlush = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            await self.runScheduledFlush()
        }
    }

    /// Rebuild from durable heads on startup and occasionally reconcile atomic
    /// writes by another process. No directory walk on the per-session hot path.
    private func indexHeadsIfNeeded() throws {
        guard indexedHeads == nil || now() >= nextHeadReconcile else { return }
        let stamp = (try? FileManager.default.attributesOfItem(atPath: directory.path)[.modificationDate]) as? Date
        if indexedHeads != nil, let stamp, stamp == headDirectoryStamp {
            nextHeadReconcile = now().addingTimeInterval(60)
            return
        }
        directoryScans += 1
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { files = [] }
        var heads = Set<String>(), pending = Set<String>()
        var nextStamps: [String: FileStamp] = [:]
        var changedHeads = Set<String>()
        let firstScan = indexedHeads == nil
        for source in files where source.pathExtension == "head" {
            let head = source.deletingPathExtension().lastPathComponent
            heads.insert(head)
            let headStamp = try? statStamp(at: source)
            if let headStamp { nextStamps[head] = headStamp }
            if !firstScan, let headStamp, headFileStamps[head] == headStamp {
                if pendingHeads.contains(head) { pending.insert(head) }
                continue
            }
            let current = try JSONDecoder().decode(Local.self, from: Data(contentsOf: source))
            if current.pending { pending.insert(head) }
            changedHeads.insert(head)
        }
        indexedHeads = heads; pendingHeads = pending
        headFileStamps = nextStamps
        peerDirtyHeads.formIntersection(heads)
        peerDirtyHeads.formUnion(firstScan ? heads : changedHeads)
        headDirectoryStamp = stamp
        nextHeadReconcile = now().addingTimeInterval(60)
    }
    public func flushPending() async throws {
        try indexHeadsIfNeeded()
        if remote?.deviceOnly == true { _ = try publishPeerChanges(); return }
        for headID in pendingHeads {
            guard !stopped else { return }
            let local = try JSONDecoder().decode(Local.self, from: Data(contentsOf: file(headID + ".head")))
            guard local.pending else { continue }
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: local.blob), using: entryKey, authenticating: Data(headID.utf8))
            let index = try JSONDecoder().decode(Index.self, from: plain)
            guard id(index.identity) == headID else { throw Failure.invalid }
            try await flush(identity: index.identity)
        }
    }
    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    private static func digest(_ data: Data) -> String { hex(Data(SHA256.hash(data: data))) }
    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private nonisolated func id(_ identity: String) -> String {
        Self.hex(Data(HMAC<SHA256>.authenticationCode(for: Data("agent-history\nv1\n\(identity)".utf8), using: indexKey)))
    }
    private nonisolated func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
    private func write(_ data: Data, _ name: String) throws {
        try HistoryPeerJournal.write(data, to: file(name))
        if name.hasSuffix(".head") {
            let head = String(name.dropLast(5))
            indexedHeads?.insert(head)
            peerDirtyHeads.insert(head)
            if let stamp = try? statStamp(at: file(name)) {
                headFileStamps[head] = stamp
            } else {
                headFileStamps.removeValue(forKey: head)
            }
            let local = try JSONDecoder().decode(Local.self, from: data)
            if local.pending { pendingHeads.insert(head) } else { pendingHeads.remove(head) }
        }
    }
    private nonisolated func local(_ identity: String) throws -> Local? {
        guard retainsHistory(identity) else { return nil }
        let path = file(id(identity) + ".head")
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        return try JSONDecoder().decode(Local.self, from: Data(contentsOf: path))
    }
    private nonisolated func open(_ blob: Data, identity: String) throws -> Index {
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Data(id(identity).utf8))
        let value = try JSONDecoder().decode(Index.self, from: plain)
        return try validateIndex(value, identity: identity)
    }
    private nonisolated func validateIndex(_ value: Index, identity: String) throws -> Index {
        guard value.version == 1, value.identity == identity else { throw Failure.invalid }
        guard value.latest == nil || value.pages.contains(value.latest!) else { throw Failure.invalid }
        for ref in value.pages {
            guard !ref.epoch.isEmpty, ref.epoch.utf8.count <= 256, ref.sequence < .max,
                  ref.lower < ref.upper, ref.upper <= ref.sequence + 1,
                  Self.validDigest(ref.digest), !ref.chunks.isEmpty, ref.chunks.count <= 8192,
                  ref.chunks.allSatisfy(Self.validDigest) else { throw Failure.invalid }
        }
        return value
    }
    private func save(_ index: Index, version: Int, pending: Bool) throws {
        guard retainsHistory(index.identity) else { return }
        var index = index
        index.pages = index.pages.filter { page in
            page == index.latest || !index.pages.contains { other in
                other != page && other.epoch == page.epoch && other.sequence >= page.sequence &&
                    other.lower <= page.lower && other.upper >= page.upper &&
                    (other.sequence > page.sequence || other.lower < page.lower || other.upper > page.upper || other.digest < page.digest)
            }
        }
        let plain = try JSONEncoder().encode(index)
        let blob = try AES.GCM.seal(plain, using: entryKey, authenticating: Data(id(index.identity).utf8)).combined!
        try write(try JSONEncoder().encode(Local(version: version, blob: blob, pending: pending)), id(index.identity) + ".head")
        saves += 1
        if saves % 100 == 0 { try? pruneUnusedChunks() }
    }
    private func pruneUnusedChunks() throws {
        let manager = FileManager.default
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        var needed = Set<String>()
        for file in files where file.pathExtension == "head" {
            let headID = file.deletingPathExtension().lastPathComponent
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = values?.contentModificationDate
            let size = values?.fileSize
            if let cached = pruneCache[headID], cached.matches(mtime: mtime, size: size) {
                needed.formUnion(cached.chunks)
                continue
            }
            let local = try JSONDecoder().decode(Local.self, from: Data(contentsOf: file))
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: local.blob), using: entryKey, authenticating: Data(headID.utf8))
            let index = try JSONDecoder().decode(Index.self, from: plain)
            let chunks = index.pages.flatMap(\.chunks)
            needed.formUnion(chunks)
            var descriptors = [String]()
            for ref in index.pages {
                descriptors.append(descriptorName(index.identity, ref: ref, latest: true))
                descriptors.append(descriptorName(index.identity, ref: ref, latest: false))
            }
            pruneCache[headID] = PrunedHead(mtime: mtime, size: size, identity: index.identity, chunks: chunks, descriptors: descriptors)
        }
        for file in files where file.pathExtension == "chunk" && !needed.contains(file.deletingPathExtension().lastPathComponent) {
            let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantFuture
            if modified.timeIntervalSinceNow < -600 {
                try? manager.removeItem(at: file)
                try? manager.removeItem(at: file.deletingPathExtension().appendingPathExtension("uploaded"))
            }
        }
        for file in files where file.pathExtension == "map" {
            if let target = try? String(contentsOf: file, encoding: .utf8),
               target.count == 64, !manager.fileExists(atPath: self.file(target + ".chunk").path) {
                try? manager.removeItem(at: file)
            }
        }
    }
    /// Heads and pending latest pages are the authority for retained ciphertext.
    /// Validate every index before deleting anything; an unreadable index is not absence.
    /// This never changes the original session journal or the workspace lifecycle facts.
    /// Heads and pending latest pages are the authority for retained ciphertext.
    /// Validate every index before deleting anything; an unreadable index is not absence.
    /// This never changes the original session journal or the workspace lifecycle facts.
    ///
    @discardableResult public func pruneInactiveHistories(maxHeads: Int = 4000, budget: TimeInterval = 12) throws -> Int {
        guard !stopped, FileManager.default.fileExists(atPath: directory.path) else { return 0 }
        let manager = FileManager.default
        let heads = Array(Set(try manager.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".head") || $0.hasSuffix(".peer-latest") }
            .map { ($0 as NSString).deletingPathExtension })).sorted()
        let deadline = Date().addingTimeInterval(budget)
        let slice = pruneWindow.take(from: heads, maxCount: maxHeads)
        var removals = [URL]()
        var retiredHeads = Set<String>()
        var lastDone: String?
        for head in slice {
            if lastDone != nil, Date() >= deadline { break }
            try autoreleasepool {
                let manager = FileManager.default
                guard Self.validDigest(head) else { throw Failure.invalid }
                let headFile = file(head + ".head")
                let attributes = try? manager.attributesOfItem(atPath: headFile.path)
                let mtime = attributes?[.modificationDate] as? Date
                let size = (attributes?[.size] as? NSNumber)?.intValue
                if let cached = pruneCache[head], cached.matches(mtime: mtime, size: size) {
                    if retainsHistory(cached.identity) {
                        pruneChunks.formUnion(cached.chunks)
                        pruneDescriptors.formUnion(cached.descriptors)
                    } else {
                        retiredHeads.insert(head); removals.append(headFile)
                        pruneCache.removeValue(forKey: head)
                    }
                    lastDone = head
                    return
                }
                guard let source = [headFile, file(head + ".peer-latest")]
                    .first(where: { manager.fileExists(atPath: $0.path) }) else { lastDone = head; return }
                let data = try Data(contentsOf: source)
                let blob = source.pathExtension == "head" ? try JSONDecoder().decode(Local.self, from: data).blob : data
                let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Data(head.utf8))
                let raw = try JSONDecoder().decode(Index.self, from: plain)
                guard id(raw.identity) == head else { throw Failure.invalid }
                let index = try validateIndex(raw, identity: raw.identity)
                var chunks = [String](), descriptors = [String]()
                for ref in index.pages {
                    chunks.append(contentsOf: ref.chunks)
                    descriptors.append(descriptorName(index.identity, ref: ref, latest: true))
                    descriptors.append(descriptorName(index.identity, ref: ref, latest: false))
                }
                pruneCache[head] = PrunedHead(mtime: mtime, size: size, identity: index.identity,
                                              chunks: chunks, descriptors: descriptors)
                if retainsHistory(index.identity) {
                    pruneChunks.formUnion(chunks)
                    pruneDescriptors.formUnion(descriptors)
                } else {
                    retiredHeads.insert(head)
                    removals.append(source)
                    livePages.removeValue(forKey: index.identity)
                    pruneCache.removeValue(forKey: head)
                }
                lastDone = head
            }
        }
        if let lastDone, lastDone != slice.last { pruneWindow.rewind(to: lastDone) }
        let completedPass = pruneWindow.wrapped && lastDone == slice.last
        for page in fetchingPages.values where retainsHistory(page.identity) {
            pruneChunks.formUnion(page.ref.chunks)
        }
        for head in retiredHeads {
            try journal().update(head: head, desired: [])
            for suffix in ["cursor", "peer-latest"] {
                let url = file(head + "." + suffix)
                if manager.fileExists(atPath: url.path), !removals.contains(url) { removals.append(url) }
            }
        }
        for url in removals where manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
        if !retiredHeads.isEmpty {
            indexedHeads = nil; headDirectoryStamp = nil; nextHeadReconcile = .distantPast
            for head in retiredHeads { headFileStamps.removeValue(forKey: head) }
            pendingHeads.subtract(retiredHeads); peerDirtyHeads.subtract(retiredHeads)
            for head in retiredHeads {
                for chunk in headMissingChunks.removeValue(forKey: head) ?? [] {
                    missingChunkHeads[chunk]?.remove(head)
                    if missingChunkHeads[chunk]?.isEmpty == true { missingChunkHeads.removeValue(forKey: chunk) }
                }
            }
            // Advance peer catalogs before dropping superseded descriptor files.
            _ = try publishPeerChanges()
        }
        var deleted = removals.count
        if completedPass, !retiredHeads.isEmpty || Date() >= nextPruneSweep {
            let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let objects = directory.appendingPathComponent("cloud-archive/objects")
            let archived = manager.fileExists(atPath: objects.path)
                ? try manager.contentsOfDirectory(at: objects, includingPropertiesForKeys: nil) : []
            for url in files + archived where manager.fileExists(atPath: url.path) {
                let name = url.deletingPathExtension().lastPathComponent
                guard Self.validDigest(name) else { continue }
                let unused: Bool
                switch url.pathExtension {
                case "chunk", "uploaded": unused = !pruneChunks.contains(name)
                case "descriptor", "described": unused = !pruneDescriptors.contains(name)
                case "map":
                    let target = try String(contentsOf: url, encoding: .utf8)
                    unused = Self.validDigest(target) && !pruneChunks.contains(target)
                default: unused = false
                }
                if unused { try manager.removeItem(at: url); deleted += 1 }
            }
            nextPruneSweep = Date().addingTimeInterval(Self.pruneSweepInterval)
        }
        if completedPass {
            pruneChunks.removeAll(); pruneDescriptors.removeAll()
        }
        return deleted
    }

    public enum Failure: Error { case invalid, unavailable, conflict }

    public struct LocalPage: Sendable {
        public let state: String
        public let page: AgentHistoryPage?
        public let revision: String?
        public let gapUntil: UInt64?
    }
    /// A separate operation: page(refresh:false) may still fetch missing chunks.
    /// This path only reads authenticated local files and has no remote calls.
    public func localPage(identity: String, epoch: String? = nil, before: UInt64? = nil,
                          sequence: UInt64? = nil, expectedRevision: String? = nil) -> LocalPage {
        func result(_ state: String, _ page: AgentHistoryPage? = nil, _ revision: String? = nil,
                    _ gap: UInt64? = nil) -> LocalPage { .init(state: state, page: page, revision: revision, gapUntil: gap) }
        guard !stopped, retainsHistory(identity) else { return result("unavailable") }
        guard (try? BrowserVaultOwnership.checkPaths(root:localCacheRoot.path,children:[scope,scope+"/cloud-archive",scope+"/cloud-archive/objects"])) != nil else {return result("unavailable")}
        do {
            guard let bytes = try LocalHistoryFile.read(file(id(identity) + ".head"), limit: 1_048_576) else { return result("missing") }
            let revision = Self.digest(bytes)
            guard expectedRevision == nil || expectedRevision == revision else { return result("changed") }
            let local = try JSONDecoder().decode(Local.self, from: bytes)
            let index = try open(local.blob, identity: identity)
            guard index.pages.count <= 4096 else { return result("too-large") }
            let ref: PageRef?
            if let epoch, let before, let sequence {
                ref = index.pages.filter { $0.epoch == epoch && $0.lower < before && $0.sequence <= sequence }
                    .sorted { a,b in
                        let ac = a.upper >= before, bc = b.upper >= before
                        return ac != bc ? ac : a.upper != b.upper ? a.upper > b.upper : a.lower > b.lower
                    }.first
            } else {
                guard epoch == nil, before == nil, sequence == nil else { return result("corrupt") }
                ref = index.latest ?? index.pages.reduce(nil as PageRef?) { old, candidate in
                    old.map { newer(candidate, than: $0) ? candidate : $0 } ?? candidate
                }
            }
            guard let ref else { return result(before == nil ? "missing" : "partial", nil, revision) }
            guard ref.chunks.count <= 128 else { return result("too-large") }
            // Sum encrypted file sizes before allocating/decrypting a page.
            var paths: [URL] = [], budget = 0
            for chunk in ref.chunks {
                guard let path = chunkFile(chunk) else { return result("partial", nil, revision) }
                guard let bytes = try LocalHistoryFile.byteCount(path, limit: Self.chunkBytes + 28) else {return result("partial",nil,revision)}
                guard bytes <= 4_194_304 - budget else {return result("too-large")}
                budget += bytes; paths.append(path)
            }
            var encrypted: [Data] = [], total = 0
            for (chunk,path) in zip(ref.chunks,paths) {
                guard let blob = try LocalHistoryFile.read(path, limit: min(Self.chunkBytes + 28, 4_194_304 - total)) else {
                    return result("partial", nil, revision)
                }
                total += blob.count
                guard Self.digest(blob) == chunk else { return result("corrupt") }
                encrypted.append(blob)
            }
            var plain = Data()
            for blob in encrypted {
                plain.append(try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Self.chunkAAD))
            }
            guard Self.digest(plain) == ref.digest else { return result("corrupt") }
            let page = try JSONDecoder().decode(AgentHistoryPage.self, from: plain)
            guard page.epoch == ref.epoch, page.sequence == ref.sequence, page.lower == ref.lower,
                  page.upper == ref.upper, page.lower < page.upper else { return result("corrupt") }
            let gap = before.flatMap { page.upper < $0 ? $0 : nil }
            return result(index.latest == nil || page.lower > 0 || gap != nil ? "partial" : "cached", page, revision, gap)
        } catch LocalHistoryFile.Failure.tooLarge { return result("too-large") }
          catch LocalHistoryFile.Failure.unavailable { return result("unavailable") }
          catch LocalHistoryFile.Failure.changed { return result("changed") }
          catch { return result("corrupt") }
    }

    /// Reads the durable latest page directly from disk without queuing behind
    /// background sync or prune work running on the replica actor.
    public nonisolated func cachedLatestSnapshot(identity: String) throws -> AgentHistoryPage? {
        guard let local = try local(identity), let ref = try open(local.blob, identity: identity).latest else { return nil }
        return try readPage(ref)
    }
    public func cachedLatest(identity: String) throws -> AgentHistoryPage? {
        guard let local = try local(identity), let ref = try open(local.blob, identity: identity).latest else { return nil }
        return try read(ref)
    }
    private func read(_ ref: PageRef) throws -> AgentHistoryPage {
        historyPageDecodes += 1
        return try readPage(ref)
    }
    private final class DecryptedChunkSlots: @unchecked Sendable {
        var slots: [Result<Data, Error>?]
        init(count: Int) { self.slots = Array(repeating: nil, count: count) }
    }

    private nonisolated func readPage(_ ref: PageRef) throws -> AgentHistoryPage {
        var paths: [URL] = []
        paths.reserveCapacity(ref.chunks.count)
        for chunk in ref.chunks {
            guard chunk.count == 64, chunk.allSatisfy({ $0.isHexDigit }),
                  let path = chunkFile(chunk) else { throw Failure.unavailable }
            paths.append(path)
        }
        var plain = Data()
        if paths.count < 4 {
            plain.reserveCapacity(min(paths.count * Self.chunkBytes, 4 * 1024 * 1024))
            for (chunk, path) in zip(ref.chunks, paths) {
                guard let blob = try? Data(contentsOf: path), Self.digest(blob) == chunk else { throw Failure.unavailable }
                plain.append(try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Self.chunkAAD))
            }
        } else {
            let chunks = ref.chunks
            let chunkPaths = paths
            let key = entryKey
            let aad = Self.chunkAAD
            let box = DecryptedChunkSlots(count: chunkPaths.count)
            DispatchQueue.concurrentPerform(iterations: chunkPaths.count) { index in
                do {
                    guard let blob = try? Data(contentsOf: chunkPaths[index]), Self.digest(blob) == chunks[index] else {
                        box.slots[index] = .failure(Failure.unavailable)
                        return
                    }
                    let opened = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: key, authenticating: aad)
                    box.slots[index] = .success(opened)
                } catch {
                    box.slots[index] = .failure(error)
                }
            }
            var parts: [Data] = []
            parts.reserveCapacity(paths.count)
            var totalBytes = 0
            for slot in box.slots {
                guard let slot else { throw Failure.unavailable }
                let part = try slot.get()
                totalBytes += part.count
                parts.append(part)
            }
            plain.reserveCapacity(totalBytes)
            for part in parts { plain.append(part) }
        }
        guard Self.digest(plain) == ref.digest else { throw Failure.invalid }
        let page = try JSONDecoder().decode(AgentHistoryPage.self, from: plain)
        guard page.epoch == ref.epoch, page.sequence == ref.sequence,
              page.lower == ref.lower, page.upper == ref.upper, page.lower < page.upper else { throw Failure.invalid }
        return page
    }
    private func statStamp(at path: URL) throws -> FileStamp {
        var value = stat()
        guard stat(path.path, &value) == 0 else { throw Failure.unavailable }
        return FileStamp(device: value.st_dev, inode: value.st_ino, size: value.st_size,
                         modified: value.st_mtimespec, changed: value.st_ctimespec)
    }
    private func fileStamp(at path: URL) throws -> ChunkStamp {
        let s = try statStamp(at: path)
        return ChunkStamp(path: path.path, device: s.device, inode: s.inode, size: s.size,
                          modified: s.modified, changed: s.changed)
    }
    private func rememberVerifiedChunk(mapping: String, chunk: String, path: URL) {
        guard let stamp = try? statStamp(at: path) else { return }
        verifiedChunkUse &+= 1
        verifiedChunks[mapping] = (chunk, stamp, verifiedChunkUse)
        if verifiedChunks.count > Self.verifiedChunkLimit,
           let oldest = verifiedChunks.min(by: { $0.value.used < $1.value.used })?.key {
            verifiedChunks.removeValue(forKey: oldest)
        }
    }
    private func storeChunk(_ bytes: Data) throws -> String {
        let mapping = Self.hex(Data(HMAC<SHA256>.authenticationCode(for: bytes, using: indexKey))) + ".map"
        if let cached = verifiedChunks[mapping],
           let path = chunkFile(cached.chunk),
           (try? statStamp(at: path)) == cached.stamp {
            verifiedChunkUse &+= 1
            verifiedChunks[mapping]?.used = verifiedChunkUse
            return cached.chunk
        }
        verifiedChunks.removeValue(forKey: mapping)
        let previous = (try? String(contentsOf: file(mapping), encoding: .utf8)) ?? ""
        if Self.validDigest(previous), let path = chunkFile(previous), let blob = try? Data(contentsOf: path),
           Self.digest(blob) == previous,
           (try? AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Self.chunkAAD)) == bytes {
            rememberVerifiedChunk(mapping: mapping, chunk: previous, path: path)
            return previous
        }
        let blob = try AES.GCM.seal(bytes, using: entryKey, authenticating: Self.chunkAAD).combined!
        let chunk = Self.digest(blob)
        try write(blob, chunk + ".chunk"); try write(Data(chunk.utf8), mapping)
        rememberVerifiedChunk(mapping: mapping, chunk: chunk, path: file(chunk + ".chunk"))
        return chunk
    }
    private func stamps(_ ref: PageRef) throws -> [ChunkStamp] {
        try ref.chunks.map { chunk in
            guard let path = chunkFile(chunk) else { throw Failure.unavailable }
            return try fileStamp(at: path)
        }
    }
    private func appender(_ page: AgentHistoryPage) throws -> HistoryPageAppender {
        historyFramesEncoded += page.frames.count
        return try HistoryPageAppender(page: page, store: storeChunk)
    }
    private func appender(identity: String, ref: PageRef) throws -> (HistoryPageAppender, [ChunkStamp]) {
        let before: [ChunkStamp]
        do { before = try stamps(ref) }
        catch {
            liveCacheStatistics.unavailableChunks += 1
            livePages.removeValue(forKey: identity)
            throw error
        }
        if let cached = livePages[identity] {
            if cached.ref != ref { liveCacheStatistics.pageChanged += 1 }
            else if before != cached.stamps { liveCacheStatistics.chunksChanged += 1 }
            else {
                liveCacheStatistics.hits += 1
                return (cached.appender, before)
            }
        } else {
            liveCacheStatistics.absent += 1
        }
        livePages.removeValue(forKey: identity)
        // A changed/deleted/replaced chunk must be authenticated again. Do not
        // adopt stamps from a file replaced while authentication was in flight.
        let page = try read(ref)
        guard try stamps(ref) == before else { throw Failure.unavailable }
        return (try appender(page), before)
    }
    private func cache(_ appender: HistoryPageAppender, identity: String, ref: PageRef, stamps: [ChunkStamp]) {
        guard liveCacheLimits.pages > 0, ref.chunks.count <= 1024,
              ref.chunks.count <= liveCacheLimits.chunkReferences else {
            liveCacheStatistics.admissionSkips += 1
            livePages.removeValue(forKey: identity); return
        }
        pageUse &+= 1
        livePages[identity] = LivePage(ref: ref, appender: appender, stamps: stamps, used: pageUse)
        while livePages.count > liveCacheLimits.pages || liveCacheUsage.chunkReferences > liveCacheLimits.chunkReferences {
            guard let oldest = livePages.min(by: { $0.value.used < $1.value.used })?.key else { break }
            livePages.removeValue(forKey: oldest)
            liveCacheStatistics.evictions += 1
        }
    }
    /// Record only a successfully decoded and accepted live envelope. Older pages
    /// remain independently addressable when a fresh snapshot jumps over a gap.
    public func record(identity: String, envelope: Data, after: UInt64? = nil, requestedBefore: UInt64? = nil) throws {
        guard retainsHistory(identity) else { return }
        guard !stopped, let value = try JSONSerialization.jsonObject(with: envelope) as? [String: Any] else { throw Failure.invalid }
        try recordDecoded(identity: identity, envelope: envelope, value: value, after: after, requestedBefore: requestedBefore)
    }
    private func recordDecoded(identity: String, envelope: Data, value: [String: Any], after: UInt64? = nil, requestedBefore: UInt64? = nil) throws {
        guard retainsHistory(identity) else { return }
        guard !stopped,
              let epoch = value["epoch"] as? String, let sequence = (value["sequence"] as? NSNumber)?.uint64Value,
              sequence < UInt64.max, let frame = String(data: envelope, encoding: .utf8) else { throw Failure.invalid }
        let saved = try local(identity)
        var index = try saved.map { try open($0.blob, identity: identity) } ?? Index(identity: identity)
        let type = value["type"] as? String
        let lower = (value["before"] as? NSNumber)?.uint64Value ?? 0
        var normalizedFrame = frame
        var page: HistoryPageAppender
        var authenticated: [ChunkStamp] = []
        if type == "panel_delta" {
            guard let latest = index.latest, latest.epoch == epoch else { throw Failure.invalid }
            if sequence <= latest.sequence { return }
            guard let after, after <= latest.sequence else { throw Failure.invalid }
            if after < latest.sequence {
                var delta = value
                delta["events"] = (value["events"] as? [[String: Any]] ?? []).filter { (($0["seq"] as? NSNumber)?.uint64Value ?? 0) > latest.sequence }
                normalizedFrame = String(decoding: try JSONSerialization.data(withJSONObject: delta), as: UTF8.self)
            }
            (page, authenticated) = try appender(identity: identity, ref: latest)
            try page.appendFrame(normalizedFrame, store: storeChunk); historyFramesEncoded += 1
            page.sequence = sequence; page.upper = sequence + 1
            index.pages.removeAll { $0 == latest }
        } else if type == "panel_snapshot" || type == "panel_history" {
            let upper = requestedBefore ?? (sequence + 1)
            guard lower < upper, type != "panel_history" || requestedBefore != nil else { throw Failure.invalid }
            // Fast no-op check: if an identical durable single-frame page already exists
            // on disk with all its chunks present, skip all AES-GCM sealing and head rewrites.
            let matchingExisting = index.pages.first {
                $0.epoch == epoch && $0.sequence == sequence && $0.lower == lower && $0.upper == upper
                    && ($0.frameCount == nil || $0.frameCount == 1)
                    && $0.chunks.allSatisfy { chunkFile($0) != nil }
            }
            if let existing = matchingExisting {
                let candidateDigest = Self.hex(try HistoryPageAppender.singleFrameDigest(
                    epoch: epoch, lower: lower, sequence: sequence, upper: upper, frame: frame
                ))
                if candidateDigest == existing.digest {
                    if type == "panel_history" || index.latest == existing {
                        return
                    }
                    if index.latest == nil || newer(existing, than: index.latest!) {
                        index.latest = existing
                        try save(index, version: saved?.version ?? 0, pending: true)
                        return
                    }
                }
            }
            page = try appender(AgentHistoryPage(epoch: epoch, sequence: sequence, lower: lower, upper: upper, frames: [frame]))
        } else { return }
        let finished = try page.finish(store: storeChunk)
        let ref = PageRef(epoch: page.epoch, sequence: page.sequence, lower: page.lower, upper: page.upper,
                          chunks: finished.chunks, digest: Self.hex(finished.digest), frameCount: page.frameCount)
        let currentStamps = try stamps(ref)
        let byPath = Dictionary(currentStamps.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        guard authenticated.allSatisfy({ stamp in byPath[stamp.path].map { $0 == stamp } ?? true })
        else { throw Failure.unavailable }
        if !index.pages.contains(ref) { index.pages.append(ref) }
        if type != "panel_history", index.latest == nil || newer(ref, than: index.latest!) { index.latest = ref }
        try save(index, version: saved?.version ?? 0, pending: true)
        if index.latest == ref { cache(page, identity: identity, ref: ref, stamps: currentStamps) }
    }
    private func merged(_ a: Index, _ b: Index) throws -> Index {
        guard a.identity == b.identity else { throw Failure.invalid }
        var result = a
        for page in b.pages where !result.pages.contains(page) { result.pages.append(page) }
        if let candidate = b.latest {
            if result.latest == nil || newer(candidate, than: result.latest!) { result.latest = candidate }
        }
        return result
    }
    private func newer(_ a: PageRef, than b: PageRef) -> Bool {
        if a.epoch != b.epoch {
            return AgentHistoryPage.isNewerEpoch(a.epoch, than: b.epoch)
        }
        if a.sequence != b.sequence { return a.sequence > b.sequence }
        if a.lower != b.lower { return a.lower > b.lower }
        if a.frameCount != b.frameCount { return (a.frameCount ?? .max) < (b.frameCount ?? .max) }
        return a.digest < b.digest
    }
    private func fetch(_ ref: PageRef, identity: String) async throws -> AgentHistoryPage {
        guard retainsHistory(identity) else { throw Failure.unavailable }
        let ticket = UUID(); fetchingPages[ticket] = (identity, ref)
        defer { fetchingPages.removeValue(forKey: ticket) }
        for chunk in ref.chunks {
            if let path = chunkFile(chunk), let blob = try? Data(contentsOf: path), Self.digest(blob) == chunk { continue }
            guard !stopped, let remote, let blob = try await remote.object(chunk), Self.digest(blob) == chunk else { throw Failure.unavailable }
            guard !stopped, retainsHistory(identity) else { throw Failure.unavailable }
            try write(blob, chunk + ".chunk")
            markChunkAvailable(chunk)
        }
        return try read(ref)
    }
    /// Metadata first; chunks only for the page the user is reading.
    public func refreshLatest(identity: String) async throws -> AgentHistoryPage? {
        guard retainsHistory(identity) else { return nil }
        guard !stopped, let remote else { return try cachedLatest(identity: identity) }
        if remote.deviceOnly {
            try await remote.synchronize()
            if let page = try await fetchPeerLatest(identity: identity) { return page }
            guard let current = try local(identity), let ref = try open(current.blob, identity: identity).latest else { return nil }
            return try await fetch(ref, identity: identity)
        }
        if remote.incremental {
            try await pullDescriptors(identity: identity, remote: remote)
            guard let current = try local(identity), let latest = try open(current.blob, identity: identity).latest else { return nil }
            return try await fetch(latest, identity: identity)
        }
        let (version, blob) = try await remote.head(id(identity))
        guard !stopped, let blob else { return try cachedLatest(identity: identity) }
        let incoming = try open(blob, identity: identity)
        guard let latest = incoming.latest else { return nil }
        let page = try await fetch(latest, identity: identity)
        let current = try local(identity)
        let combined = try current.map { try merged(open($0.blob, identity: identity), incoming) } ?? incoming
        // Do not lose a local edit made while the download was suspended.
        try save(combined, version: version, pending: current?.pending ?? false)
        if combined.latest != latest, let ref = combined.latest { return try read(ref) }
        return page
    }
    public func page(identity: String, epoch: String, before: UInt64, sequence: UInt64, refresh: Bool = true) async throws -> AgentHistoryPage? {
        if let current = try local(identity) {
            let index = try open(current.blob, identity: identity)
            let candidates = index.pages.filter { $0.epoch == epoch && $0.lower < before && $0.upper >= before && $0.sequence <= sequence }
                .sorted { $0.lower > $1.lower }
            for ref in candidates { if let page = try? read(ref) { return page } }
            for ref in candidates { if let page = try? await fetch(ref, identity: identity) { return page } }
        }
        if refresh, remote != nil {
            _ = try await refreshLatest(identity: identity)
            return try await page(identity: identity, epoch: epoch, before: before, sequence: sequence, refresh: false)
        }
        return nil
    }
    public func previousPage(identity: String, epoch: String, before: UInt64, sequence: UInt64) async throws -> AgentHistoryPage? {
        guard let current = try local(identity) else { return nil }
        let index = try open(current.blob, identity: identity)
        for ref in index.pages.filter({ $0.epoch == epoch && $0.upper < before && $0.sequence <= sequence }).sorted(by: { $0.upper > $1.upper }) {
            if let page = try? read(ref) { return page }
            if let page = try? await fetch(ref, identity: identity) { return page }
        }
        return nil
    }
    /// Retryable local outbox. Publish a head only after all its referenced chunks
    /// exist remotely. CAS retries union pages rather than overwriting a peer.
    public func flush(identity: String) async throws {
        if remote?.deviceOnly == true {
            guard !stopped else { return }
            _ = try publishPeerChanges()
            return
        }
        // One uploader per account. Other sessions retain their pending heads.
        guard !stopped, let remote, flushing.isEmpty else { return }
        flushing.insert(identity); defer { flushing.remove(identity) }
        try checkUploadRetry()
        do {
            try await flushAttempt(identity: identity, remote: remote)
            if !stopped {
                if FileManager.default.fileExists(atPath: file(retryFile).path) { try FileManager.default.removeItem(at: file(retryFile)) }
                uploadRetry = nil
            }
        } catch {
            if !stopped { try rememberUploadFailure(error) }
            throw error
        }
    }
    private var retryFile: String { id("upload-retry") + ".retry" }
    private func checkUploadRetry() throws {
        if !retryLoaded {
            if FileManager.default.fileExists(atPath: file(retryFile).path) {
                uploadRetry = try JSONDecoder().decode(UploadRetry.self, from: Data(contentsOf: file(retryFile)))
                guard let retry = uploadRetry, (1...6).contains(retry.failures), retry.not_before_ms >= 0 else { throw Failure.invalid }
            }
            retryLoaded = true
        }
        if let retry = uploadRetry, Int64(now().timeIntervalSince1970 * 1000) < retry.not_before_ms {
            throw Failure.unavailable
        }
    }
    private func rememberUploadFailure(_ error: Error) throws {
        guard !Task.isCancelled else { return }
        let capacity: Bool
        switch error {
        case SyncClient.Failure.server(let status, let message):
            capacity = status == 507 || status == 400 && ["历史副本存储空间已满", "历史变更索引已达容量上限"].contains(message)
            guard capacity || status == 429 || status >= 500 else { return }
        case SyncClient.Failure.transport:
            capacity = false
        default: return
        }
        let failures = min(6, (uploadRetry?.failures ?? 0) + 1)
        let delay: Int64 = capacity ? 900_000 : min(900_000, 30_000 * Int64(1 << (failures - 1)))
        let retry = UploadRetry(failures: failures, not_before_ms: Int64(now().timeIntervalSince1970 * 1000) + delay)
        uploadRetry = retry // Still suppress retries in this process if persisting fails.
        try write(try JSONEncoder().encode(retry), retryFile)
    }
    private func uploadObject(_ chunk: String, blob: Data, remote: any AgentHistoryRemote) async throws {
        try Task.checkCancellation()
        let exists = try await remote.prepareObject(chunk, bytes: blob.count)
        guard !stopped else { return }
        try Task.checkCancellation()
        if !exists {
            try await remote.putObject(chunk, blob: blob)
        }
        guard !stopped else { return }
        try write(Data(), chunk + ".uploaded")
    }
    private func flushAttempt(identity: String, remote: any AgentHistoryRemote) async throws {
        if remote.incremental { try await flushDescriptors(identity: identity, remote: remote); return }
        for _ in 0..<4 {
            guard !stopped, let current = try local(identity), current.pending else { return }
            let index = try open(current.blob, identity: identity)
            for chunk in Set(index.pages.flatMap(\.chunks)) {
                let receipt = chunk + ".uploaded"
                if FileManager.default.fileExists(atPath: file(receipt).path) { continue }
                guard let blob = try? Data(contentsOf: file(chunk + ".chunk")) else { continue } // A remote-only page already owns its chunks.
                try await uploadObject(chunk, blob: blob, remote: remote)
                guard !stopped else { return }
            }
            do {
                let version = try await remote.putHead(id(identity), version: current.version, blob: current.blob, objects: Array(Set(index.pages.flatMap(\.chunks))))
                guard !stopped, let now = try local(identity) else { return }
                if now.blob == current.blob { try write(try JSONEncoder().encode(Local(version: version, blob: now.blob, pending: false)), id(identity) + ".head") }
                else { try save(open(now.blob, identity: identity), version: version, pending: true) }
            } catch SyncClient.Failure.conflict(let version, let blob) {
                guard !stopped, let blob, let now = try local(identity) else { throw Failure.conflict }
                try save(merged(open(now.blob, identity: identity), open(blob, identity: identity)), version: version, pending: true)
            } catch SyncClient.Failure.server(let status, let message) where status == 400 && message == "历史分块尚未全部上传" {
                for chunk in Set(index.pages.flatMap(\.chunks)) { try? FileManager.default.removeItem(at: file(chunk + ".uploaded")) }
            }
        }
        if try local(identity)?.pending == true { throw Failure.conflict }
    }
    private func descriptorName(_ identity: String, ref: PageRef, latest: Bool) -> String {
        Self.digest(Data("texo-history-descriptor/v2\n\(id(identity))\n\(ref.epoch)\n\(ref.sequence)\n\(ref.lower)\n\(ref.upper)\n\(ref.digest)\n\(ref.frameCount.map(String.init) ?? "-1")\n\(ref.chunks.joined(separator: "\n"))\n\(latest ? "1" : "0")".utf8))
    }
    private func pullDescriptors(identity: String, remote: any AgentHistoryRemote) async throws {
        let cursorFile = id(identity) + ".cursor"
        var cursor: Int64 = 0
        if FileManager.default.fileExists(atPath: file(cursorFile).path) {
            guard let text = String(data: try Data(contentsOf: file(cursorFile)), encoding: .utf8),
                  let value = Int64(text), value >= 0 else { throw Failure.invalid }
            cursor = value
        }
        var bootstrap = try local(identity) == nil && cursor == 0
        repeat {
            let page = try await remote.changes(id(identity), after: cursor, legacy: bootstrap)
            guard !stopped, page.cursor >= cursor, !page.has_more || page.cursor > cursor else { throw Failure.invalid }
            guard retainsHistory(identity) else { return }
            var incoming = Index(identity: identity)
            var importingLegacy = false
            if bootstrap, let old = page.legacy_blob, let blob = Data(base64Encoded: old) {
                incoming = try merged(incoming, open(blob, identity: identity)); importingLegacy = true
            }
            for item in page.items {
                guard let blob = Data(base64Encoded: item.blob), Self.digest(blob) == item.id else { throw Failure.invalid }
                let descriptor = try open(blob, identity: identity)
                guard descriptor.pages.count == 1 else { throw Failure.invalid }
                incoming = try merged(incoming, descriptor)
                let ref = descriptor.pages[0]
                try write(blob, descriptorName(identity, ref: ref, latest: descriptor.latest == ref) + ".descriptor")
                try write(Data(), descriptorName(identity, ref: ref, latest: descriptor.latest == ref) + ".described")
            }
            // Read again after suspension so a new local transcript is not overwritten.
            let now = try local(identity)
            let combined = try now.map { try merged(open($0.blob, identity: identity), incoming) } ?? incoming
            try save(combined, version: now?.version ?? 0, pending: (now?.pending ?? false) || importingLegacy)
            try write(Data(String(page.cursor).utf8), cursorFile) // materialized index first
            cursor = page.cursor; bootstrap = false
            if !page.has_more { break }
        } while true
    }
    private func flushDescriptors(identity: String, remote: any AgentHistoryRemote) async throws {
        while !stopped, let current = try local(identity), current.pending {
            let index = try open(current.blob, identity: identity)
            for ref in index.pages {
                let latest = ref == index.latest
                let name = descriptorName(identity, ref: ref, latest: latest)
                if FileManager.default.fileExists(atPath: file(name + ".described").path) { continue }
                for chunk in ref.chunks {
                    if FileManager.default.fileExists(atPath: file(chunk + ".uploaded").path) { continue }
                    if let blob = try? Data(contentsOf: file(chunk + ".chunk")) {
                        try await uploadObject(chunk, blob: blob, remote: remote)
                        guard !stopped else { return }
                    }
                }
                let blob: Data
                if let saved = try? Data(contentsOf: file(name + ".descriptor")) { blob = saved }
                else {
                    let descriptor = Index(identity: identity, latest: latest ? ref : nil, pages: [ref])
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    blob = try AES.GCM.seal(encoder.encode(descriptor), using: entryKey, authenticating: Data(id(identity).utf8)).combined!
                    try write(blob, name + ".descriptor")
                }
                var replaced: [(String, String)] = []
                let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
                for candidate in files where candidate.pathExtension == "descriptor" && candidate.deletingPathExtension().lastPathComponent != name {
                    let oldName = candidate.deletingPathExtension().lastPathComponent
                    guard FileManager.default.fileExists(atPath: file(oldName + ".described").path),
                          let oldBlob = try? Data(contentsOf: candidate), let old = try? open(oldBlob, identity: identity),
                          let prior = old.pages.first, prior.epoch == ref.epoch, ref.sequence >= prior.sequence,
                          ref.lower <= prior.lower, ref.upper >= prior.upper, old.latest == nil || latest,
                          prior != ref || latest else { continue }
                    replaced.append((oldName, Self.digest(oldBlob)))
                }
                do { try await remote.putDescriptor(id(identity), id: Self.digest(blob), blob: blob, objects: ref.chunks, supersedes: replaced.map { $0.1 }) }
                catch SyncClient.Failure.server(let status, let message) where status == 400 && message == "历史分块尚未全部上传" {
                    for chunk in ref.chunks { try? FileManager.default.removeItem(at: file(chunk + ".uploaded")) }
                    throw Failure.unavailable
                }
                guard !stopped else { return }; try write(Data(), name + ".described")
                for (oldName, _) in replaced {
                    try? FileManager.default.removeItem(at: file(oldName + ".descriptor"))
                    try? FileManager.default.removeItem(at: file(oldName + ".described"))
                }
            }
            guard let now = try local(identity) else { return }
            if now.blob == current.blob {
                try write(try JSONEncoder().encode(Local(version: now.version, blob: now.blob, pending: false)), id(identity) + ".head")
            }
        }
    }

}

// All peer history persistence belongs to this Model actor. UI bindings and the
// transport coordinator never become another authority for transcript contents.
extension AgentHistoryReplica {
    private func journal() throws -> HistoryPeerJournal {
        if let peerJournal { return peerJournal }
        let value = try HistoryPeerJournal(directory: directory)
        peerJournal = value; return value
    }
    private nonisolated func chunkFile(_ id: String) -> URL? {
        guard Self.validDigest(id) else { return nil }
        let normal = file(id + ".chunk")
        if FileManager.default.fileExists(atPath: normal.path) { return normal }
        let archived = directory.appendingPathComponent("cloud-archive/objects").appendingPathComponent(id + ".chunk")
        return FileManager.default.fileExists(atPath: archived.path) ? archived : nil
    }
    private func markChunkAvailable(_ chunk: String) {
        // Only catalogs waiting for this body can become newly publishable.
        peerDirtyHeads.formUnion(missingChunkHeads[chunk] ?? [])
    }
    public func peerEpoch() throws -> String { try journal().epoch }
    @discardableResult public func publishPeerChanges() throws -> Bool {
        guard !stopped else { throw HistoryPeerError.closed }
        let journal = try journal()
        try indexHeadsIfNeeded()
        if !peerSeeded { peerDirtyHeads.formUnion(indexedHeads ?? []) }
        var changed = false
        for head in peerDirtyHeads.sorted() {
            let source = file(head + ".head")
            let current = try JSONDecoder().decode(Local.self, from: Data(contentsOf: source))
            publishedHeadChecks += 1
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: current.blob), using: entryKey, authenticating: Data(head.utf8))
            let decoded = try JSONDecoder().decode(Index.self, from: plain)
            let index = try validateIndex(decoded, identity: decoded.identity)
            guard id(index.identity) == head else { throw Failure.invalid }
            guard retainsHistory(index.identity) else {
                _ = try journal.update(head: head, desired: []); continue
            }
            var desired: [HistoryPeerJournal.Record] = []
            var missing = Set<String>()
            for ref in index.pages {
                let absent = ref.chunks.filter { chunkFile($0) == nil }
                missing.formUnion(absent)
                guard absent.isEmpty else { continue }
                let latest = ref == index.latest
                let name = descriptorName(index.identity, ref: ref, latest: latest)
                let descriptorURL = file(name + ".descriptor")
                let descriptorDigest: String
                if let cached = verifiedDescriptors[name],
                   (try? statStamp(at: descriptorURL)) == cached.stamp {
                    descriptorDigest = cached.digest
                } else if let prior = try? Data(contentsOf: descriptorURL) {
                    let old = try open(prior, identity: index.identity)
                    guard old.pages == [ref], (old.latest == ref) == latest else { throw Failure.invalid }
                    descriptorDigest = Self.digest(prior)
                    if let stamp = try? statStamp(at: descriptorURL) {
                        verifiedDescriptors[name] = (stamp, descriptorDigest)
                    }
                } else {
                    let descriptor = Index(identity: index.identity, latest: latest ? ref : nil, pages: [ref])
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    let blob = try AES.GCM.seal(encoder.encode(descriptor), using: entryKey, authenticating: Data(head.utf8)).combined!
                    try HistoryPeerJournal.write(blob, to: descriptorURL)
                    descriptorDigest = Self.digest(blob)
                    if let stamp = try? statStamp(at: descriptorURL) {
                        verifiedDescriptors[name] = (stamp, descriptorDigest)
                    }
                }
                desired.append(.init(sequence: 0, head: head, id: descriptorDigest, name: name))
            }
            if try journal.update(head: head, desired: desired) { changed = true }
            if current.pending {
                // The durable peer journal is now the outbox. No remote ACK is
                // invented: each receiving device maintains its own cursor.
                try write(try JSONEncoder().encode(Local(version: current.version, blob: current.blob, pending: false)), head + ".head")
            }
            for chunk in headMissingChunks[head] ?? [] {
                missingChunkHeads[chunk]?.remove(head)
                if missingChunkHeads[chunk]?.isEmpty == true { missingChunkHeads.removeValue(forKey: chunk) }
            }
            headMissingChunks[head] = missing
            for chunk in missing { missingChunkHeads[chunk, default: []].insert(head) }
            peerDirtyHeads.remove(head)
        }
        peerSeeded = true
        return changed
    }
    public func peerChanges(epoch: String?, after: Int64, through: Int64? = nil) throws -> HistoryPeerPage {
        guard !stopped, after >= 0 else { throw HistoryPeerError.invalid }
        _ = try publishPeerChanges()
        let journal = try journal()
        let start = epoch == journal.epoch ? after : 0
        let fence = epoch == journal.epoch ? (through ?? journal.sequence) : journal.sequence
        guard start <= fence, fence <= journal.sequence else { throw HistoryPeerError.invalid }
        var items: [HistoryPeerItem] = []; var bytes = 0; var cursor = start; var more = false
        for record in journal.records(after: start, through: fence) {
            let blob = try Data(contentsOf: file(record.name + ".descriptor"))
            guard Self.digest(blob) == record.id else { throw Failure.invalid }
            let item = HistoryPeerItem(sequence: record.sequence, head: record.head, id: record.id, blob: blob.base64EncodedString())
            let size = try JSONEncoder().encode(item).count
            if items.count == 64 || !items.isEmpty && bytes + size > 512 * 1024 { more = true; break }
            bytes += size; items.append(item); cursor = record.sequence
        }
        if !more { cursor = fence }
        return HistoryPeerPage(epoch: journal.epoch, cursor: cursor, through: fence, has_more: more, items: items)
    }
    public func peerObject(_ hash: String) throws -> Data? {
        guard !stopped, Self.validDigest(hash) else { throw HistoryPeerError.invalid }
        guard let path = chunkFile(hash) else { return nil }
        let blob = try Data(contentsOf: path)
        guard (28...Self.chunkBytes + 28).contains(blob.count), Self.digest(blob) == hash else { throw Failure.invalid }
        _ = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Self.chunkAAD)
        return blob
    }
    public func importPeerObject(_ hash: String, blob: Data, archive: Bool = false) throws {
        guard !stopped, Self.validDigest(hash), (28...Self.chunkBytes + 28).contains(blob.count), Self.digest(blob) == hash else { throw Failure.invalid }
        _ = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Self.chunkAAD)
        let target = archive ? directory.appendingPathComponent("cloud-archive/objects").appendingPathComponent(hash + ".chunk") : file(hash + ".chunk")
        if let old = chunkFile(hash), Self.digest(try Data(contentsOf: old)) == hash {
            if archive && (try? Data(contentsOf: target)).map(Self.digest) != hash {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.moveItem(at: target, to: target.deletingLastPathComponent().appendingPathComponent("corrupt-\(UUID())"))
                }
                do { try FileManager.default.linkItem(at: old, to: target) }
                catch { try HistoryPeerJournal.write(blob, to: target) }
                try HistoryPeerJournal.syncDirectory(target.deletingLastPathComponent())
            }
        } else {
            if let old = chunkFile(hash) {
                let quarantine = old.deletingLastPathComponent().appendingPathComponent("corrupt-\(UUID())")
                try FileManager.default.moveItem(at: old, to: quarantine)
            }
            try HistoryPeerJournal.write(blob, to: target)
        }
        markChunkAvailable(hash)
    }
    public func importPeerItem(_ item: HistoryPeerItem) throws {
        guard !stopped, Self.validDigest(item.head), Self.validDigest(item.id), let blob = Data(base64Encoded: item.blob), Self.digest(blob) == item.id else { throw Failure.invalid }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Data(item.head.utf8))
        let raw = try JSONDecoder().decode(Index.self, from: plain)
        guard id(raw.identity) == item.head else { throw Failure.invalid }
        let incoming = try open(blob, identity: raw.identity)
        guard incoming.pages.count == 1 else { throw Failure.invalid }
        guard retainsHistory(incoming.identity) else { return }
        let ref = incoming.pages[0]
        let name = descriptorName(incoming.identity, ref: ref, latest: incoming.latest == ref)
        // Preserve the first authenticated ciphertext for an identical semantic
        // descriptor. Re-encrypting/replacing it would cause peer echo loops.
        if let existing = try? Data(contentsOf: file(name + ".descriptor")),
           let decoded = try? open(existing, identity: incoming.identity), decoded == incoming {
            // Keep the original nonce for this semantic descriptor.
        } else {
            try HistoryPeerJournal.write(blob, to: file(name + ".descriptor"))
        }
        let prior = try local(incoming.identity)
        let priorIndex = try prior.map { try open($0.blob, identity: incoming.identity) }
        var combined = try priorIndex.map { try merged($0, incoming) } ?? incoming
        if let latest = incoming.latest, !latest.chunks.allSatisfy({ chunkFile($0) != nil }) {
            let candidateFile = file(item.head + ".peer-latest")
            let candidate = (try? Data(contentsOf: candidateFile)).flatMap { try? open($0, identity: incoming.identity) }
            if candidate?.latest == nil || newer(latest, than: candidate!.latest!) {
                try HistoryPeerJournal.write(blob, to: candidateFile)
            }
            // A catalog is not an offline body receipt. Keep the last materialized
            // latest page until the new candidate has been fetched and verified.
            combined.latest = priorIndex?.latest
        }
        if priorIndex != combined {
            try save(combined, version: prior?.version ?? 0, pending: true)
        }
    }
    private func fetchPeerLatest(identity: String) async throws -> AgentHistoryPage? {
        let candidateFile = file(id(identity) + ".peer-latest")
        guard FileManager.default.fileExists(atPath: candidateFile.path) else { return nil }
        let saved = try Data(contentsOf: candidateFile)
        let candidate = try open(saved, identity: identity)
        guard let ref = candidate.latest else { throw Failure.invalid }
        let page = try await fetch(ref, identity: identity)
        guard !stopped else { throw HistoryPeerError.closed }
        let prior = try local(identity)
        var combined = try prior.map { try merged(open($0.blob, identity: identity), candidate) } ?? candidate
        if let latest = combined.latest, newer(latest, than: ref), let current = try? read(latest) {
            if (try? Data(contentsOf: candidateFile)) == saved { try FileManager.default.removeItem(at: candidateFile) }
            return current
        }
        combined.latest = ref
        try save(combined, version: prior?.version ?? 0, pending: true)
        if (try? Data(contentsOf: candidateFile)) == saved { try FileManager.default.removeItem(at: candidateFile) }
        return page
    }
    public func importCloudHead(head: String, version: Int, blob: Data) throws {
        guard !stopped, Self.validDigest(head), version >= 0 else { throw Failure.invalid }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Data(head.utf8))
        let raw = try JSONDecoder().decode(Index.self, from: plain)
        guard id(raw.identity) == head else { throw Failure.invalid }
        let incoming = try open(blob, identity: raw.identity)
        guard retainsHistory(incoming.identity) else { return }
        let prior = try local(raw.identity)
        let priorIndex = try prior.map { try open($0.blob, identity: raw.identity) }
        let combined = try priorIndex.map { try merged($0, incoming) } ?? incoming
        if priorIndex != combined {
            try save(combined, version: prior?.version ?? version, pending: true)
        }
    }
    public func validateCloudIndex(head: String, blob: Data, descriptor: Bool) throws {
        guard !stopped, Self.validDigest(head) else { throw Failure.invalid }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: entryKey, authenticating: Data(head.utf8))
        let raw = try JSONDecoder().decode(Index.self, from: plain)
        guard id(raw.identity) == head else { throw Failure.invalid }
        let index = try open(blob, identity: raw.identity)
        guard !descriptor || index.pages.count == 1 else { throw Failure.invalid }
        for ref in index.pages { _ = try read(ref) }
    }
    public func peerCursor(name: String) throws -> HistoryPeerCursor? {
        guard validPeerName(name) else { throw HistoryPeerError.invalid }
        let url = directory.appendingPathComponent("peer-cursors/" + name + ".json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(HistoryPeerCursor.self, from: Data(contentsOf: url))
    }
    public func savePeerCursor(name: String, cursor: HistoryPeerCursor) throws {
        guard !stopped, validPeerName(name), cursor.sequence >= 0, cursor.epoch.count == 32, cursor.epoch.allSatisfy({$0.isHexDigit}) else { throw HistoryPeerError.invalid }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try HistoryPeerJournal.writeIfChanged(try encoder.encode(cursor), to: directory.appendingPathComponent("peer-cursors/" + name + ".json"))
    }
    private func validPeerName(_ name: String) -> Bool {
        name.hasPrefix("history-") && name.count == 32 && name.dropFirst(8).allSatisfy { $0.isHexDigit }
    }
    public func writeCloudMigrationReceipt(root: String, data: Data) throws {
        guard !stopped, Self.validDigest(root) else { throw HistoryPeerError.invalid }
        try HistoryPeerJournal.write(data, to: directory.appendingPathComponent("cloud-archive/" + root + ".json"))
        try HistoryPeerJournal.syncDirectory(directory)
        try HistoryPeerJournal.syncDirectory(directory.deletingLastPathComponent())
    }
}
