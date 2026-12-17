import CryptoKit
import Foundation

// Stable across Swift, Kotlin and Core. IDs name ciphertext, never plaintext.
struct ReplicaMutation: Codable, Equatable, Sendable {
    private struct EventIDRequest: Encodable {
        var version = 1
        var method = "replica_event_id"
        var key: String
        var boxHash: String
        var retired: Bool
    }
    var id: String
    var key: String
    var box: String
    var parents: [String]
    var retired: Bool
    static func id(key: String, boxHash: String, retired: Bool = false) -> String {
        LayoutKernel.reduceEncodable("replica_event_id", EventIDRequest(key: key, boxHash: boxHash, retired: retired))
    }
    static func matchesStoredHead(_ id: String, key: String, boxHash: String, retired: Bool) -> Bool {
        (try? LayoutKernel.call("replica_verify_stored_id", ["id": id, "key": key, "boxHash": boxHash, "retired": retired], as: Bool.self)) == true
    }
    init(key: String, box: String, parents: [String], retired: Bool = false) {
        self.key = key; self.box = box; self.parents = parents.sorted(); self.retired = retired
        id = Self.id(key: key, boxHash: replicaHash(Data(box.utf8)), retired: retired)
    }
}
struct ReplicaHead: Codable, Equatable, Sendable { var id: String; var box: String; var retired: Bool }
struct ReplicaRecord: Codable, Sendable { var id: String; var heads: [ReplicaHead] }
struct ReplicaPage: Codable, Sendable {
    var cursor: Int64; var upper: Int64; var has_more: Bool
    var next_key: String?; var records: [ReplicaRecord]
    var wrapped_key: String; var has_recovery: Bool
}
struct ReplicaStatus: Decodable, Sendable {
    var epoch: Int64?; var checkpoints: Bool?; var events: Int64?; var keys: Int64?
}
private struct FrontierDigestRequest: Encodable {
    var version = 1
    var method = "replica_frontier_digest"
    var heads: [String: [String]]
}
func replicaFrontierDigest(_ heads: [String:[String]]) -> String {
    LayoutKernel.reduceEncodable("replica_frontier_digest", FrontierDigestRequest(heads: heads))
}
struct ReplicaDifference: Codable, Sendable { var cursor: Int64; var changed: [String]; var missing: [String] }
func replicaHash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

