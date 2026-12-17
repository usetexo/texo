import TexoCore
import os
import SwiftUI

///
///
enum AgentMarkdown {

    enum Block: Equatable, Sendable {
        case heading(Int, String)
        case paragraph(String)
        case visualization(AgentVisualization)
        case image(AgentMarkdownImage)
        case fileCitation(AgentFileCitation)
        case details(AgentMarkdownDetails)
        case code(String)
        case flowchart(String, AgentFlowchart)
        case bullets([String])
        case ordered(start: Int, [String])
        case quote(String)
        case rule
        case table([String], [[String]])
    }

    //
    //

    private static let space = UInt8(ascii: " ")
    private static let tab = UInt8(ascii: "\t")
    private static let pipe = UInt8(ascii: "|")
    private static let dash = UInt8(ascii: "-")
    private static let hash = UInt8(ascii: "#")
    private static let gt = UInt8(ascii: ">")
    private static let colon = UInt8(ascii: ":")
    private static let backtick = UInt8(ascii: "`")
    private static let cr = UInt8(ascii: "\r")

    @inline(__always)
    private static func blank(_ b: UInt8) -> Bool { b == space || b == tab || b == cr }

    @inline(__always)
    private static func trim(_ s: Substring) -> Substring {
        let u = s.utf8
        var lo = u.startIndex
        var hi = u.endIndex
        while lo < hi, blank(u[lo]) { lo = u.index(after: lo) }
        while hi > lo {
            let p = u.index(before: hi)
            if blank(u[p]) { hi = p } else { break }
        }
        return s[lo ..< hi]
    }

    @inline(__always)
    private static func has(_ s: Substring, _ byte: UInt8) -> Bool { s.utf8.contains(byte) }

    @inline(__always)
    private static func fence(_ t: Substring) -> Bool {
        guard let marker = t.utf8.first, marker == backtick || marker == UInt8(ascii: "~") else { return false }
        var n = 0
        for b in t.utf8 {
            if b != marker { break }
            n += 1
            if n == 3 { return true }
        }
        return false
    }

    @inline(__always)
    private static func rule(_ t: Substring) -> Bool {
        var first: UInt8 = 0
        var n = 0
        for b in t.utf8 {
            if n == 0 {
                guard b == dash || b == UInt8(ascii: "*") || b == UInt8(ascii: "_") else { return false }
                first = b
            } else if b != first {
                return false
            }
            n += 1
        }
        return n >= 3
    }

    @inline(__always)
    private static func tableSeparator(_ t: Substring) -> Bool {
        var sawPipe = false
        var sawDash = false
        for b in t.utf8 {
            switch b {
            case pipe: sawPipe = true
            case dash: sawDash = true
            case colon, space, tab: break
            default: return false
            }
        }
        return sawPipe && sawDash
    }

    private struct Line {
        let raw: Substring
        let trimmed: Substring
        let isFence: Bool
        let isRule: Bool
        let isTableSeparator: Bool
        let hasPipe: Bool
        let headingLevel: Int   // Zero for non-heading text
        let isQuote: Bool
        let bullet: String?
        let numbered: (number: Int, body: String)?
        let visualization: AgentVisualization?
        let image: AgentMarkdownImage?
        let fileCitation: AgentFileCitation?
        let details: AgentMarkdownDetails.Opening?

        var isBlank: Bool { trimmed.isEmpty }
        var startsBlock: Bool {
            isBlank || isFence || isRule || headingLevel > 0 || isQuote
                || bullet != nil || numbered != nil || visualization != nil || image != nil || details != nil
                || fileCitation != nil
        }
    }

    private static func scan(_ raw: Substring) -> Line {
        let t = trim(raw)
        var level = 0
        var hashes = 0
        for b in t.utf8 {
            if b == hash { hashes += 1; continue }
            if b == space, hashes >= 1, hashes <= 6 { level = hashes }
            break
        }
        return Line(
            raw: raw,
            trimmed: t,
            isFence: fence(t),
            isRule: rule(t),
            isTableSeparator: tableSeparator(t),
            hasPipe: has(raw, pipe),
            headingLevel: level,
            isQuote: t.utf8.first == gt,
            bullet: bulletBody(raw),
            numbered: numberedBody(raw),
            visualization: !t.utf8.starts(with: [0xee, 0x88, 0x80])
                || raw.utf8.starts(with: [space, space, space, space]) || raw.utf8.first == tab
                ? nil : AgentVisualization.parse(String(t)),
            image: t.utf8.starts(with: [UInt8(ascii: "!"), UInt8(ascii: "[")])
                && !raw.utf8.starts(with: [space, space, space, space]) && raw.utf8.first != tab
                ? AgentMarkdownImage.parse(String(t)) : nil,
            fileCitation: t.utf8.first == colon
                && !raw.utf8.starts(with: [space, space, space, space]) && raw.utf8.first != tab
                ? AgentFileCitation.parse(String(t)) : nil,
            details: t.utf8.first == UInt8(ascii: "<") ? AgentMarkdownDetails.opening(raw) : nil
        )
    }

