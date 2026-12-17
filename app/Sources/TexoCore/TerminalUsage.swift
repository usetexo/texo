import Foundation

/// A read-only projection of Claude's /usage dialog. Keep the original screen
/// on the interaction for inspection; unfamiliar pages keep terminal controls.
public struct TerminalUsage: Equatable, Sendable {
    public struct Detail: Equatable, Sendable {
        public let label: String
        public let value: String
    }

    public struct Window: Equatable, Sendable {
        public let label: String
        public let percent: Double?
        public let details: [String]
    }

    public struct Model: Equatable, Sendable {
        public let name: String
        public let cost: String?
        public let tokens: [Detail]
        public let details: String?
    }

    public let summary: [Detail]
    public let models: [Model]
    public let windows: [Window]
    public let notes: [String]

    public static func parse(_ screen: String) -> Self? {
        let lines = screen.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let header = lines.firstIndex(where: {
            $0.split(whereSeparator: \.isWhitespace).map(String.init) == ["Settings", "Status", "Config", "Usage", "Stats"]
        }) else { return nil }
        var summary: [Detail] = []
        var models: [Model] = []
        var windows: [Window] = []
        var notes: [String] = []
        var modelLines: [String] = []
        var inModels = false
        var window: (label: String, percent: Double?, details: [String])?
        func finishWindow() {
            if let current = window {
                windows.append(.init(label: current.label, percent: current.percent, details: current.details))
            }
            window = nil
        }
        for line in lines.dropFirst(header + 1) {
            if line.isEmpty || line.allSatisfy({ "─━╌═- │┃".contains($0) }) { continue }
            let lower = line.lowercased()
            if lower.hasPrefix("esc to ") || lower.hasPrefix("escape to ")
                || lower.hasPrefix("tab to ") || lower.hasPrefix("←/→") { continue }
            if line == "Session" { continue }
            if lower.hasPrefix("current session") || lower.hasPrefix("current week") || lower == "extra usage" {
                finishWindow()
                inModels = false
                window = (line, nil, [])
                continue
            }
            if window != nil {
                if line.unicodeScalars.allSatisfy({
                    CharacterSet.whitespaces.contains($0) || (0x2580...0x259F).contains($0.value)
                        || (0x2800...0x28FF).contains($0.value) || "[]|━─".unicodeScalars.contains($0)
                }) { continue }
                if let capture = captures(#"^[^\p{L}\p{N}%+.\-]*(\d+(?:\.\d+)?)%\s+used\s*(.*)$"#, line),
                   let percent = Double(capture[0]), (0...100).contains(percent) {
                    window?.percent = percent
                    if !capture[1].isEmpty { window?.details.append(capture[1]) }
                } else { window?.details.append(line) }
                continue
            }
            if line == "Usage by model:" { inModels = true; continue }
            if let field = captures(#"^(Total cost|Total duration \(API\)|Total duration \(wall\)|Total code changes|Prompt cache(?: \([^)]*\))?):\s*(.+)$"#, line) {
                inModels = false
                summary.append(.init(label: field[0], value: field[1]))
                continue
            }
            if inModels {
                if captures(#"^[\w.-]+:\s+.+$"#, line) != nil { modelLines.append(line) }
                else if !modelLines.isEmpty { modelLines[modelLines.count - 1] += " " + line }
                else { notes.append(line) }
            } else { notes.append(line) }
        }
        finishWindow()
        for line in modelLines {
            guard let row = captures(#"^([^:]+):\s+(.+)$"#, line) else { continue }
            var value = row[1]
            let cost = captures(#"\s*\((\$[^)]+)\)$"#, value)?.first
            if cost != nil { value = value.replacingOccurrences(of: #"\s*\(\$[^)]+\)$"#, with: "", options: .regularExpression) }
            let parts = value.components(separatedBy: ", ")
            var tokens: [Detail] = []
            var extra: [String] = []
            for part in parts {
                if let token = captures(#"^([\d.,]+[kKmMbB]?)\s+(input|output|cache read|cache write)$"#, part) {
                    tokens.append(.init(label: token[1], value: token[0]))
                } else { extra.append(part) }
            }
            models.append(.init(name: row[0], cost: cost, tokens: tokens, details: extra.isEmpty ? nil : extra.joined(separator: ", ")))
        }
        // A heading alone could be another settings tab. Never replace it with
        // an empty usage card, or turn arbitrary percentage prose into a quota.
        guard !summary.isEmpty || windows.contains(where: { $0.percent != nil }) else { return nil }
        return .init(summary: summary, models: models, windows: windows, notes: notes)
    }

    private static func captures(_ pattern: String, _ value: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: value).map { String(value[$0]) } ?? ""
        }
    }
}
