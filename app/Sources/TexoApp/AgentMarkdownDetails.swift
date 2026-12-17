import Foundation

struct AgentMarkdownDetails: Equatable, Sendable {
    let summary: String
    let body: String
    let defaultExpanded: Bool

    struct Opening {
        let remainder: Substring
        let expanded: Bool
    }

    static func opening(_ raw: Substring) -> Opening? {
        guard !raw.hasPrefix("    "), !raw.hasPrefix("\t") else { return nil }
        let text = raw.drop(while: { $0 == " " || $0 == "\t" })
        guard let token = tag(text, name: "details", closing: false) else { return nil }
        return Opening(remainder: text[token.end...], expanded: hasOpenAttribute(token.attributes))
    }

    private static func hasOpenAttribute(_ attributes: Substring) -> Bool {
        var rest = attributes
        while !rest.isEmpty {
            rest = rest.drop(while: { $0.isWhitespace })
            let name = rest.prefix(while: { !$0.isWhitespace && $0 != "=" })
            if name.lowercased() == "open" { return true }
            guard !name.isEmpty else { return false }
            rest = rest.dropFirst(name.count).drop(while: { $0.isWhitespace })
            guard rest.first == "=" else { continue }
            rest = rest.dropFirst().drop(while: { $0.isWhitespace })
            if let quote = rest.first, quote == "\"" || quote == "'" {
                rest = rest.dropFirst().drop(while: { $0 != quote })
                if !rest.isEmpty { rest = rest.dropFirst() }
            } else { rest = rest.drop(while: { !$0.isWhitespace }) }
        }
        return false
    }

    static func read(_ lines: [Substring], from start: Int) -> (value: Self, next: Int, suffix: Substring?)? {
        guard let first = opening(lines[start]) else { return nil }
        var depth = 1
        var body: [Substring] = []
        var codeFence: (Character, Int)?
        for index in start..<lines.count {
            let line = index == start ? first.remainder : lines[index]
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let (marker, count) = codeFence {
                body.append(line)
                let run = trimmed.prefix(while: { $0 == marker }).count
                if run >= count, trimmed.dropFirst(run).allSatisfy({ $0.isWhitespace }) { codeFence = nil }
                continue
            }
            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let count = trimmed.prefix(while: { $0 == marker }).count
                if count >= 3 { codeFence = (marker, count); body.append(line); continue }
            }
            if line.hasPrefix("    ") || line.hasPrefix("\t") { body.append(line); continue }
            var cursor = line.startIndex
            var inlineCode: Int?
            while cursor < line.endIndex {
                if inlineCode == nil, line[cursor] == "\\" {
                    cursor = line.index(after: cursor)
                    if cursor < line.endIndex { cursor = line.index(after: cursor) }
                    continue
                }
                if line[cursor] == "`" {
                    let count = line[cursor...].prefix(while: { $0 == "`" }).count
                    if inlineCode == count { inlineCode = nil }
                    else if inlineCode == nil { inlineCode = count }
                    cursor = line.index(cursor, offsetBy: count)
                    continue
                }
                if inlineCode == nil, line[cursor] == "<" {
                    if let token = tag(line[cursor...], name: "details", closing: true) {
                        depth -= 1
                        if depth == 0 {
                            body.append(line[..<cursor])
                            return (make(body.joined(separator: "\n"), expanded: first.expanded),
                                    index + 1, line[token.end...])
                        }
                        cursor = token.end
                        continue
                    }
                    if let token = tag(line[cursor...], name: "details", closing: false) {
                        depth += 1
                        cursor = token.end
                        continue
                    }
                }
                cursor = line.index(after: cursor)
            }
            body.append(line)
        }
        return (make(body.joined(separator: "\n"), expanded: first.expanded), lines.count, nil)
    }

    private static func make(_ source: String, expanded: Bool) -> Self {
        let text = source.drop(while: { $0.isWhitespace })
        guard let head = tag(text, name: "summary", closing: false) else {
            return Self(summary: "Details", body: source, defaultExpanded: expanded)
        }
        let after = text[head.end...]
        if let close = after.range(of: "</summary", options: .caseInsensitive),
           let tail = tag(after[close.lowerBound...], name: "summary", closing: true) {
            let summary = after[..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            return Self(summary: summary.isEmpty ? "Details" : summary,
                        body: String(after[tail.end...]), defaultExpanded: expanded)
        }
        let summary = after.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(summary: summary.isEmpty ? "Details" : summary, body: "", defaultExpanded: expanded)
    }

    private static func tag(_ source: Substring, name: String, closing: Bool)
        -> (end: String.Index, attributes: Substring)? {
        let prefix = closing ? "</" + name : "<" + name
        guard source.prefix(prefix.count).lowercased() == prefix else { return nil }
        let attributesStart = source.index(source.startIndex, offsetBy: prefix.count)
        guard attributesStart < source.endIndex,
              source[attributesStart] == ">" || source[attributesStart].isWhitespace else { return nil }
        var cursor = attributesStart
        var quote: Character?
        while cursor < source.endIndex {
            let character = source[cursor]
            if let delimiter = quote {
                if character == delimiter { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                let attributes = source[attributesStart..<cursor]
                guard !closing || attributes.allSatisfy({ $0.isWhitespace }) else { return nil }
                return (source.index(after: cursor), attributes)
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }
}
