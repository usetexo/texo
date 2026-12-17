import Foundation

/// A bounded, layered subset of Mermaid. Reject the entire diagram if a statement
/// or edge can't be represented faithfully, so the code block stays available.
struct AgentFlowchart: Equatable, Sendable {
    struct Edge: Equatable, Sendable {
        let from: Int
        let to: Int
    }

    let horizontal: Bool
    let reversed: Bool
    let labels: [String]
    let layers: [[Int]]
    let edges: [Edge]

    // Match one node at the current offset. Leave the two dashes in "-->" for
    // the connector, while accepting hyphenated identifiers and Unicode labels.
    private static let node = try! NSRegularExpression(
        pattern: #"([\p{L}\p{N}_]+(?:-[\p{L}\p{N}_]+)*)[ \t]*(?:\[(?:"([^"]+)"|([^\[\]"]+))\])?[ \t]*"#
    )

    static func parse(_ source: String) -> Self? {
        guard source.hasPrefix("flowchart") || source.hasPrefix("graph") ||
                source.first?.isWhitespace == true || source.hasPrefix("%%"),
              source.utf8.count <= 16_384 else { return nil }
        let lines = source.split(whereSeparator: \.isNewline).map { $0.drop(while: \.isWhitespace) }
        guard !lines.contains(where: { $0.hasPrefix("%%{") }) else { return nil }
        var statements = lines.filter { !$0.hasPrefix("%%") }
            .flatMap { $0.split(separator: ";") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }[...]
        guard let header = statements.popFirst() else { return nil }
        let words = header.split(whereSeparator: \.isWhitespace)
        guard words.count == 2, words[0] == "flowchart" || words[0] == "graph",
              ["LR", "RL", "TD", "TB", "BT"].contains(words[1]) else { return nil }

        var ids: [String: Int] = [:]
        var labels: [String] = []
        var edges: [Edge] = []
        for statement in statements {
            var rest = NSRange(statement.startIndex..., in: statement)
            var previous: Int?
            while true {
                guard let match = node.firstMatch(in: statement, options: .anchored, range: rest),
                      let name = Range(match.range(at: 1), in: statement) else { return nil }
                let id = String(statement[name])
                let index = ids[id] ?? labels.count
                if index == labels.count {
                    guard index < 64 else { return nil }
                    ids[id] = index
                    labels.append(id)
                }
                if let label = Range(match.range(at: 2), in: statement) ?? Range(match.range(at: 3), in: statement) {
                    labels[index] = String(statement[label])
                }
                if let previous {
                    guard edges.count < 128 else { return nil }
                    edges.append(Edge(from: previous, to: index))
                }
                previous = index
                guard let consumed = Range(match.range, in: statement) else { return nil }
                let tail = statement[consumed.upperBound...]
                if tail.isEmpty { break }
                guard tail.hasPrefix("-->") else { return nil }
                rest = NSRange(tail.dropFirst(3).drop(while: \.isWhitespace).startIndex..., in: statement)
            }
        }
        guard !edges.isEmpty, labels.allSatisfy({ $0.utf8.count <= 256 }) else { return nil }

        // Topological layers keep branches and joins aligned. Don't route a
        // cycle or a shortcut through another node.
        var incoming = Array(repeating: 0, count: labels.count)
        var outgoing = Array(repeating: [Int](), count: labels.count)
        for edge in edges {
            incoming[edge.to] += 1
            outgoing[edge.from].append(edge.to)
        }
        var layer = labels.indices.filter { incoming[$0] == 0 }
        var layers: [[Int]] = []
        var ranks = Array(repeating: -1, count: labels.count)
        while !layer.isEmpty {
            var next: [Int] = []
            for index in layer {
                ranks[index] = layers.count
                for target in outgoing[index] {
                    incoming[target] -= 1
                    if incoming[target] == 0 { next.append(target) }
                }
            }
            layers.append(layer)
            layer = next
        }
        guard !ranks.contains(-1), edges.allSatisfy({ ranks[$0.to] == ranks[$0.from] + 1 }) else { return nil }
        return Self(horizontal: words[1] == "LR" || words[1] == "RL",
                    reversed: words[1] == "RL" || words[1] == "BT", labels: labels, layers: layers, edges: edges)
    }
}
