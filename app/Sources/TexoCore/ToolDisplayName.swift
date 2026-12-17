import Foundation

/// Format adapter identifiers only at presentation time. Dispatch, approval and history retain the original name.
public enum ToolDisplayName {
    private static let identifier = try! NSRegularExpression(pattern: #"mcp__[A-Za-z0-9_.-]*"#)

    public static func title(_ name: String) -> String {
        guard name.hasPrefix("mcp__") else { return name.isEmpty ? L10n.tr("Tool") : name }
        let parts = name.dropFirst(5).components(separatedBy: "__").map { part in
            part.split(whereSeparator: { "_-.".contains($0) }).map {
                $0.prefix(1).uppercased() + $0.dropFirst()
            }.joined(separator: " ")
        }
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }) else { return L10n.tr("External tool") }
        return parts.joined(separator: " · ")
    }

    public static func summary(_ text: String, name: String) -> String {
        if text.isEmpty { return title(name) }
        guard text.contains("mcp__") else { return text }
        let result = NSMutableString(string: text)
        for match in identifier.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
            result.replaceCharacters(in: match.range, with: title(result.substring(with: match.range)))
        }
        return result as String
    }
}
