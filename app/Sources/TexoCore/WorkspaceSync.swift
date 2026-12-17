import Compression
import Foundation

/// Shared layout fields use stable machine identities; local/remote session prefixes are views
/// of those identities. Paths on one Mac must never become the other Mac's local cwd.
public struct WorkspaceSyncIdentity: Equatable, Sendable {
    public var machine: String
    public var remoteMachines: [String: String]

    public init(machine: String, remoteMachines: [String: String] = [:]) {
        self.machine = machine
        self.remoteMachines = remoteMachines
    }

    /// `@` belongs to a local unresolved-machine view, never to the wire identity.
    /// Older Android directory imports persisted the marker, including repeated ones.
    static func directoryMachine(_ machine: String) -> String {
        String(machine.drop(while: { $0 == "@" }))
    }

    public func canonical(_ id: String) -> String? {
        guard !id.isEmpty, !id.contains(":") || id.hasPrefix("external:") || id.contains("/external:") else {return nil}
        if id.hasPrefix("external:") {return "\(machine)/\(id)"}
        guard let slash = id.firstIndex(of: "/") else { return "\(machine)/\(id)" }
        let prefix = String(id[..<slash])
        let raw = String(id[id.index(after: slash)...])
        let host = prefix.hasPrefix("@") ? String(prefix.dropFirst())
            : remoteMachines[prefix] ?? "remote:\(prefix)"
        return "\(host)/\(raw)"
    }

    public func local(_ id: String) -> String? {
        guard let slash = id.firstIndex(of: "/") else { return nil }
        let host = String(id[..<slash])
        let raw = String(id[id.index(after: slash)...])
        if host == machine { return raw }
        if host.hasPrefix("remote:") { return "\(host.dropFirst(7))/\(raw)" }
        let alias = remoteMachines.keys.sorted().first { remoteMachines[$0] == host }
        return "\(alias ?? "@" + host)/\(raw)"
    }
}

/// Fields merge independently: renaming a group cannot discard a simultaneous edit to a
/// different group. Nil values are retained tombstones. Logical time advances beyond every
/// observed timestamp, including clocks ahead of this Mac; writer breaks concurrent ties.
struct WorkspaceSyncRecord: Codable, Equatable, Sendable {
    var kind = "workspace-layout"
    var fields: [String: Field] = [:]
    static let canonical = "workspace-layout\nv1"

    struct Field: Codable, Equatable, Sendable {
        var value: Data?
        var time: Double
        var writer: String

        func precedes(_ other: Field) -> Bool {
            if time != other.time { return time < other.time }
            if writer != other.writer { return writer < other.writer }
            return (value?.base64EncodedString() ?? "") < (other.value?.base64EncodedString() ?? "")
        }
    }

    func merging(_ other: Self) -> Self {
        var result = self
        for (key, incoming) in other.fields {
            if result.fields[key] == nil || result.fields[key]!.precedes(incoming) {
                result.fields[key] = incoming
            }
        }
        return result
    }

