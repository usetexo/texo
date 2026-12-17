import Foundation

/// Foundation follows CommonMark's punctuation flanking rules, so e.g.
/// for CJK prose while keeping Foundation responsible for nesting and links.
public enum AgentMarkdownStrong {
    public static func repair(_ parsed: AttributedString, source: String) -> AttributedString {
        // Ordinary prose and successfully parsed emphasis keep the fast path.
        guard source.contains("**"), source.contains(where: isCJK),
              String(parsed.characters).contains("**") else { return parsed }
        guard let positioned = try? AttributedString(
            markdown: source,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                           failurePolicy: .returnPartiallyParsedIfPossible,
                           appliesSourcePositionAttributes: true)) else { return parsed }

        var insertions = Set<String.Index>()
        for run in positioned.runs {
            // Source positions exclude link destinations. Code and autolinks
            // keep their literal contents; neither is an emphasis delimiter.
            guard run.link == nil, run.inlinePresentationIntent?.contains(.code) != true,
                  let position = run.markdownSourcePosition,
                  var range = Range(position, in: source) else { continue }
            // cmark may pair the middle two delimiters of adjacent broken
            // immediately surrounding a text run, so all four boundaries are
            // normalized together on the second parse.
            if let lower = source.index(range.lowerBound, offsetBy: -2, limitedBy: source.startIndex),
               source[lower..<range.lowerBound] == "**" {
                range = lower..<range.upperBound
            }
            if let upper = source.index(range.upperBound, offsetBy: 2, limitedBy: source.endIndex),
               source[range.upperBound..<upper] == "**" {
                range = range.lowerBound..<upper
            }
            var i = range.lowerBound
            while i < range.upperBound {
                let next = source.index(after: i)
                guard source[i] == "*", next < range.upperBound, source[next] == "*" else {
                    i = next
                    continue
                }
                let end = source.index(after: next)
                let before = i > source.startIndex ? source[source.index(before: i)] : " "
                let after = end < source.endIndex ? source[end] : " "
                // Only double asterisks. Leave triple emphasis, star runs and
                // escaped literals to the standard parser.
                if before != "*", after != "*", !isEscaped(i, in: source) {
                    if isCJK(before), after.isPunctuation { insertions.insert(end) }
                    if before.isPunctuation, isCJK(after) { insertions.insert(i) }
                }
                i = end
            }
        }
        guard !insertions.isEmpty else { return parsed }

        // A private-use scalar acts as a word character next to punctuation.
        // Choose one absent from the source, then remove only this temporary
        // character from the attributed result; visible text gains no spaces.
        guard let scalar = (0xE000...0xF8FF).lazy.compactMap(Unicode.Scalar.init)
            .first(where: { !source.unicodeScalars.contains($0) }) else { return parsed }
        let marker = String(scalar)
        var normalized = source
        for index in insertions.sorted(by: >) { normalized.insert(contentsOf: marker, at: index) }
        guard var result = try? AttributedString(
            markdown: normalized,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                           failurePolicy: .returnPartiallyParsedIfPossible)) else { return parsed }
        let markers = result.characters.indices.filter { result.characters[$0] == Character(marker) }
        for index in markers.reversed() {
            result.removeSubrange(index..<result.index(afterCharacter: index))
        }
        return result
    }

    private static func isEscaped(_ index: String.Index, in source: String) -> Bool {
        var start = index
        var count = 0
        while start > source.startIndex {
            let previous = source.index(before: start)
            guard source[previous] == "\\" else { break }
            count += 1
            start = previous
        }
        return count % 2 == 1
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
                 0x20000...0x323AF, // Han, including supplementary extensions
                 0x3040...0x30FF, 0x31F0...0x31FF, // Hiragana / Katakana
                 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF: // Hangul
                return true
            default: return false
            }
        }
    }
}
