import AppKit
import TexoCore
import SwiftUI

///
enum DiffRenderer {
    ///
    static let lineHeight: CGFloat = 15

    struct Row: Equatable {
        enum Kind: Equatable {
            case code
            case hunkHeader
            case gap
            case meta
        }

        var kind = Kind.code
        var sign: Character?
        var oldNumber: Int?
        var newNumber: Int?
        var reference: Int?

        var isGap: Bool { kind == .gap }
    }

    struct Built: Equatable {
        static func == (a: Built, b: Built) -> Bool { a.body == b.body }

        var body: NSAttributedString
        var rows: [Row]
    }

    @MainActor static func build(_ files: [UnifiedDiff.File]) -> Built {
        let body = NSMutableAttributedString()
        var rows: [Row] = []

        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.defaultTabInterval = DiffTextView.font.maximumAdvancement.width * 4
        paragraph.tabStops = []

        func append(_ text: String, _ attributes: [NSAttributedString.Key: Any]) {
            var attributes = attributes
            attributes[.paragraphStyle] = paragraph
            body.append(NSAttributedString(string: text + "\n", attributes: attributes))
        }

        for file in files {
            if file.isBinary {
                append(L10n.tr("Binary file. No text to display."), meta)
                rows.append(Row(kind: .meta))
                continue
            }
            for (i, hunk) in file.hunks.enumerated() {
                if let skipped = file.gap(before: i) {
                    append(L10n.tr("⋯ Hidden lines: %lld. Click on the left to expand.", skipped), gap)
                    rows.append(Row(kind: .gap))
                }
                let heading = hunk.heading.isEmpty ? "" : "  \(hunk.heading)"
                append("@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@\(heading)", hunkHeader)
                rows.append(Row(kind: .hunkHeader))

                for line in hunk.lines {
                    let start = body.length
                    append(line.text, style(for: line.kind))
                    for range in line.highlights {
                        let offset = start + range.lowerBound
                        let length = range.count
                        guard offset + length <= body.length else { continue }
                        body.addAttribute(
                            .backgroundColor,
                            value: NSColor(inlineTint(for: line.kind)),
                            range: NSRange(location: offset, length: length)
                        )
                    }
                    rows.append(Row(
                        kind: line.kind == .noNewline ? .meta : .code,
                        sign: sign(for: line.kind),
                        oldNumber: line.oldNumber,
                        newNumber: line.newNumber,
                        reference: line.newNumber ?? line.oldNumber
                    ))
                }
            }
        }

        if rows.isEmpty {
            append(L10n.tr("No diff to display."), meta)
            rows.append(Row(kind: .meta))
        }
        return Built(body: body, rows: rows)
    }


    @MainActor private static var base: [NSAttributedString.Key: Any] {
        [.font: DiffTextView.font, .foregroundColor: NSColor(AppTheme.text.opacity(0.85))]
    }

    @MainActor private static var meta: [NSAttributedString.Key: Any] {
        [.font: DiffTextView.font, .foregroundColor: NSColor(AppTheme.mutedText)]
    }

    @MainActor private static var gap: [NSAttributedString.Key: Any] {
        [.font: DiffTextView.font, .foregroundColor: NSColor(AppTheme.mutedText)]
    }

    @MainActor private static var hunkHeader: [NSAttributedString.Key: Any] {
        [
            .font: DiffTextView.font,
            .foregroundColor: NSColor(AppTheme.accent),
            .backgroundColor: NSColor(AppTheme.accent.opacity(0.08)),
        ]
    }

    ///
    @MainActor private static func style(
        for kind: UnifiedDiff.Line.Kind
    ) -> [NSAttributedString.Key: Any] {
        switch kind {
        case .added:
            var a = base
            a[.foregroundColor] = NSColor(AppTheme.statePassed)
            a[.backgroundColor] = NSColor(AppTheme.statePassed.opacity(0.10))
            return a
        case .removed:
            var a = base
            a[.foregroundColor] = NSColor(AppTheme.stateFailed)
            a[.backgroundColor] = NSColor(AppTheme.stateFailed.opacity(0.10))
            return a
        case .context:
            return base
        case .noNewline:
            return meta
        }
    }

    private static func sign(for kind: UnifiedDiff.Line.Kind) -> Character? {
        switch kind {
        case .added: "+"
        case .removed: "−"
        default: nil
        }
    }

    private static func inlineTint(for kind: UnifiedDiff.Line.Kind) -> Color {
        switch kind {
        case .added: AppTheme.statePassed.opacity(0.28)
        case .removed: AppTheme.stateFailed.opacity(0.28)
        default: .clear
        }
    }
}
