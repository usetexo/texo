import Foundation

/// A complete Claude skill activity frame, not arbitrary prose mentioning a skill.
/// Callers must also establish that it came from a synthetic terminal preview.
public enum ClaudeTerminalActivity {
    /// Match native status grammar only. Wording, choices and unknown text stay
    /// part of the identity; this is not a general removal of spinner-like prose.
    public static func interactionSnapshot(_ screen: String) -> String {
        let rows = screen.components(separatedBy: .newlines)
        guard let footer = rows.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              footer.lowercased().contains("esc to cancel") else { return screen }
        return rows.filter { row in
            let text = row.trimmingCharacters(in: .whitespaces)
            guard let first = text.first, "✢✳✶✻✽✴".contains(first) else { return true }
            if text.lowercased().contains("esc to interrupt"), text.contains("…") || text.contains("...") || text.contains("tokens") { return false }
            return text.range(of: #"^[✢✳✶✻✽✴]\s+[A-Za-z]+ for (?:[0-9]+[hms])+(?: (?:[0-9]+[hms])+)* · done \S.*$"#,
                              options: .regularExpression) == nil
        }.joined(separator: "\n")
    }
    public static let pageChangedMessage = "终端页面已变化，请按更新后的卡片操作"
    public static func initializing(_ screen: String) -> Bool {
        let rows = screen.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard rows.count >= 2, let last = rows.last,
              last.hasPrefix("⎿") || last.hasPrefix("└") else { return false }
        let detail = last.dropFirst().trimmingCharacters(in: .whitespaces)
        guard detail == "Initializing…" || detail == "Initializing..." else { return false }
        let skill = rows[rows.count - 2].replacingOccurrences(of: "\u{fe0f}", with: "")
            .replacingOccurrences(of: "\u{fe0e}", with: "")
        return skill.range(of: #"^(?:⏺\s+)?Skill\([A-Za-z0-9_./:-]+\)$"#, options: .regularExpression) != nil
    }
    public struct Progress: Equatable, Sendable {
        public let name: String
        public let detail: String
        public let elapsed: String
        public let tokens: String
    }
    public static func matches(_ text: String) -> Bool { parse(text) != nil }
    public static func parse(_ text: String) -> Progress? {
        let rows = text.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        guard rows.count >= 2, rows[0] == "main",
              rows[1].hasPrefix("◯ ") || rows[1].hasPrefix("○ "),
              !text.contains("```"), !text.contains("~~~") else { return nil }
        let body = rows.dropFirst().joined(separator: " ")
        let parts = body.components(separatedBy: "·")
        guard parts.count == 2 else { return nil }
        let metric = parts[1].split(whereSeparator: \.isWhitespace).map(String.init)
        guard metric.count == 3, metric[0] == "↓", metric[2] == "tokens" else { return nil }
        let number = metric[1].replacingOccurrences(of: #"[kKmM]$"#, with: "", options: .regularExpression)
        guard number.range(of: #"^[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
        var left = parts[0].split(whereSeparator: \.isWhitespace).map(String.init)
        var durations: [String] = []
        while let last = left.last, last.range(of: #"^(?:[0-9]+[hms])+$"#, options: .regularExpression) != nil {
            left.removeLast(); durations.insert(last, at: 0)
        }
        guard !durations.isEmpty, left.count >= 3,
              left[1].range(of: #"^[A-Za-z0-9][A-Za-z0-9_./:-]*$"#, options: .regularExpression) != nil,
              !left.dropFirst().contains(where: { $0 == "◯" || $0 == "○" || $0 == "⏺" || $0 == "❯" }) else { return nil }
        return .init(name: left[1], detail: left.dropFirst(2).joined(separator: " "),
                     elapsed: durations.joined(separator: " "), tokens: metric[1])
    }
}
