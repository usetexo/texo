import Compression
import CryptoKit
import Foundation

/// Immutable, individually authenticated operations. Snapshots are materialized views,
/// never evidence that an object was removed. A fenced checkpoint retains register
/// winners and permanent lifecycle facts; superseded operations can then expire.
public struct WorkspaceOperation: Codable, Equatable, Sendable {
    public var kind = "workspace-operation-v1"
    public var id: String
    public var actor: String
    public var counter: Int64
    public var intent: String
    public var changes: [Change]
    public struct Change: Codable, Equatable, Sendable {
        public var path: [String]
        public var value: Data?
        public var legacyTime: Double?
        public var legacyWriter: String?
        public init(_ path: [String], _ value: Data?, legacyTime: Double? = nil, legacyWriter: String? = nil) {
            self.path = path; self.value = value; self.legacyTime = legacyTime; self.legacyWriter = legacyWriter
        }
    }
    public init(id: String = UUID().uuidString.lowercased(), actor: String, counter: Int64, intent: String = "edit", changes: [Change]) {
        self.id = id; self.actor = actor; self.counter = counter; self.intent = intent; self.changes = changes
    }
    var canonical: String { "workspace-operation\nv1\n" + id }
    var valid: Bool {
        kind == "workspace-operation-v1" && !id.isEmpty && id.count <= 160 && !actor.isEmpty && actor.count <= 160
            && counter >= 0 && counter < Int64.max && ["seed", "observe", "edit", "lifecycle"].contains(intent)
            && !changes.isEmpty && changes.count <= 30_000 && changes.allSatisfy {
                (3...4).contains($0.path.count) && ["workspace", "folder", "session"].contains($0.path[0])
                    && $0.path.allSatisfy { !$0.isEmpty && $0.utf8.count <= 4096 }
                    && ($0.value?.count ?? 0) <= 1_048_576 && ($0.legacyTime?.isFinite ?? true)
                    && ($0.path.last != "position" || $0.value == nil || $0.value.flatMap {
                        try? JSONDecoder().decode(String.self, from: $0)
                    }.map { text in
                        !text.isEmpty && text.utf8.count <= 16384 && text.utf8.allSatisfy {
                            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                        }
                    } == true)
            }
    }
    static func domainPath(_ path: [String]) -> [String] {
        var key = path
        if path.count == 3 && ((path[0] == "session" && ["workspace", "folder", "order", "temporary", "position"].contains(path[2]))
            || (path[0] == "folder" && ["workspace", "parent", "order", "position"].contains(path[2]))) { key[2] = "placement" }
        return key
    }
    static func domain(_ path: [String]) -> String { WorkspaceSyncProjection.key(domainPath(path)) }
    var priority: Int { intent == "observe" ? 0 : intent == "seed" ? 1 : 2 }
}

public enum WorkspaceOperations {
    private struct OperationsRequest: Encodable {
        var version = 1
        var method: String
        var operations: [WorkspaceOperation]
    }
    private struct ProjectionRequest: Encodable {
        var version = 1
        var method = "projection"
        var operations: [WorkspaceOperation]
        var aliases: [String: String]
    }
    private struct SeedRequest: Encodable {
        var version = 1
        var method = "seed"
        var legacy: [String: WorkspaceSyncRecord.Field]
        var local: [String: Data]
        var domains: [[String]]
    }
    private struct EditPayload: Encodable {
        var old: [String: Data]
        var new: [String: Data]
        var current: [String: Data]
        var actor: String
        var counter: Int64
        var intent: String
        var placing: [String]
        var removing: [String]
        var moving: [[String]]
    }
    private struct EditRequest: Encodable {
        var version = 1
        var method = "edit"
        var edit: EditPayload
    }
    private struct StationaryRequest: Encodable {
        var version = 1
        var method = "stationary"
        var before: [[String]]
        var after: [[String]]
    }
    private struct BetweenRequest: Encodable {
        var version = 1
        var method = "between"
        var lower: String?
        var upper: String?
    }