    private static func cells(_ raw: Substring) -> [String] {
        var t = trim(raw)
        if t.utf8.first == pipe { t = t.dropFirst() }
        if t.utf8.last == pipe { t = t.dropLast() }
        return t.split(separator: "|", omittingEmptySubsequences: false).map { String(trim($0)) }
    }

    private static func numberedBody(_ raw: Substring) -> (number: Int, body: String)? {
        let t = raw.drop { $0 == " " }
        let digits = t.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 9 else { return nil }
        let rest = t.dropFirst(digits.count)
        guard let mark = rest.first, mark == "." || mark == ")" else { return nil }
        let after = rest.dropFirst()
        guard after.first == " " else { return nil }
        return (Int(digits) ?? 1, String(after.drop { $0 == " " }))
    }

    private static func bulletBody(_ raw: Substring) -> String? {
        let t = raw.drop { $0 == " " }
        guard let mark = t.first, mark == "-" || mark == "*" || mark == "+" else { return nil }
        let after = t.dropFirst()
        guard after.first == " " else { return nil }
        return String(after.drop { $0 == " " })
    }


    private struct ParseCacheEntry: Sendable {
        let source: String
        let cutUTF8Offset: Int
        let prefixBlocks: [Block]
        let fullBlocks: [Block]
    }

    private struct ParseCacheStore {
        static let exactCapacity = 128
        static let maxUTF8Bytes = 2 * 1024 * 1024
        static let prefixCapacity = 8

        var exact: [String: [Block]] = [:]
        var exactRing: [String?] = Array(repeating: nil, count: exactCapacity)
        var exactCursor = 0
        var exactBytes = 0
        var prefixes: [ParseCacheEntry] = []

        mutating func removeExact(source: String) {
            guard exact.removeValue(forKey: source) != nil else { return }
            exactBytes = max(0, exactBytes - source.utf8.count)
            for idx in exactRing.indices where exactRing[idx] == source {
                exactRing[idx] = nil
            }
        }

        mutating func insertExact(source: String, blocks: [Block]) {
            let sourceBytes = source.utf8.count
            guard sourceBytes <= Self.maxUTF8Bytes else { return }
            if exact[source] != nil {
                exact[source] = blocks
                return
            }
            while exactBytes + sourceBytes > Self.maxUTF8Bytes {
                var evictedAny = false
                for step in 0 ..< Self.exactCapacity {
                    let slot = (exactCursor + step) % Self.exactCapacity
                    if let victim = exactRing[slot] {
                        exactRing[slot] = nil
                        if exact.removeValue(forKey: victim) != nil {
                            exactBytes = max(0, exactBytes - victim.utf8.count)
                            evictedAny = true
                            break
                        }
                    }
                }
                if !evictedAny {
                    exact.removeAll()
                    exactBytes = 0
                    break
                }
            }
            if let evicted = exactRing[exactCursor] {
                if exact.removeValue(forKey: evicted) != nil {
                    exactBytes = max(0, exactBytes - evicted.utf8.count)
                }
            }
            exactRing[exactCursor] = source
            exactCursor = (exactCursor + 1) % Self.exactCapacity
            exact[source] = blocks
            exactBytes += sourceBytes
        }

        mutating func insertPrefix(_ entry: ParseCacheEntry) {
            if let idx = prefixes.firstIndex(where: {
                ($0.cutUTF8Offset > 0 && entry.cutUTF8Offset >= $0.cutUTF8Offset &&
                 hasMatchingUTF8Prefix(entry.source, cached: $0.source, count: $0.cutUTF8Offset))
                    || $0.source == entry.source
            }) {
                prefixes[idx] = entry
            } else {
                if prefixes.count >= Self.prefixCapacity { prefixes.removeFirst() }
                prefixes.append(entry)
            }
        }

