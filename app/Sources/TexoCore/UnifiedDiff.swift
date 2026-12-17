import Foundation

///
///
public enum UnifiedDiff {
    public struct Line: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case context
            case added
            case removed
            case noNewline
        }

        public let kind: Kind
        public let text: String
        public let oldNumber: Int?
        public let newNumber: Int?
        ///
        public var highlights: [Range<Int>] = []

        public init(
            kind: Kind, text: String, oldNumber: Int? = nil, newNumber: Int? = nil,
            highlights: [Range<Int>] = []
        ) {
            self.kind = kind
            self.text = text
            self.oldNumber = oldNumber
            self.newNumber = newNumber
            self.highlights = highlights
        }
    }

    public struct Hunk: Equatable, Sendable {
        public let oldStart: Int
        public let oldCount: Int
        public let newStart: Int
        public let newCount: Int
        public let heading: String
        public var lines: [Line]

        public init(
            oldStart: Int, oldCount: Int, newStart: Int, newCount: Int,
            heading: String, lines: [Line]
        ) {
            self.oldStart = oldStart
            self.oldCount = oldCount
            self.newStart = newStart
            self.newCount = newCount
            self.heading = heading
            self.lines = lines
        }

        public var oldEnd: Int { oldStart + oldCount }
        public var newEnd: Int { newStart + newCount }
    }

    public struct File: Equatable, Sendable {
        public var oldPath: String?
        public var newPath: String?
        public var isBinary = false
        public var hunks: [Hunk] = []

        public init() {}

        public var added: Int {
            hunks.reduce(0) { $0 + $1.lines.count(where: { $0.kind == .added }) }
        }

        public var removed: Int {
            hunks.reduce(0) { $0 + $1.lines.count(where: { $0.kind == .removed }) }
        }

        ///
        public func gap(before i: Int) -> Int? {
            guard i > 0, i < hunks.count else { return nil }
            let skipped = hunks[i].newStart - hunks[i - 1].newEnd
            return skipped > 0 ? skipped : nil
        }
    }

    private struct RawLine: Decodable {
        let kind: String
        let text: String
        let oldNumber: Int?
        let newNumber: Int?
        let highlights: [[Int]]
    }

    private struct RawHunk: Decodable {
        let oldStart: Int
        let oldCount: Int
        let newStart: Int
        let newCount: Int
        let heading: String
        let lines: [RawLine]
    }

    private struct RawFile: Decodable {
        let oldPath: String?
        let newPath: String?
        let isBinary: Bool
        let hunks: [RawHunk]
    }

    public static func parse(_ text: String) -> [File] {
        let raw: [RawFile] = LayoutKernel.reduce("git_parse_unified_diff", ["text": text])
        return raw.map { rf in
            var f = File()
            f.oldPath = rf.oldPath
            f.newPath = rf.newPath
            f.isBinary = rf.isBinary
            f.hunks = rf.hunks.map { rh in
                Hunk(
                    oldStart: rh.oldStart, oldCount: rh.oldCount,
                    newStart: rh.newStart, newCount: rh.newCount,
                    heading: rh.heading,
                    lines: rh.lines.map { rl in
                        let kind: Line.Kind = switch rl.kind {
                        case "added": .added
                        case "removed": .removed
                        case "noNewline": .noNewline
                        default: .context
                        }
                        let spans = rl.highlights.compactMap { pair -> Range<Int>? in
                            pair.count == 2 && pair[0] < pair[1] ? pair[0] ..< pair[1] : nil
                        }
                        return Line(
                            kind: kind, text: rl.text,
                            oldNumber: rl.oldNumber, newNumber: rl.newNumber,
                            highlights: spans
                        )
                    }
                )
            }
            return f
        }
    }
}

public enum InlineDiff {
    private struct SpansPayload: Decodable {
        let old: [[Int]]
        let new: [[Int]]
    }

    public static func annotate(_ lines: [UnifiedDiff.Line]) -> [UnifiedDiff.Line] {
        var out = lines
        var i = 0
        while i < out.count {
            guard out[i].kind == .removed else {
                i += 1
                continue
            }
            var removedEnd = i
            while removedEnd < out.count, out[removedEnd].kind == .removed { removedEnd += 1 }
            var addedEnd = removedEnd
            while addedEnd < out.count, out[addedEnd].kind == .added { addedEnd += 1 }

            let removedCount = removedEnd - i
            let addedCount = addedEnd - removedEnd
            if removedCount > 0, removedCount == addedCount {
                for k in 0 ..< removedCount {
                    let (oldSpans, newSpans) = spans(
                        old: out[i + k].text, new: out[removedEnd + k].text
                    )
                    out[i + k].highlights = oldSpans
                    out[removedEnd + k].highlights = newSpans
                }
            }
            i = max(addedEnd, i + 1)
        }
        return out
    }

    public static func spans(old: String, new: String) -> ([Range<Int>], [Range<Int>]) {
        let res: SpansPayload = LayoutKernel.reduce("git_inline_diff_spans", ["old": old, "new": new])
        let oldRanges = res.old.compactMap { $0.count == 2 && $0[0] < $0[1] ? ($0[0] ..< $0[1]) : nil }
        let newRanges = res.new.compactMap { $0.count == 2 && $0[0] < $0[1] ? ($0[0] ..< $0[1]) : nil }
        return (oldRanges, newRanges)
    }
}