    /// Keep the CRDT basis, not an edit history. Raw domains deliberately precede
    /// alias resolution: retaining each raw maximum also preserves any future alias
    /// union. Seeds retain domain-dependent legacy ordering and stay conservative.
    static func checkpointBasis(_ operations: some Sequence<WorkspaceOperation>) -> Set<String> {
        LayoutKernel.reduceEncodable("checkpoint_basis", OperationsRequest(method: "checkpoint_basis", operations: Array(operations)), as: Set<String>.self)
    }

    private struct ObservationContent: Encodable {
        var actor: String; var counter: Int64; var changes: [WorkspaceOperation.Change]
    }
    /// Only exact, same-writer/same-clock observations are interchangeable. Keep
    /// the highest ID so every register comparison, including future late edits,
    /// has the same winner. Lifecycle facts, seeds and explicit edits are retained.
    static func redundantObservations(_ operations: some Sequence<WorkspaceOperation>) -> [String: String] {
        LayoutKernel.reduceEncodable("redundant_observations", OperationsRequest(method: "redundant_observations", operations: Array(operations)), as: [String:String].self)
    }

    /// Derived facts used by migration and lifecycle polling. Build once per
    /// journal revision, rather than flattening every historical change on
    /// each unchanged sync. The journal remains the sole source of truth.
    struct Index:Decodable {
        struct Archive:Decodable {
            let counter: Int64
            let actor: String
            let id: String
            let value: Data?
        }
        var domains: Set<[String]> = []
        var sessions: Set<String> = []
        var deleted: Set<String> = []
        var deletedSessions: Set<String> = []
        var archives: [String: Archive] = [:]
        var counter: Int64 = 0

        init(_ operations: some Sequence<WorkspaceOperation>) {
            self = LayoutKernel.reduceEncodable("index", OperationsRequest(method: "index", operations: Array(operations)), as: Self.self)
        }
    }

    /// Replaying any permutation, with duplicates, produces the same registers. Position
    /// fields from a move win together. Deletion is a separate permanent lifecycle fact;
    /// renaming/moving an old ID cannot resurrect it. Archive is reversible and separate.
    public static func projection(_ operations: [WorkspaceOperation], aliases: [String:String] = [:]) -> WorkspaceSyncProjection {
        struct Result: Decodable { var fields: [String: Data] }
        let result = LayoutKernel.reduceEncodable("projection", ProjectionRequest(operations: operations, aliases: aliases), as: Result.self)
        return WorkspaceSyncProjection(fields: result.fields)
    }

    /// Migration only fills domains absent from the operation journal. Once represented,
    /// legacy snapshots (including newer erroneous tombstones) cannot manufacture edits.
    static func seed(_ legacy: WorkspaceSyncRecord, local: WorkspaceSyncProjection?, known: [WorkspaceOperation]) -> WorkspaceOperation? {
        let domains = Set(known.flatMap { $0.changes.map { WorkspaceOperation.domainPath($0.path) } })
        return seed(legacy, local: local, domains: domains)
    }

    static func seed(_ legacy: WorkspaceSyncRecord, local: WorkspaceSyncProjection?, domains: Set<[String]>) -> WorkspaceOperation? {
        struct Result: Decodable { var operation: WorkspaceOperation? }
        return LayoutKernel.reduceEncodable("seed", SeedRequest(legacy: legacy.fields, local: local?.fields ?? [:], domains: Array(domains)), as: Result.self).operation
    }

    public static func edit(from old: WorkspaceSyncProjection, to new: WorkspaceSyncProjection,
        current: WorkspaceSyncProjection, actor: String, counter: Int64, intent: String = "edit",
        placing: Set<String> = [], removing: Set<String> = [], moving: Set<[String]> = []) -> WorkspaceOperation? {
        struct Result: Decodable { var operation: WorkspaceOperation? }
        let payload = EditPayload(
            old: old.fields, new: new.fields, current: current.fields,
            actor: actor, counter: counter, intent: intent,
            placing: placing.sorted(), removing: removing.sorted(),
            moving: moving.sorted { $0.lexicographicallyPrecedes($1) }
        )
        return LayoutKernel.reduceEncodable("edit", EditRequest(edit: payload), as: Result.self).operation
    }