        mutating func purge() {
            exact.removeAll(keepingCapacity: false)
            exactRing = Array(repeating: nil, count: Self.exactCapacity)
            exactCursor = 0
            exactBytes = 0
            prefixes.removeAll(keepingCapacity: false)
        }
    }

    private static let parseCache = OSAllocatedUnfairLock<ParseCacheStore>(initialState: ParseCacheStore())

    static func purgeCaches() {
        parseCache.withLock { $0.purge() }
    }

    private static func hasMatchingUTF8Prefix(_ source: String, cached: String, count: Int) -> Bool {
        guard count > 0, source.utf8.count >= count, cached.utf8.count >= count else { return false }
        let a = source.utf8
        let b = cached.utf8
        if let result = a.withContiguousStorageIfAvailable({ bufA in
            b.withContiguousStorageIfAvailable { bufB in
                memcmp(bufA.baseAddress!, bufB.baseAddress!, count) == 0
            }
        }) ?? nil {
            return result
        }
        return a.prefix(count).elementsEqual(b.prefix(count))
    }

    static func parse(_ source: String) -> [Block] {
        guard source.utf8.count >= 128 else {
            return parseSlice(source[...]).blocks
        }
        enum Lookup {
            case exact([Block])
            case prefix(ParseCacheEntry)
            case miss
        }
        let lookup: Lookup = parseCache.withLock { store in
            if let cached = store.exact[source] {
                return .exact(cached)
            }
            var bestPrefix: ParseCacheEntry?
            for entry in store.prefixes.reversed() {
                if entry.cutUTF8Offset > 0,
                   source.utf8.count >= entry.cutUTF8Offset,
                   entry.cutUTF8Offset > (bestPrefix?.cutUTF8Offset ?? 0),
                   hasMatchingUTF8Prefix(source, cached: entry.source, count: entry.cutUTF8Offset) {
                    bestPrefix = entry
                }
            }
            if let bestPrefix { return .prefix(bestPrefix) }
            return .miss
        }
        if case .exact(let blocks) = lookup {
            return blocks
        }
        let hit: (entry: ParseCacheEntry, exact: Bool)? = if case .prefix(let entry) = lookup {
            (entry, false)
        } else {
            nil
        }
        let result: [Block]
        let globalCutUTF8: Int
        let globalPrefixBlocks: [Block]
        if let hit {
            let cutIndex = source.utf8.index(source.utf8.startIndex, offsetBy: hit.entry.cutUTF8Offset)
            let suffix = parseSlice(source[cutIndex...])
            result = hit.entry.prefixBlocks + suffix.blocks
            if suffix.cutBlockCount > 0, suffix.cutLocalUTF8 > 0 {
                globalCutUTF8 = hit.entry.cutUTF8Offset + suffix.cutLocalUTF8
                globalPrefixBlocks = Array(result.prefix(hit.entry.prefixBlocks.count + suffix.cutBlockCount))
            } else {
                globalCutUTF8 = hit.entry.cutUTF8Offset
                globalPrefixBlocks = hit.entry.prefixBlocks
            }
        } else {
            let parsed = parseSlice(source[...])
            result = parsed.blocks
            globalCutUTF8 = parsed.cutLocalUTF8
            globalPrefixBlocks = parsed.cutBlockCount > 0 ? Array(result.prefix(parsed.cutBlockCount)) : []
        }
        let newEntry = ParseCacheEntry(source: source, cutUTF8Offset: globalCutUTF8,
                                       prefixBlocks: globalPrefixBlocks, fullBlocks: result)
        parseCache.withLock { store in
            if let hit, hit.entry.source != source {
                store.removeExact(source: hit.entry.source)
            }
            store.insertExact(source: source, blocks: result)
            if globalCutUTF8 > 0 {
                store.insertPrefix(newEntry)
            }
        }
        return result
    }

