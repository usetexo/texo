import Foundation

/// Wire records contain a small header or one node. SidebarRecord remains a
/// materialized local view, never a repeatedly published tree.
struct SidebarFragment: Codable, Equatable {
    var kind = "sidebar-fragment-v2"
    var machine: String
    var workspace: String
    var slot: String
    var header: SidebarRecord?
    var node: SidebarRecord.Node?
    var position: Double?
    var updatedAt: Double
    var deleted: Bool?
    var canonical: String { "sidebar-fragment\nv2\n\(machine.lowercased())\n\(workspace)\n\(slot)" }
    static func slot(_ node: SidebarRecord.Node) -> String { "\(node.k)\n\(node.id)" }
    static func merge(_ a: Self, _ b: Self) -> Self {
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt ? a : b }
        return replicaOrdered(a, b) ? a : b
    }
    static func materialize(_ fragments: [Self]) -> [SidebarRecord] {
        Dictionary(grouping: fragments, by: { "\($0.machine.lowercased())/\($0.workspace)" }).values.compactMap { parts in
            guard let header = parts.first(where: { $0.slot == "header" }), var tree = header.header else { return nil }
            tree.deleted = header.deleted
            tree.nodes = parts.filter { $0.slot != "header" && $0.deleted != true && $0.node != nil }
                .sorted { ($0.position ?? 0, $0.slot) < ($1.position ?? 0, $1.slot) }.compactMap(\.node)
            tree.updatedAt = parts.map(\.updatedAt).max()
            return tree
        }
    }
}

/// Total order for equal logical timestamps. Both clients compare canonical JSON.
func replicaOrdered<T: Encodable>(_ a: T, _ b: T) -> Bool {
    func encoded(_ value: T) -> Data {
        let json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        return try! JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    return !encoded(a).lexicographicallyPrecedes(encoded(b))
}