    private static func owner(_ projection: WorkspaceSyncProjection, _ id: [String]) -> String {
        let parent = id[0] == "session" ? "folder" : "parent"
        return ["workspace", parent].map { projection.fields[WorkspaceSyncProjection.key(id + [$0])]?.base64EncodedString() ?? "" }.joined(separator: ":")
    }
    private static func groups(_ projection: WorkspaceSyncProjection) -> [String: [[String]]] {
        var result: [String: [(id: [String], order: Int, tie: String)]] = [:]
        let decoder = JSONDecoder()
        for key in projection.fields.keys {
            let path = WorkspaceSyncProjection.path(key)
            if path.count == 3 && ["session", "folder"].contains(path[0]) && path[2] == "workspace" {
                let id = Array(path.prefix(2))
                let order = projection.fields[WorkspaceSyncProjection.key(id + ["order"])]
                    .flatMap { try? decoder.decode(Int.self, from: $0) } ?? 1_048_575
                result[owner(projection, id), default: []].append((id, order, id.joined(separator: "/")))
            }
        }
        // Decode order once per row, not once per sorting comparison.
        return result.mapValues { $0.sorted { ($0.order, $0.tie) < ($1.order, $1.tie) }.map(\.id) }
    }
    static func stationary(before: [[String]], after: [[String]]) -> Set<[String]> {
        LayoutKernel.reduceEncodable("stationary", StationaryRequest(before: before, after: after), as: Set<[String]>.self)
    }
    public static func between(_ lower: String?, _ upper: String?) -> String {
        LayoutKernel.reduceEncodable("between", BetweenRequest(lower: lower, upper: upper), as: String.self)
    }
}


extension WorkspaceOperation {
    private struct Compressed: Codable {
        var kind = "workspace-operation-zlib-v1"
        var size: Int
        var payload: Data
    }
    private static let maxDecodedSize = 16 * 1024 * 1024

    func vaultData(compress: Bool) -> Data? {
        guard let plain = try? WorkspaceSyncProjection.encoder.encode(self) else { return nil }
        guard compress, plain.count >= 1024, plain.count <= Self.maxDecodedSize else { return plain }
        var packed = Data(count: plain.count)
        let capacity = packed.count
        let count = packed.withUnsafeMutableBytes { destination in
            plain.withUnsafeBytes { source in
                compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    source.bindMemory(to: UInt8.self).baseAddress!, plain.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard count > 0 else { return plain }
        packed.count = count
        guard let encoded = try? WorkspaceSyncProjection.encoder.encode(Compressed(size: plain.count, payload: packed)),
              encoded.count < plain.count * 9 / 10 else { return plain }
        return encoded
    }

    static func fromVault(_ data: Data) -> Self? {
        let kind = WebCredentialVault.kind(of: data)
        if kind == "workspace-operation-v1" { return try? JSONDecoder().decode(Self.self, from: data) }
        guard kind == "workspace-operation-zlib-v1",
              let record = try? JSONDecoder().decode(Compressed.self, from: data),
              record.size > 0, record.size <= maxDecodedSize,
              !record.payload.isEmpty, record.payload.count <= maxDecodedSize else { return nil }
        var plain = Data(count: record.size + 1)
        let capacity = plain.count
        let count = plain.withUnsafeMutableBytes { destination in
            record.payload.withUnsafeBytes { source in
                compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    source.bindMemory(to: UInt8.self).baseAddress!, record.payload.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard count == record.size else { return nil }
        plain.count = count
        guard let decoded = try? JSONDecoder().decode(Self.self, from: plain), decoded.kind == "workspace-operation-v1" else { return nil }
        return decoded
    }
}