    private static func parseSlice(_ slice: Substring) -> (blocks: [Block], cutLocalUTF8: Int, cutBlockCount: Int) {
        var blocks: [Block] = []
        var raw = slice.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
        var lines = raw.map(scan)
        var i = 0
        var maxLookaheadLine = -1
        var checkpointLine = 0
        var checkpointBlockCount = 0

        while i < lines.count {
            if !blocks.isEmpty, i > maxLookaheadLine {
                let start = lines[i].raw.startIndex
                if start > slice.startIndex, slice.utf8[slice.utf8.index(before: start)] == UInt8(ascii: "\n") {
                    checkpointLine = i
                    checkpointBlockCount = blocks.count
                }
            }
            let line = lines[i]

            if line.isFence {
                let indent = line.raw.utf8.prefix { $0 == space }.count
                i += 1
                var body: [Substring] = []
                let marker = line.trimmed.utf8.first!
                let length = line.trimmed.utf8.prefix { $0 == marker }.count
                while i < lines.count {
                    let next = lines[i].trimmed.utf8
                    let count = next.prefix { $0 == marker }.count
                    if count >= length, next.dropFirst(count).allSatisfy(blank) { break }
                    let rawLine = lines[i].raw
                    if indent > 0 {
                        var dropped = 0
                        var idx = rawLine.utf8.startIndex
                        while dropped < indent, idx < rawLine.utf8.endIndex, rawLine.utf8[idx] == space {
                            idx = rawLine.utf8.index(after: idx)
                            dropped += 1
                        }
                        body.append(rawLine[idx...])
                    } else {
                        body.append(rawLine)
                    }
                    i += 1
                }
                let closed = i < lines.count
                if closed {
                    i += 1
                    maxLookaheadLine = max(maxLookaheadLine, i - 1)
                } else {
                    maxLookaheadLine = lines.count
                }
                let source = body.joined(separator: "\n")
                // Keep streaming and explicitly non-Mermaid fences as ordinary code.
                let language = trim(line.trimmed.dropFirst(length))
                if closed, language.isEmpty || language.lowercased() == "mermaid",
                   let chart = AgentFlowchart.parse(source) {
                    blocks.append(.flowchart(source, chart))
                } else {
                    blocks.append(.code(source))
                }
                continue
            }
            if line.details != nil, let result = AgentMarkdownDetails.read(raw, from: i) {
                blocks.append(.details(result.value))
                i = result.next
                if let suffix = result.suffix, !trim(suffix).isEmpty {
                    raw.insert(suffix, at: i)
                    lines.insert(scan(suffix), at: i)
                    maxLookaheadLine = max(maxLookaheadLine, i)
                } else {
                    maxLookaheadLine = max(maxLookaheadLine, i - 1)
                }
                continue
            }
            if let visualization = line.visualization {
                blocks.append(.visualization(visualization))
                i += 1
                maxLookaheadLine = max(maxLookaheadLine, i - 1)
                continue
            }
            if let image = line.image {
                blocks.append(.image(image))
                i += 1
                maxLookaheadLine = max(maxLookaheadLine, i - 1)
                continue
            }
            if let citation = line.fileCitation {
                blocks.append(.fileCitation(citation))
                i += 1
                maxLookaheadLine = max(maxLookaheadLine, i - 1)
                continue
            }
            if line.isBlank {
                i += 1
                maxLookaheadLine = max(maxLookaheadLine, i - 1)
                continue
            }
            if line.isRule {
                blocks.append(.rule)
                i += 1
                maxLookaheadLine = max(maxLookaheadLine, i - 1)
                continue
            }

            if line.headingLevel > 0 {
                let body = line.trimmed.dropFirst(line.headingLevel)
                blocks.append(.heading(min(line.headingLevel, 3), String(trim(body))))
                i += 1
                maxLookaheadLine = max(maxLookaheadLine, i - 1)
                continue
            }

            if line.hasPipe, i + 1 < lines.count {
                maxLookaheadLine = max(maxLookaheadLine, i + 1)
                if lines[i + 1].isTableSeparator {
                    let head = cells(line.raw)
                    i += 2
                    var rows: [[String]] = []
                    while i < lines.count, lines[i].hasPipe, !lines[i].isBlank {
                        rows.append(cells(lines[i].raw)); i += 1
                    }
                    maxLookaheadLine = max(maxLookaheadLine, i < lines.count ? i : lines.count)
                    blocks.append(.table(head, rows))
                    continue
                }
            }

            if line.isQuote {
                var buf: [Substring] = []
                while i < lines.count, lines[i].isQuote {
                    let t = lines[i].trimmed.dropFirst()
                    buf.append(t.utf8.first == space ? t.dropFirst() : t)
                    i += 1
                }
                maxLookaheadLine = max(maxLookaheadLine, i < lines.count ? i : lines.count)
                blocks.append(.quote(buf.joined(separator: "\n")))
                continue
            }

            if line.bullet != nil || line.numbered != nil {
                let ordered = line.numbered != nil
                let start = line.numbered?.number ?? 1
                var buf: [String] = []
                var maxListPeek = i
                while i < lines.count {
                    if lines[i].isBlank {
                        var j = i
                        while j < lines.count, lines[j].isBlank { j += 1 }
                        maxListPeek = max(maxListPeek, j < lines.count ? j : lines.count)
                        let sameKind = j < lines.count
                            && (ordered ? lines[j].numbered != nil : lines[j].bullet != nil)
                        guard sameKind else { break }
                        i = j
                        continue
                    }
                    maxListPeek = max(maxListPeek, i)
                    guard let body = ordered ? lines[i].numbered?.body : lines[i].bullet
                    else { break }
                    var text = body
                    i += 1
                    while i < lines.count, lines[i].raw.utf8.starts(with: [space, space]),
                          !lines[i].isBlank, !lines[i].isFence,
                          lines[i].bullet == nil, lines[i].numbered == nil {
                        maxListPeek = max(maxListPeek, i)
                        text += "\n" + String(lines[i].trimmed)
                        i += 1
                    }
                    if i < lines.count { maxListPeek = max(maxListPeek, i) }
                    else { maxListPeek = lines.count }
                    buf.append(text)
                }
                maxLookaheadLine = max(maxLookaheadLine, i < lines.count ? maxListPeek : lines.count)
                blocks.append(ordered ? .ordered(start: start, buf) : .bullets(buf))
                continue
            }

            //
            //
            let start = i
            var buf: [Substring] = [lines[i].raw]
            i += 1
            while i < lines.count {
                let l = lines[i]
                if l.startsBlock {
                    maxLookaheadLine = max(maxLookaheadLine, i)
                    break
                }
                if l.hasPipe, i + 1 < lines.count {
                    maxLookaheadLine = max(maxLookaheadLine, i + 1)
                    if lines[i + 1].isTableSeparator { break }
                } else {
                    maxLookaheadLine = max(maxLookaheadLine, i)
                }
                buf.append(l.raw)
                i += 1
            }
            if i == lines.count { maxLookaheadLine = lines.count }
            assert(i > start, "段落分支没有推进")
            blocks.append(.paragraph(buf.joined(separator: "\n")))
        }
        let cutLocalUTF8 = checkpointLine > 0 && checkpointBlockCount > 0
            ? slice.utf8.distance(from: slice.startIndex, to: lines[checkpointLine].raw.startIndex)
            : 0
        return (blocks, cutLocalUTF8, checkpointBlockCount)
    }