/// Account-scoped, fsynced outbox. The materialized vault is a local view; an ACK
/// removes only the immutable events it names and never advances the read cursor.
final class VaultReplicaJournal: @unchecked Sendable {
    struct State: Codable, Equatable {
        var epoch: Int64?
        var stagedFull: Bool?
        var initialized = false
        var cursor: Int64 = 0
        var heads: [String: [String]] = [:]
        var retired: Set<String> = []
        var baseline: [String: String] = [:]
        var pending: [ReplicaMutation] = []
        var staged: [String: String] = [:]
        var stagedRetired: Set<String> = []
    }
    private struct Header: Decodable {
        var epoch: Int64?
        var stagedFull: Bool?
        var initialized: Bool?
        var cursor: Int64?
    }
    let url: URL
    private let lock = NSRecursiveLock()
    private var state: State
    private var persistedPending: [String: ReplicaMutation] = [:]
    private let database: SQLiteCollections
    private var positions: [String:Int64] = [:]
    private var batching = false
    private var dirtyHeads = Set<String>()
    private var dirtyBaseline = Set<String>()
    private var dirtyStaged = Set<String>()
    private var dirtyRetired = Set<String>()
    private var dirtyStagedRetired = Set<String>()
    private var pendingDirty = false
    private var fullRewritePending = false
    private(set) var stateWrites = 0
    init(url: URL) throws {
        self.url = url
        database = try SQLiteCollections(url: SQLiteCollections.databaseURL(for: url), kind: "replica-journal")
        state = State()
        try autoreleasepool {
            try database.transaction {
                if try database.metadata("imported") == nil {
                    let data = FileManager.default.fileExists(atPath:url.path) ? try Data(contentsOf:url) : try JSONEncoder().encode(State())
                    let legacy = try JSONDecoder().decode(State.self, from:data)
                    var header = try SQLiteCollections.object(data)
                    let opaquePending = header["pending"] as? [[String:Any]] ?? []
                    for key in ["heads","retired","baseline","pending","staged","stagedRetired"] { header.removeValue(forKey:key) }
                    try database.setMetadata("header", JSONSerialization.data(withJSONObject:header,options:.sortedKeys))
                    state = legacy
                    fullRewritePending = true
                    try writeCollections()
                    fullRewritePending = false
                    clearDirtyTracking()
                    // Immutable events keep extension fields from newer writers too.
                    for (index,event) in opaquePending.enumerated() {
                        if let id=event["id"] as? String {try database.put("pending",id,JSONSerialization.data(withJSONObject:event,options:.sortedKeys),position:Int64(index))}
                    }
                    try database.setMetadata("imported", Data("1".utf8))
                }
            }
            let decoder = JSONDecoder()
            let rawHeader = try database.metadata("header") ?? Data("{}".utf8)
            let header = try decoder.decode(Header.self, from: rawHeader)
            var loaded = State(
                epoch: header.epoch,
                stagedFull: header.stagedFull,
                initialized: header.initialized ?? false,
                cursor: header.cursor ?? 0
            )
            let headRows = try database.rows("heads")
            loaded.heads.reserveCapacity(headRows.count)
            for row in headRows {
                loaded.heads[row.key] = try decoder.decode([String].self, from: row.body)
            }
            let baselineRows = try database.rows("baseline")
            loaded.baseline.reserveCapacity(baselineRows.count)
            for row in baselineRows {
                loaded.baseline[row.key] = try decoder.decode(String.self, from: row.body)
            }
            let stagedRows = try database.rows("staged")
            loaded.staged.reserveCapacity(stagedRows.count)
            for row in stagedRows {
                loaded.staged[row.key] = try decoder.decode(String.self, from: row.body)
            }
            loaded.retired = Set(try database.rows("retired").map(\.key))
            loaded.stagedRetired = Set(try database.rows("stagedRetired").map(\.key))
            let pendingRows = try database.rows("pending")
            positions = Dictionary(uniqueKeysWithValues: pendingRows.map { ($0.key, $0.position) })
            loaded.pending.reserveCapacity(pendingRows.count)
            for row in pendingRows {
                loaded.pending.append(try decoder.decode(ReplicaMutation.self, from: row.body))
            }
            state = loaded
            persistedPending = Dictionary(uniqueKeysWithValues: loaded.pending.map { ($0.id, $0) })
        }
    }
    var epoch: Int64 { lock.withLock { state.epoch ?? 1 } }
    var stagedFull: Bool { lock.withLock { state.stagedFull ?? false } }
    var snapshot: State { lock.withLock { state } }
    var baselineKeys: Set<String> { lock.withLock { Set(state.baseline.keys) } }
    func replace(_ next: State) throws {
        try edit {
            fullRewritePending = true
            $0 = next
        }
    }
    func stageFull(_ values: [String:String]) throws {
        try edit { s in
            dirtyStaged.formUnion(s.staged.keys)
            dirtyStaged.formUnion(values.keys)
            dirtyStagedRetired.formUnion(s.stagedRetired)
            s.stagedFull = true; s.staged = values; s.stagedRetired = []
        }
    }
    var initialized: Bool { lock.lock(); defer { lock.unlock() }; return state.initialized }
    var cursor: Int64 { lock.lock(); defer { lock.unlock() }; return state.cursor }
    var staged: [String: String] { lock.lock(); defer { lock.unlock() }; return state.staged }
    var stagedRetired: Set<String> { lock.lock(); defer { lock.unlock() }; return state.stagedRetired }
    var pending: [ReplicaMutation] { lock.lock(); defer { lock.unlock() }; return state.pending }
    var retiredKeys: Set<String> { lock.lock(); defer { lock.unlock() }; return state.retired }
    var settledKeys: Set<String> {
        lock.lock(); defer { lock.unlock() }
        let pending = Set(state.pending.map(\.key))
        return Set(state.heads.filter { !$0.value.isEmpty }.keys).subtracting(pending).subtracting(state.retired)
    }
    var expectedKeys: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(state.baseline.keys).union(state.heads.keys).subtracting(state.retired)
    }
    private func clearDirtyTracking() {
        dirtyHeads.removeAll(keepingCapacity: true)
        dirtyBaseline.removeAll(keepingCapacity: true)
        dirtyStaged.removeAll(keepingCapacity: true)
        dirtyRetired.removeAll(keepingCapacity: true)
        dirtyStagedRetired.removeAll(keepingCapacity: true)
        pendingDirty = false
        fullRewritePending = false
    }
    // Roll back the journal's in-memory state if its atomic write fails.
    private func edit(_ body: (inout State) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        // The outer transaction owns rollback and change detection. Copying the
        // full dictionaries per received record turns a page into quadratic work.
        if batching { body(&state); return }
        let old = state; body(&state)
        guard state != old else { clearDirtyTracking(); return }
        do { try saveState() } catch { state = old; clearDirtyTracking(); throw error }
    }
    func batch(_ body: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        if batching { try body(); return }
        let old = state; batching = true
        defer { batching = false }
        do {
            try body()
            if state != old { try saveState() } else { clearDirtyTracking() }
        } catch { state = old; clearDirtyTracking(); throw error }
    }
    private func saveState() throws {
        try autoreleasepool {
            let oldPositions = positions
            let oldPersistedPending = persistedPending
            do {
                try database.transaction {
                    try writeCollections()
                    try saveHeader()
                }
                persistedPending = Dictionary(uniqueKeysWithValues: state.pending.map { ($0.id, $0) })
                clearDirtyTracking()
                stateWrites += 1
            } catch {
                positions = oldPositions
                persistedPending = oldPersistedPending
                throw error
            }
        }
    }
    private func saveHeader() throws {
        var header = try SQLiteCollections.object(database.metadata("header") ?? Data("{}".utf8))
        header["epoch"] = state.epoch; header["stagedFull"] = state.stagedFull
        header["initialized"] = state.initialized; header["cursor"] = state.cursor
        try database.setMetadata("header",JSONSerialization.data(withJSONObject:header,options:.sortedKeys))
    }
    private func writePending() throws {
        let current = Set(state.pending.map(\.id))
        guard current.count == state.pending.count else {throw SQLiteCollections.Failure(message:"同步队列包含重复事件")}
        for key in persistedPending.keys where !current.contains(key) {
            try database.remove("pending",key)
            positions.removeValue(forKey:key)
        }
        var next = (positions.values.max() ?? -1) + 1
        // ACKs keep existing ordinals; appending one event never rewrites the queue.
        let existing = state.pending.compactMap {positions[$0.id]}
        let ordered = existing == existing.sorted() && state.pending.prefix(existing.count).allSatisfy {positions[$0.id] != nil}
        let encoder = JSONEncoder()
        for (index,event) in state.pending.enumerated() {
            let position:Int64
            if !ordered {position=Int64(index)}
            else if let old=positions[event.id] {position=old}
            else {position=next;next+=1}
            if persistedPending[event.id] != event || positions[event.id] != position {
                try database.put("pending",event.id, try encoder.encode(event),position:position)
            }
            positions[event.id]=position
        }
    }
    private func writeCollections() throws {
        let encoder = JSONEncoder()
        func writeDirtyDictionary<T: Encodable>(_ name: String, _ values: [String: T], _ keys: Set<String>) throws {
            for key in keys {
                if let value = values[key] { try database.put(name, key, try encoder.encode(value)) }
                else { try database.remove(name, key) }
            }
        }
        func writeDirtySet(_ name: String, _ values: Set<String>, _ keys: Set<String>) throws {
            for key in keys {
                if values.contains(key) { try database.put(name, key, Data()) }
                else { try database.remove(name, key) }
            }
        }
        if fullRewritePending {
            func fullDictionary<T: Encodable>(_ name: String, _ values: [String: T]) throws {
                let existing = Set(try database.rows(name).map(\.key))
                for key in existing where values[key] == nil { try database.remove(name, key) }
                for (key, value) in values { try database.put(name, key, try encoder.encode(value)) }
            }
            func fullSet(_ name: String, _ values: Set<String>) throws {
                let existing = Set(try database.rows(name).map(\.key))
                for key in existing.subtracting(values) { try database.remove(name, key) }
                for key in values.subtracting(existing) { try database.put(name, key, Data()) }
            }
            try fullDictionary("heads", state.heads)
            try fullDictionary("baseline", state.baseline)
            try fullDictionary("staged", state.staged)
            try fullSet("retired", state.retired)
            try fullSet("stagedRetired", state.stagedRetired)
            try writePending()
            return
        }
        try writeDirtyDictionary("heads", state.heads, dirtyHeads)
        try writeDirtyDictionary("baseline", state.baseline, dirtyBaseline)
        try writeDirtyDictionary("staged", state.staged, dirtyStaged)
        try writeDirtySet("retired", state.retired, dirtyRetired)
        try writeDirtySet("stagedRetired", state.stagedRetired, dirtyStagedRetired)
        if pendingDirty { try writePending() }
    }
    static func save<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.appendingPathExtension(UUID().uuidString + ".tmp")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard FileManager.default.createFile(atPath: tmp.path, contents: try encoder.encode(value), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let handle = try FileHandle(forWritingTo: tmp); try handle.synchronize(); try handle.close()
        if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp) }
        else { try FileManager.default.moveItem(at: tmp, to: url) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private static func append(_ state: inout State, key: String, box: String, retired: Bool = false) {
        var parents = Set(state.heads[key] ?? [])
        if let tail = state.pending.last(where: { $0.key == key }) { parents.insert(tail.id) }
        let event = ReplicaMutation(key: key, box: box, parents: Array(parents), retired: retired)
        if !state.pending.contains(where: { $0.id == event.id }) { state.pending.append(event) }
    }
    func capture(_ values: [String: String], semantic: [String: String], removals: Bool,
                 retirement: (String) -> String) throws {
        try edit { s in
            for key in values.keys.sorted() where s.baseline[key] != semantic[key] {
                Self.append(&s, key: key, box: values[key]!)
                pendingDirty = true
                if s.staged[key] != nil || s.stagedRetired.contains(key) {
                    s.staged[key] = values[key]; s.stagedRetired.remove(key)
                    dirtyStaged.insert(key); dirtyStagedRetired.insert(key)
                }
            }
            if removals {
                for key in Set(s.baseline.keys).subtracting(values.keys).sorted() {
                    Self.append(&s, key: key, box: retirement(key), retired: true)
                    pendingDirty = true
                    dirtyBaseline.insert(key)
                    if s.staged[key] != nil {
                        s.staged.removeValue(forKey: key); s.stagedRetired.insert(key)
                        dirtyStaged.insert(key); dirtyStagedRetired.insert(key)
                    }
                }
            }
            for (key, hash) in semantic where s.baseline[key] != hash {
                dirtyBaseline.insert(key)
            }
            // Missing files are repaired, never interpreted as user deletions on startup.
            if removals { s.baseline = semantic } else { s.baseline.merge(semantic) { _, new in new } }
        }
    }
    /// O(k) steady-state capture for dirty local edits without copying or scanning
    /// the full 35,000-entry baseline/heads dictionaries.
    func captureChanges(updated: [(id: String, box: String, semantic: String)],
                        removed: [String],
                        retirement: (String) -> String) throws {
        lock.lock(); defer { lock.unlock() }
        let sortedUpdated = updated.sorted { $0.id < $1.id }
        let sortedRemoved = removed.sorted()
        if batching {
            for item in sortedUpdated where state.baseline[item.id] != item.semantic {
                Self.append(&state, key: item.id, box: item.box)
                pendingDirty = true
                if state.staged[item.id] != nil || state.stagedRetired.contains(item.id) {
                    state.staged[item.id] = item.box; state.stagedRetired.remove(item.id)
                    dirtyStaged.insert(item.id); dirtyStagedRetired.insert(item.id)
                }
                state.baseline[item.id] = item.semantic
                dirtyBaseline.insert(item.id)
            }
            for key in sortedRemoved where state.baseline[key] != nil {
                Self.append(&state, key: key, box: retirement(key), retired: true)
                pendingDirty = true
                if state.staged[key] != nil {
                    state.staged.removeValue(forKey: key); state.stagedRetired.insert(key)
                    dirtyStaged.insert(key); dirtyStagedRetired.insert(key)
                }
                state.baseline.removeValue(forKey: key)
                dirtyBaseline.insert(key)
            }
            return
        }
        let changedUpdated = sortedUpdated.filter { state.baseline[$0.id] != $0.semantic }
        let changedRemoved = sortedRemoved.filter { state.baseline[$0] != nil }
        guard !changedUpdated.isEmpty || !changedRemoved.isEmpty else { return }

        var oldBaseline: [String: String?] = [:]
        var oldStaged: [String: String?] = [:]
        var oldStagedRetired: [String: Bool] = [:]
        let oldPending = state.pending
        for item in changedUpdated {
            oldBaseline[item.id] = state.baseline[item.id]
            if state.staged[item.id] != nil || state.stagedRetired.contains(item.id) {
                oldStaged[item.id] = state.staged[item.id]
                oldStagedRetired[item.id] = state.stagedRetired.contains(item.id)
            }
        }
        for key in changedRemoved {
            oldBaseline[key] = state.baseline[key]
            if state.staged[key] != nil {
                oldStaged[key] = state.staged[key]
                oldStagedRetired[key] = state.stagedRetired.contains(key)
            }
        }
        for item in changedUpdated {
            Self.append(&state, key: item.id, box: item.box)
            pendingDirty = true
            if state.staged[item.id] != nil || state.stagedRetired.contains(item.id) {
                state.staged[item.id] = item.box; state.stagedRetired.remove(item.id)
                dirtyStaged.insert(item.id); dirtyStagedRetired.insert(item.id)
            }
            state.baseline[item.id] = item.semantic
            dirtyBaseline.insert(item.id)
        }
        for key in changedRemoved {
            Self.append(&state, key: key, box: retirement(key), retired: true)
            pendingDirty = true
            if state.staged[key] != nil {
                state.staged.removeValue(forKey: key); state.stagedRetired.insert(key)
                dirtyStaged.insert(key); dirtyStagedRetired.insert(key)
            }
            state.baseline.removeValue(forKey: key)
            dirtyBaseline.insert(key)
        }
        do {
            try saveState()
        } catch {
            for (k, v) in oldBaseline { state.baseline[k] = v }
            for (k, v) in oldStaged { state.staged[k] = v }
            for (k, wasRetired) in oldStagedRetired {
                if wasRetired { state.stagedRetired.insert(k) } else { state.stagedRetired.remove(k) }
            }
            state.pending = oldPending
            clearDirtyTracking()
            throw error
        }
    }
    /// Peer deletion facts never acknowledge or advance the cloud cursor. Seal
    /// them into the existing replay barrier/outbox before removing the cache.
    func retireFromPeer(key: String, box: String) throws {
        try edit { s in
            if !s.retired.contains(key), !s.pending.contains(where: { $0.key == key && $0.retired }) {
                Self.append(&s, key: key, box: box, retired: true)
                pendingDirty = true
            }
            s.retired.insert(key); s.staged.removeValue(forKey: key)
            s.stagedRetired.insert(key); s.baseline.removeValue(forKey: key)
            dirtyRetired.insert(key); dirtyStaged.insert(key)
            dirtyStagedRetired.insert(key); dirtyBaseline.insert(key)
        }
    }
    func matched(_ fingerprints: [String: String], except changed: Set<String>) throws {
        try edit { s in
            let ids = Set(fingerprints.filter { !changed.contains($0.key) }.map { key, hash in
                let id = ReplicaMutation.id(key: key, boxHash: hash)
                s.heads[key] = [id]; dirtyHeads.insert(key); return id
            })
            s.pending.removeAll { ids.contains($0.id) }
            pendingDirty = true
        }
    }
    func acknowledge(_ ids: [String]) throws {
        try edit { s in
            let acked = Set(ids)
            for event in s.pending where acked.contains(event.id) {
                var heads = Set(s.heads[event.key] ?? [])
                heads.subtract(event.parents); heads.insert(event.id); s.heads[event.key] = heads.sorted()
                dirtyHeads.insert(event.key)
                if event.retired { s.retired.insert(event.key) } else { s.retired.remove(event.key) }
                dirtyRetired.insert(event.key)
            }
            s.pending.removeAll { acked.contains($0.id) }
            pendingDirty = true
        }
    }
    /// Called while the vault's persistence lock is held. Received ciphertext is
    /// not a local edit. Only a real semantic merge of concurrent values is sent.
    func received(_ record: ReplicaRecord, values: [String: String], semantic: [String: String],
                  remoteSemantic: Set<String>, retirement: (String) -> String) throws {
        try edit { s in
            let heads = record.heads.map(\.id)
            s.heads[record.id] = heads
            dirtyHeads.insert(record.id)
            let removed = record.heads.contains(where: \.retired)
            if removed { s.retired.insert(record.id) } else { s.retired.remove(record.id) }
            dirtyRetired.insert(record.id)
            let current = semantic[record.id]
            let pending = s.pending.filter { $0.key == record.id }
            if removed {
                if heads.count > 1 || !pending.isEmpty {
                    Self.append(&s, key: record.id, box: retirement(record.id), retired: true)
                    pendingDirty = true
                }
            } else if let value = values[record.id], let current,
                      heads.count > 1 || !remoteSemantic.contains(current) || !pending.isEmpty {
                let last = pending.last
                let covers = last.map { Set(heads).isSubset(of: Set($0.parents)) && !$0.retired && $0.box == value } ?? false
                if !covers { Self.append(&s, key: record.id, box: value); pendingDirty = true }
            }
            if let value = values[record.id] { s.staged[record.id] = value; s.stagedRetired.remove(record.id) }
            else { s.staged.removeValue(forKey: record.id); s.stagedRetired.insert(record.id) }
            dirtyStaged.insert(record.id); dirtyStagedRetired.insert(record.id)
            if let hash = semantic[record.id] { s.baseline[record.id] = hash }
            else { s.baseline.removeValue(forKey: record.id) }
            dirtyBaseline.insert(record.id)
        }
    }
    func reencoded(_ values: [String: String]) throws {
        try edit { s in
            for (key, box) in values { Self.append(&s, key: key, box: box) }
            pendingDirty = true
        }
    }
    func materialized(cursor: Int64? = nil) throws {
        try edit { s in
            dirtyStaged.formUnion(s.staged.keys)
            dirtyStagedRetired.formUnion(s.stagedRetired)
            s.staged = [:]; s.stagedRetired = []; s.stagedFull = nil
            if let cursor { s.cursor = cursor; s.initialized = true }
        }
    }
    func commit(cursor: Int64, initialized: Bool = true) throws {
        try edit { s in s.cursor = cursor; s.initialized = initialized }
    }
}

actor ReplicaSyncGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}