    /// Compress only before authenticated encryption. Older uncompressed records remain readable.
    func vaultData(compress: Bool) -> Data? {
        guard let plain = try? WorkspaceSyncProjection.encoder.encode(self) else { return nil }
        guard compress, plain.count >= 4096, plain.count <= CompressedWorkspaceSyncRecord.maxSize else { return plain }
        var packed = Data(count: plain.count)
        let capacity = packed.count
        let size = packed.withUnsafeMutableBytes { destination in
            plain.withUnsafeBytes { source in
                compression_encode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    source.bindMemory(to: UInt8.self).baseAddress!, plain.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard size > 0 else { return plain }
        packed.count = size
        guard let encoded = try? WorkspaceSyncProjection.encoder.encode(
            CompressedWorkspaceSyncRecord(size: plain.count, payload: packed)
        ), encoded.count < plain.count * 9 / 10 else { return plain }
        return encoded
    }

    static func fromVault(_ data: Data, kind: String) -> Self? {
        if kind == VaultEnvelope.workspaceLayout {
            return try? JSONDecoder().decode(Self.self, from: data)
        }
        guard kind == VaultEnvelope.compressedWorkspaceLayout,
              let record = try? JSONDecoder().decode(CompressedWorkspaceSyncRecord.self, from: data),
              record.size > 0, record.size <= CompressedWorkspaceSyncRecord.maxSize,
              !record.payload.isEmpty, record.payload.count <= CompressedWorkspaceSyncRecord.maxSize
        else { return nil }
        // One extra byte detects a dishonest size without permitting unbounded decompression.
        var plain = Data(count: record.size + 1)
        let capacity = plain.count
        let size = plain.withUnsafeMutableBytes { destination in
            record.payload.withUnsafeBytes { source in
                compression_decode_buffer(destination.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    source.bindMemory(to: UInt8.self).baseAddress!, record.payload.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard size == record.size else { return nil }
        plain.count = size
        guard let decoded = try? JSONDecoder().decode(Self.self, from: plain),
              decoded.kind == VaultEnvelope.workspaceLayout else { return nil }
        return decoded
    }
}

struct CompressedWorkspaceSyncRecord: Codable {
    var kind = VaultEnvelope.compressedWorkspaceLayout
    var size: Int
    var payload: Data
    static let maxSize = 16 * 1024 * 1024
}

/// This projection deliberately omits current selection, folding, panes and local-only
/// external app rows. JSON array keys avoid delimiter collisions in remote/session names.
public struct WorkspaceSyncProjection: Codable, Equatable, Sendable {
    public var fields: [String: Data] = [:]

    private struct IdentityPayload: Encodable {
        var machine: String
        var remoteMachines: [String: String]
    }
    private struct CaptureRequest: Encodable {
        var version = 1
        var method = "capture"
        var state: Workspaces
        var identity: IdentityPayload
        var excluding: [String]
    }
    private struct SnapshotRequest: Encodable {
        var version = 1
        var method = "snapshot"
        var fields: [String: Data]
        var current: Workspaces
        var identity: IdentityPayload
        var preserving: [String]
    }

    public init(_ workspaces: Workspaces, identity: WorkspaceSyncIdentity, excludingSessions: Set<String> = []) {
        fields = LayoutKernel.reduceEncodable("capture", CaptureRequest(
            state: workspaces,
            identity: IdentityPayload(machine: identity.machine, remoteMachines: identity.remoteMachines),
            excluding: excludingSessions.sorted()
        ), as: [String: Data].self)
    }

    private mutating func put<T: Encodable>(_ value: T?, at key: [String]) {
        guard let value, let data = try? Self.encoder.encode(value) else { return }
        fields[Self.key(key)] = data
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func key(_ path: [String]) -> String {
        String(data: try! encoder.encode(path), encoding: .utf8)!
    }

    static func path(_ key: String) -> [String] {
        (try? JSONDecoder().decode([String].self, from: Data(key.utf8))) ?? []
    }

    /// A live session's source broker can distinguish a layout deletion from a real
    /// session removal. Other machines' incomplete snapshots cannot make that decision.
    public func containsSession(_ id: String, identity: WorkspaceSyncIdentity) -> Bool {
        guard let canonical = identity.canonical(id) else { return false }
        return fields[Self.key(["session", canonical, "workspace"])] != nil
    }

    /// Apply only shared fields and keep per-device presentation and external rows. Unknown
    /// session machines keep a reversible placeholder until their relay record arrives.
    public func applying(to current: Workspaces, identity: WorkspaceSyncIdentity, preservingSessions: Set<String> = []) -> Workspaces {
        LayoutKernel.reduceEncodable("snapshot", SnapshotRequest(
            fields: fields,
            current: current,
            identity: IdentityPayload(machine: identity.machine, remoteMachines: identity.remoteMachines),
            preserving: preservingSessions.sorted()
        ), as: Workspaces.self)
    }

    /// Import the old per-machine snapshots once. Newer shared fields (including tombstones)
    /// take precedence; this lets an updated Mac display an older Mac's existing groups.
    public static func legacy(_ sidebars: [SyncedSidebar], remotes: [String: String]) -> Self {
        var fields: [String: Data] = [:]
        for sidebar in sidebars {
            let machine = "mac-" + String(sidebar.machine.filter {
                $0.isASCII && ($0.isLetter || $0.isNumber)
            }.prefix(12))
            var layout = SidebarLayout()
            var members = Set<String>()
            var ancestors: [String] = []
            var order = 0
            for node in sidebar.nodes {
                let depth = max(0, node.depth)
                if ancestors.count > depth { ancestors.removeLast(ancestors.count - depth) }
                if node.isFolder {
                    layout.folders.append(.init(id: node.id, name: node.name,
                        parent: ancestors.last, order: order))
                    ancestors.append(node.id)
                } else {
                    members.insert(node.id)
                    layout.placement[node.id] = ancestors.last
                    layout.order[node.id] = order
                }
                order += 1
            }
            layout.mergedContainers = Set(layout.folders.map(\.id)).union([SidebarLayout.rootContainerKey])
            let workspace = Workspace(id: sidebar.workspace, name: sidebar.workspaceName,
                layout: layout, members: members)
            var projection = Self(Workspaces(list: [workspace]), identity: .init(machine: machine, remoteMachines: remotes))
            projection.put(sidebar.order ?? 0, at: ["workspace", sidebar.workspace, "order"])
            fields.merge(projection.fields) { old, _ in old }
        }
        return Self(fields: fields)
    }

    init(fields: [String: Data]) { self.fields = fields }
}

/// Persist the last materialized projection so edits made while offline or by another local
/// process are differences, rather than a stale whole-tree overwrite after app restart.
public enum WorkspaceSyncBaseline {
    public static func url() -> URL {
        URL(fileURLWithPath: Paths.root()).appendingPathComponent("workspace-sync-baseline.json")
    }
    public static func load() -> WorkspaceSyncProjection? {
        (try? Data(contentsOf: url())).flatMap { try? JSONDecoder().decode(WorkspaceSyncProjection.self, from: $0) }
    }
    public static func save(_ value: WorkspaceSyncProjection) {
        guard let data = try? WorkspaceSyncProjection.encoder.encode(value) else { return }
        do {
            try data.write(to: url(), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url().path)
        } catch { NSLog("ctx: workspace 同步基线保存失败：%@", String(describing: error)) }
    }
}