    ///
    static func inline(_ s: String) -> AttributedString {
        if !mightBeMarkup(s) { return AttributedString(s) }
        var out = (try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                           failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? AttributedString(s)
        out = AgentMarkdownStrong.repair(out, source: s)
        trimAutolinks(&out)
        restoreEatenEmphasis(&out)
        return out
    }

    @inline(__always)
    private static func mightBeMarkup(_ s: String) -> Bool {
        for b in s.utf8 {
            switch b {
            case UInt8(ascii: "*"), UInt8(ascii: "_"), backtick, UInt8(ascii: "["),
                 UInt8(ascii: "]"), UInt8(ascii: "~"), UInt8(ascii: "<"), UInt8(ascii: ">"),
                 UInt8(ascii: "&"), UInt8(ascii: "\\"), colon, UInt8(ascii: "!"):
                return true
            default: continue
            }
        }
        return false
    }

    ///
    ///
    /// ```
    /// ```
    ///
    ///
    static func trimAutolinks(_ s: inout AttributedString) {
        var cuts: [(Range<AttributedString.Index>, URL?)] = []
        for run in s.runs {
            guard run.link != nil else { continue }
            let piece = String(s[run.range].characters)
            guard piece.hasPrefix("http") else { continue }
            guard let cut = overrun(piece) else { continue }
            let mid = s.index(run.range.lowerBound, offsetByCharacters: cut)
            cuts.append((mid ..< run.range.upperBound, nil))
            cuts.append((run.range.lowerBound ..< mid, URL(string: String(piece.prefix(cut)))))
        }
        for (range, url) in cuts { s[range].link = url }
    }

    private static func overrun(_ text: String) -> Int? {
        for (i, c) in text.enumerated() where !c.isASCII {
            if c.isPunctuation || c.isSymbol || c.isWhitespace { return i }
        }
        return nil
    }


    ///
    ///
    /// ```
    /// ```
    ///
    ///
    static func restoreEatenEmphasis(_ s: inout AttributedString) {
        for _ in 0..<64 {
            guard let fix = eatenEmphasis(in: s) else { return }
            s = fix.applied(to: s)
        }
    }

    private struct EatenEmphasis {
        let open: Range<AttributedString.Index>
        let close: Range<AttributedString.Index>
        let link: Range<AttributedString.Index>
        let intent: InlinePresentationIntent

        func applied(to s: AttributedString) -> AttributedString {
            var body = AttributedString(s[open.upperBound ..< close.lowerBound])
            for run in body.runs.map({ (range: $0.range, intent: $0.inlinePresentationIntent, link: $0.link) }) {
                body[run.range].inlinePresentationIntent = (run.intent ?? []).union(intent)
                if run.link != nil, let url = URL(string: String(body[run.range].characters)) {
                    body[run.range].link = url
                }
            }
            var tail = AttributedString(s[close.upperBound ..< link.upperBound])
            for range in tail.runs.filter({ $0.link != nil }).map(\.range) { tail[range].link = nil }
            return AttributedString(s[..<open.lowerBound]) + body + tail + AttributedString(s[link.upperBound...])
        }
    }

    private static func eatenEmphasis(in s: AttributedString) -> EatenEmphasis? {
        for run in s.runs {
            guard run.link != nil else { continue }
            let text = String(s[run.range].characters)
            guard isAutolinkText(text) else { continue }
            for ch in delimiterChars {
                guard let tail = lastDelimiterRun(ch, in: text), tail.count <= 3 else { continue }
                let closeStart = s.index(run.range.lowerBound, offsetByCharacters: tail.offset)
                let close = closeStart ..< s.index(closeStart, offsetByCharacters: tail.count)
                guard let open = openingRun(in: s, before: run.range.lowerBound, char: ch, length: tail.count),
                      canOpen(s, at: open, char: ch), canClose(s, at: close, char: ch)
                else { continue }
                return EatenEmphasis(open: open, close: close, link: run.range, intent: emphasisIntent(tail.count))
            }
        }
        return nil
    }

    private static let delimiterChars: [Character] = ["*", "_"]

    private static func isAutolinkText(_ text: String) -> Bool {
        text.hasPrefix("http://") || text.hasPrefix("https://") || text.hasPrefix("www.")
            || text.utf8.contains(UInt8(ascii: "@"))
    }

    private static func emphasisIntent(_ n: Int) -> InlinePresentationIntent {
        var intent: InlinePresentationIntent = []
        if n >= 2 { intent.insert(.stronglyEmphasized) }
        if n % 2 == 1 { intent.insert(.emphasized) }
        return intent
    }

    private static func lastDelimiterRun(_ ch: Character, in text: String) -> (offset: Int, count: Int)? {
        let chars = Array(text)
        var found: (offset: Int, count: Int) = (0, 0)
        var i = 0
        while i < chars.count {
            guard chars[i] == ch else { i += 1; continue }
            var end = i
            while end < chars.count, chars[end] == ch { end += 1 }
            found = (i, end - i)
            i = end
        }
        return found.count > 0 ? found : nil
    }

    ///
    private static func openingRun(
        in s: AttributedString, before limit: AttributedString.Index, char ch: Character, length: Int
    ) -> Range<AttributedString.Index>? {
        var i = limit
        while i > s.startIndex {
            let prev = s.index(i, offsetByCharacters: -1)
            guard s.characters[prev] == ch else { i = prev; continue }
            var start = prev
            var n = 1
            while start > s.startIndex {
                let before = s.index(start, offsetByCharacters: -1)
                guard s.characters[before] == ch else { break }
                start = before
                n += 1
            }
            if n == length, isPlainText(s, start ..< i) { return start ..< i }
            i = start
        }
        return nil
    }

    private static func isPlainText(_ s: AttributedString, _ range: Range<AttributedString.Index>) -> Bool {
        for run in s[range].runs {
            if run.link != nil { return false }
            if let intent = run.inlinePresentationIntent, intent.contains(.code) { return false }
        }
        return true
    }

    private static func neighbor(
        of i: AttributedString.Index, in s: AttributedString, step: Int
    ) -> Character {
        if step < 0 {
            guard i > s.startIndex else { return " " }
            return s.characters[s.index(i, offsetByCharacters: -1)]
        }
        guard i < s.endIndex else { return " " }
        return s.characters[i]
    }

    ///
    private static func canOpen(
        _ s: AttributedString, at run: Range<AttributedString.Index>, char ch: Character
    ) -> Bool {
        let before = neighbor(of: run.lowerBound, in: s, step: -1)
        let after = neighbor(of: run.upperBound, in: s, step: 1)
        let left = !after.isWhitespace && (!after.isPunctuation || before.isWhitespace || before.isPunctuation)
        guard left else { return false }
        guard ch == "_" else { return true }
        let right = !before.isWhitespace && (!before.isPunctuation || after.isWhitespace || after.isPunctuation)
        return !right || before.isPunctuation
    }

    private static func canClose(
        _ s: AttributedString, at run: Range<AttributedString.Index>, char ch: Character
    ) -> Bool {
        let before = neighbor(of: run.lowerBound, in: s, step: -1)
        let after = neighbor(of: run.upperBound, in: s, step: 1)
        let right = !before.isWhitespace && (!before.isPunctuation || after.isWhitespace || after.isPunctuation)
        guard right else { return false }
        guard ch == "_" else { return true }
        let left = !after.isWhitespace && (!after.isPunctuation || before.isWhitespace || before.isPunctuation)
        return !left || before.isPunctuation
    }
}

struct AgentMarkdownView: NSViewRepresentable {
    let text: String
    var bodySize: CGFloat = 13
    var lineSpacing: CGFloat = 0
    var blockSpacing: CGFloat = 9
    var itemSpacing: CGFloat = 3
    var foreground: Color = AppTheme.text
    var strongWeight: Font.Weight? = nil
    var typeface: AgentTypeface = .system
    var strongForeground: Color? = nil
    var visualizationRemote: String? = nil
    var imageDirectory: String? = nil
    var detailsState: AgentMarkdownDetailsState? = nil
    var detailsPrefix: String = "body"
    @State private var localDetailsState = AgentMarkdownDetailsState()
    @State private var layoutRevision = 0
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.transcriptLayout) private var transcriptLayout

    private var proseStyle: AgentProseStyle {
        AgentProseStyle(
            bodySize: bodySize, lineSpacing: lineSpacing, blockSpacing: blockSpacing,
            itemSpacing: itemSpacing, foreground: foreground, strongWeight: strongWeight,
            typeface: typeface, componentSpacing: AgentContentSpacing.component,
            strongForeground: strongForeground)
    }

    private var configuration: NativeMarkdownConfiguration {
        NativeMarkdownConfiguration(
            proseStyle: proseStyle,
            isDark: colorScheme != .light,
            visualizationRemote: visualizationRemote,
            imageDirectory: imageDirectory,
            detailsPrefix: detailsPrefix
        )
    }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NativeMarkdownContainerView {
        let view = NativeMarkdownContainerView(frame: .zero)
        let state = detailsState ?? localDetailsState
        view.onIntrinsicHeightChanged = {
            DispatchQueue.main.async {
                layoutRevision &+= 1
            }
        }
        view.configure(
            text: text,
            config: configuration,
            detailsState: state,
            openURL: { openURL($0) },
            preserveReadingPosition: { transcriptLayout?.preserveReadingPosition() },
            width: 680
        )
        return view
    }

    func updateNSView(_ view: NativeMarkdownContainerView, context: NSViewRepresentableContext<Self>) {
        _ = layoutRevision
        let state = detailsState ?? localDetailsState
        view.onIntrinsicHeightChanged = {
            DispatchQueue.main.async {
                layoutRevision &+= 1
            }
        }
        let width = view.bounds.width > 1 ? view.bounds.width : 680
        view.configure(
            text: text,
            config: configuration,
            detailsState: state,
            openURL: { openURL($0) },
            preserveReadingPosition: { transcriptLayout?.preserveReadingPosition() },
            width: width
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NativeMarkdownContainerView,
        context: NSViewRepresentableContext<Self>
    ) -> CGSize? {
        _ = layoutRevision
        let width = max(1, proposal.width ?? (nsView.bounds.width > 1 ? nsView.bounds.width : 680))
        let state = detailsState ?? localDetailsState
        let height = nsView.configure(
            text: text,
            config: configuration,
            detailsState: state,
            openURL: { openURL($0) },
            preserveReadingPosition: { transcriptLayout?.preserveReadingPosition() },
            width: width
        )
        return CGSize(width: width, height: height)
    }
}
