import AppKit
import os
import SwiftUI
import TexoCore

///
///
///
///
///
///
///
///
enum AgentProse {

    struct Decoration: Equatable {
        enum Kind { case quote, code, rule }
        var kind: Kind
        var range: NSRange
        var code: String? = nil
    }

    struct Built {
        var text: NSAttributedString
        var decorations: [Decoration]
        var trailing: CGFloat = 0

        var leading: CGFloat {
            guard let first = decorations.first, first.kind == .code, first.range.location == 0
            else { return 0 }
            return 10
        }

        var bottomInset: CGFloat {
            guard let last = decorations.last, last.kind == .code,
                  NSMaxRange(last.range) >= text.length else { return 0 }
            return 10
        }

        static var empty: Built { Built(text: NSAttributedString(), decorations: []) }
    }

    ///
    private final class BuildCacheEntry: @unchecked Sendable {
        let blocks: [AgentMarkdown.Block]
        let style: AgentProseStyle
        let tables: Bool
        let cutCount: Int
        let nextIsComponent: Bool
        let prefixText: NSAttributedString
        let prefixDecorations: [Decoration]
        let built: Built

        init(blocks: [AgentMarkdown.Block], style: AgentProseStyle, tables: Bool,
             cutCount: Int, nextIsComponent: Bool,
             prefixText: NSAttributedString, prefixDecorations: [Decoration], built: Built) {
            self.blocks = blocks
            self.style = style
            self.tables = tables
            self.cutCount = cutCount
            self.nextIsComponent = nextIsComponent
            self.prefixText = prefixText
            self.prefixDecorations = prefixDecorations
            self.built = built
        }
    }

    private struct BuildCacheStore {
        static let exactCapacity = 128
        static let maxUTF16Length = 262_144
        static let prefixCapacity = 8

        struct Slot {
            let id: UInt64
            let entry: BuildCacheEntry
        }

        var nextID: UInt64 = 1
        var exactBuckets: [Int: [Slot]] = [:]
        var exactRing: [(id: UInt64, key: Int, utf16Length: Int)?] = Array(repeating: nil, count: exactCapacity)
        var exactCursor = 0
        var exactUTF16Length = 0
        var prefixes: [BuildCacheEntry] = []

        mutating func removeExact(entry target: BuildCacheEntry) {
            for (key, var bucket) in exactBuckets {
                if let idx = bucket.firstIndex(where: { $0.entry === target }) {
                    let removedID = bucket[idx].id
                    let cost = target.built.text.length + target.prefixText.length
                    bucket.remove(at: idx)
                    if bucket.isEmpty {
                        exactBuckets.removeValue(forKey: key)
                    } else {
                        exactBuckets[key] = bucket
                    }
                    exactUTF16Length = max(0, exactUTF16Length - cost)
                    for r in exactRing.indices where exactRing[r]?.id == removedID {
                        exactRing[r] = nil
                    }
                    return
                }
            }
        }

        mutating func findExact(
            key: Int, blocks: [AgentMarkdown.Block], style: AgentProseStyle, tables: Bool
        ) -> BuildCacheEntry? {
            guard let bucket = exactBuckets[key] else { return nil }
            for slot in bucket.reversed() {
                let entry = slot.entry
                if entry.tables == tables, entry.style == style,
                   entry.blocks.count == blocks.count, entry.blocks == blocks {
                    return entry
                }
            }
            return nil
        }

        mutating func insertExact(key: Int, entry: BuildCacheEntry) {
            let entryCost = entry.built.text.length + entry.prefixText.length
            guard entryCost <= Self.maxUTF16Length else { return }
            if var bucket = exactBuckets[key] {
                if let idx = bucket.firstIndex(where: {
                    $0.entry.tables == entry.tables && $0.entry.style == entry.style &&
                    $0.entry.blocks.count == entry.blocks.count && $0.entry.blocks == entry.blocks
                }) {
                    let oldCost = bucket[idx].entry.built.text.length + bucket[idx].entry.prefixText.length
                    let slotID = bucket[idx].id
                    bucket[idx] = Slot(id: slotID, entry: entry)
                    exactBuckets[key] = bucket
                    exactUTF16Length = max(0, exactUTF16Length - oldCost) + entryCost
                    for r in exactRing.indices where exactRing[r]?.id == slotID {
                        exactRing[r] = (slotID, key, entryCost)
                    }
                    return
                }
            }
            while exactUTF16Length + entryCost > Self.maxUTF16Length {
                var evictedAny = false
                for step in 0 ..< Self.exactCapacity {
                    let pos = (exactCursor + step) % Self.exactCapacity
                    if let victim = exactRing[pos] {
                        exactRing[pos] = nil
                        if var bucket = exactBuckets[victim.key] {
                            bucket.removeAll { $0.id == victim.id }
                            if bucket.isEmpty {
                                exactBuckets.removeValue(forKey: victim.key)
                            } else {
                                exactBuckets[victim.key] = bucket
                            }
                        }
                        exactUTF16Length = max(0, exactUTF16Length - victim.utf16Length)
                        evictedAny = true
                        break
                    }
                }
                if !evictedAny {
                    exactBuckets.removeAll()
                    exactUTF16Length = 0
                    break
                }
            }
            if let victim = exactRing[exactCursor] {
                if var bucket = exactBuckets[victim.key] {
                    bucket.removeAll { $0.id == victim.id }
                    if bucket.isEmpty {
                        exactBuckets.removeValue(forKey: victim.key)
                    } else {
                        exactBuckets[victim.key] = bucket
                    }
                }
                exactUTF16Length = max(0, exactUTF16Length - victim.utf16Length)
            }
            let id = nextID
            nextID &+= 1
            exactRing[exactCursor] = (id, key, entryCost)
            exactCursor = (exactCursor + 1) % Self.exactCapacity
            exactBuckets[key, default: []].append(Slot(id: id, entry: entry))
            exactUTF16Length += entryCost
        }

        mutating func insertPrefix(_ entry: BuildCacheEntry, blocks: [AgentMarkdown.Block],
                                  cutCount: Int, style: AgentProseStyle, tables: Bool) {
            if let idx = prefixes.firstIndex(where: {
                $0.tables == tables && $0.style == style && (
                    ($0.blocks.count == blocks.count && $0.blocks == blocks)
                        || ($0.cutCount > 0 && cutCount >= $0.cutCount
                            && AgentContentSpacing.isComponent(blocks[$0.cutCount]) == $0.nextIsComponent
                            && blocks.prefix($0.cutCount).elementsEqual($0.blocks.prefix($0.cutCount)))
                )
            }) {
                prefixes[idx] = entry
            } else {
                if prefixes.count >= Self.prefixCapacity { prefixes.removeFirst() }
                prefixes.append(entry)
            }
        }

        mutating func purge() {
            exactBuckets.removeAll(keepingCapacity: false)
            exactRing = Array(repeating: nil, count: Self.exactCapacity)
            exactCursor = 0
            exactUTF16Length = 0
            prefixes.removeAll(keepingCapacity: false)
        }
    }

    private static let buildCache = OSAllocatedUnfairLock<BuildCacheStore>(initialState: BuildCacheStore())

    static func purgeCaches() {
        buildCache.withLock { $0.purge() }
    }

    private static func hashBlock(_ block: AgentMarkdown.Block, into hasher: inout Hasher) {
        switch block {
        case .heading(let level, let text):
            hasher.combine(0); hasher.combine(level); hasher.combine(text)
        case .paragraph(let text):
            hasher.combine(1); hasher.combine(text)
        case .visualization:
            hasher.combine(2)
        case .image:
            hasher.combine(3)
        case .fileCitation:
            hasher.combine(4)
        case .details:
            hasher.combine(5)
        case .code(let text), .flowchart(let text, _):
            hasher.combine(6); hasher.combine(text)
        case .bullets(let items):
            hasher.combine(7); hasher.combine(items)
        case .ordered(let start, let items):
            hasher.combine(8); hasher.combine(start); hasher.combine(items)
        case .quote(let text):
            hasher.combine(9); hasher.combine(text)
        case .rule:
            hasher.combine(10)
        case .table(let headers, let rows):
            hasher.combine(11); hasher.combine(headers); hasher.combine(rows.count); hasher.combine(rows.first)
        }
    }

    private static func buildCacheKey(
        _ blocks: [AgentMarkdown.Block], tables: Bool
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(blocks.count)
        hasher.combine(tables)
        for block in blocks {
            hashBlock(block, into: &hasher)
        }
        return hasher.finalize()
    }

    static func build(
        _ blocks: [AgentMarkdown.Block], style: AgentProseStyle, tables: Bool = false
    ) -> Built {
        let cacheKey = blocks.isEmpty ? 0 : Self.buildCacheKey(blocks, tables: tables)
        let matched: (entry: BuildCacheEntry, exact: Bool)? = !blocks.isEmpty ? buildCache.withLock { store in
            if let exact = store.findExact(key: cacheKey, blocks: blocks, style: style, tables: tables) {
                return (exact, true)
            }
            var bestPrefix: BuildCacheEntry?
            for entry in store.prefixes.reversed() {
                guard entry.tables == tables, entry.style == style else { continue }
                if entry.cutCount > 0,
                   blocks.count > entry.cutCount,
                   entry.cutCount > (bestPrefix?.cutCount ?? 0),
                   AgentContentSpacing.isComponent(blocks[entry.cutCount]) == entry.nextIsComponent,
                   blocks.prefix(entry.cutCount).elementsEqual(entry.blocks.prefix(entry.cutCount)) {
                    bestPrefix = entry
                }
            }
            if let bestPrefix { return (bestPrefix, false) }
            return nil
        } : nil

        if let matched, matched.exact {
            return matched.entry.built
        }

        let out: NSMutableAttributedString
        var decorations: [Decoration]
        let startBlock: Int
        if let matched {
            out = NSMutableAttributedString(attributedString: matched.entry.prefixText)
            decorations = matched.entry.prefixDecorations
            startBlock = matched.entry.cutCount
        } else {
            out = NSMutableAttributedString()
            decorations = []
            startBlock = 0
        }

        let marker = NSColor(AppTheme.mutedText)
        let foreground = NSColor(style.foreground)
        var snapshotCount = 0
        var snapshotNextIsComponent = false
        var snapshotText: NSAttributedString?
        var snapshotDecorations: [Decoration] = []

        for i in startBlock ..< blocks.count {
            if blocks.count >= 2, i == blocks.count - 1 {
                snapshotCount = i
                snapshotNextIsComponent = AgentContentSpacing.isComponent(blocks[i])
                snapshotText = NSAttributedString(attributedString: out)
                snapshotDecorations = decorations
            }
            let block = blocks[i]
            let componentBoundary = i + 1 < blocks.count &&
                (AgentContentSpacing.isComponent(block) || AgentContentSpacing.isComponent(blocks[i + 1]))
            let after = i == blocks.count - 1 ? 0
                : componentBoundary ? (style.componentSpacing ?? style.blockSpacing) : style.blockSpacing
            let start = out.length

            switch block {
            case .details(let value):
                let built = build([.paragraph(value.summary)] + AgentMarkdown.parse(value.body), style: style, tables: tables)
                out.append(built.text)
                for var decoration in built.decorations {
                    decoration.range.location += start
                    decorations.append(decoration)
                }
                out.append(NSAttributedString(string: "\n", attributes: [
                    .paragraphStyle: style.paragraph(spacingAfter: after),
                ]))
            case .image(let source):
                append("[图片：\(source.name)](\(source.destination.absoluteString))",
                       to: out, size: style.bodySize, weight: .regular, color: foreground,
                       paragraph: style.paragraph(spacingAfter: after), style: style)
            case .fileCitation(let citation):
                append(citation.markdown, to: out, size: style.bodySize, weight: .regular,
                       color: foreground, paragraph: style.paragraph(spacingAfter: after), style: style)
            case .heading(let level, let text):
                let size = level == 1 ? style.bodySize + 4
                    : level == 2 ? style.bodySize + 2 : style.bodySize // Headings at level 3 and deeper use body size and semibold weight to avoid half-point sizes (DS-05).
                lines(text) { line, last in
                    append(line, to: out, size: size, weight: .semibold, color: foreground,
                           paragraph: style.paragraph(
                               spacingBefore: style.componentSpacing != nil && i > 0 && AgentContentSpacing.isComponent(blocks[i - 1])
                                   ? 0 : style.blockSpacing * 0.8,
                               spacingAfter: last ? after : 0),
                           style: style)
                }

            case .visualization(let source):
                append("[交互预览：\(source.name)](\(source.url.absoluteString))",
                       to: out, size: style.bodySize, weight: .regular, color: foreground,
                       paragraph: style.paragraph(spacingAfter: after), style: style)

            case .paragraph(let text):
                lines(text) { line, last in
                    append(line, to: out, size: style.bodySize, weight: .regular,
                           color: foreground,
                           paragraph: style.paragraph(spacingAfter: last ? after : 0),
                           style: style)
                }

            case .quote(let text):
                lines(text) { line, last in
                    append(line, to: out, size: style.bodySize, weight: .regular,
                           color: NSColor(AppTheme.mutedText),
                           paragraph: style.paragraph(
                               spacingAfter: last ? after : 0,
                               headIndent: 11, firstLineHeadIndent: 11),
                           style: style)
                }
                decorations.append(.init(kind: .quote, range: NSRange(start ..< out.length)))

            case .code(let body), .flowchart(let body, _):
                let font = style.typeface.codeBlockFont(size: style.bodySize)
                let lines = body.components(separatedBy: "\n")
                for (j, line) in lines.enumerated() {
                    let paragraph = style.paragraph(
                        lineSpacing: 2,
                        spacingBefore: j == 0 ? 10 : 0,
                        spacingAfter: j == lines.count - 1 ? after + 10 : 0,
                        headIndent: 10, firstLineHeadIndent: 10, tailIndent: -40)
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: font, .foregroundColor: foreground, .paragraphStyle: paragraph,
                    ]
                    if let cell = style.typeface.cell {
                        AgentGrid.append(
                            line, to: out, font: font, cell: cell, attributes: attributes
                        )
                        out.append(NSAttributedString(string: "\n", attributes: attributes))
                    } else {
                        out.append(NSAttributedString(
                            string: line + "\n", attributes: attributes))
                    }
                }
                decorations.append(.init(kind: .code, range: NSRange(start ..< out.length), code: body))

            case .bullets(let items):
                for (j, entry) in items.enumerated() {
                    appendItem(entry, mark: "•", to: out, marker: marker, color: foreground,
                               style: style,
                               spacingAfter: j == items.count - 1 ? after : style.itemSpacing)
                }

            case .ordered(let first, let items):
                for (j, entry) in items.enumerated() {
                    appendItem(entry, mark: "\(first + j).", to: out, marker: marker,
                               color: foreground, style: style,
                               spacingAfter: j == items.count - 1 ? after : style.itemSpacing)
                }

            case .table(let head, let rows) where tables:
                appendTable(head, rows, to: out, style: style, after: after)

            case .rule where tables:
                out.append(NSAttributedString(string: "\n", attributes: [
                    .font: style.typeface.nsFont(size: style.bodySize),
                    .paragraphStyle: style.paragraph(
                        spacingBefore: style.blockSpacing * 0.5,
                        spacingAfter: after + style.blockSpacing * 0.5),
                ]))
                decorations.append(.init(kind: .rule, range: NSRange(start ..< out.length)))

            case .rule, .table:
                continue
            }
            if out.length > start {
                out.fixAttributes(in: NSRange(location: start, length: out.length - start))
            }
        }
        if out.length > 0, out.mutableString.character(at: out.length - 1) == 0x0A {
            out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1))
        }
        let built = Built(text: out, decorations: decorations, trailing: trailingSpace(of: out))
        if !blocks.isEmpty {
            let cutCount = snapshotText != nil ? snapshotCount : 0
            let entry = BuildCacheEntry(
                blocks: blocks, style: style, tables: tables,
                cutCount: cutCount, nextIsComponent: snapshotNextIsComponent,
                prefixText: snapshotText ?? NSAttributedString(),
                prefixDecorations: snapshotText != nil ? snapshotDecorations : [],
                built: built)
            buildCache.withLock { store in
                if let matched, !matched.exact {
                    store.removeExact(entry: matched.entry)
                }
                store.insertExact(key: cacheKey, entry: entry)
                if cutCount > 0 {
                    store.insertPrefix(entry, blocks: blocks, cutCount: cutCount, style: style, tables: tables)
                }
            }
        }
        return built
    }

    private static func lines(_ text: String, _ body: (String, Bool) -> Void) {
        let all = text.components(separatedBy: "\n")
        for (i, line) in all.enumerated() { body(line, i == all.count - 1) }
    }

    private static func trailingSpace(of text: NSAttributedString) -> CGFloat {
        guard text.length > 0 else { return 0 }
        let style = text.attribute(.paragraphStyle, at: text.length - 1, effectiveRange: nil)
        return (style as? NSParagraphStyle)?.lineSpacing ?? 0
    }

    private static func appendTable(
        _ head: [String], _ rows: [[String]], to out: NSMutableAttributedString,
        style: AgentProseStyle, after: CGFloat
    ) {
        let all = [head] + rows
        let columns = all.map(\.count).max() ?? 0
        guard columns > 0 else { return }
        let table = NSTextTable()
        table.numberOfColumns = columns
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        let hairline = NSColor(AppTheme.hairline)
        for (r, cells) in all.enumerated() {
            let header = r == 0
            let color = NSColor(header ? AppTheme.text : AppTheme.mutedText)
            for c in 0 ..< columns {
                let block = NSTextTableBlock(
                    table: table, startingRow: r, rowSpan: 1, startingColumn: c, columnSpan: 1)
                block.setBorderColor(hairline)
                block.setWidth(1, type: .absoluteValueType, for: .border)
                block.setWidth(9, type: .absoluteValueType, for: .padding, edge: .minX)
                block.setWidth(9, type: .absoluteValueType, for: .padding, edge: .maxX)
                block.setWidth(5, type: .absoluteValueType, for: .padding, edge: .minY)
                block.setWidth(5, type: .absoluteValueType, for: .padding, edge: .maxY)
                block.backgroundColor = NSColor(
                    header ? AppTheme.surfaceHover : AppTheme.surface.opacity(0.5))
                if r == all.count - 1 {
                    block.setWidth(after, type: .absoluteValueType, for: .margin, edge: .maxY)
                }
                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [block]
                let weight: Font.Weight = header ? .semibold : .regular
                out.append(inline(
                    AgentMarkdown.inline(c < cells.count ? cells[c] : ""), size: 12,
                    weight: weight, strongWeight: style.strongWeight, color: color,
                    paragraph: paragraph, typeface: style.typeface,
                    strongColor: style.strongForeground.map { NSColor($0) }))
                out.append(NSAttributedString(string: "\n", attributes: [
                    .font: style.typeface.nsFont(size: 12, weight: AgentTypeface.nsWeight(weight)),
                    .foregroundColor: color, .paragraphStyle: paragraph,
                ]))
            }
        }
    }

    private static func appendItem(
        _ text: String, mark: String, to out: NSMutableAttributedString, marker: NSColor,
        color: NSColor, style: AgentProseStyle, spacingAfter: CGFloat
    ) {
        let font = style.typeface.nsFont(size: style.bodySize)
        let markWidth = style.typeface.cell.map { cell in
            mark.unicodeScalars.reduce(CGFloat(0)) { $0 + AgentGrid.cells($1) * cell }
        } ?? ceil((mark as NSString).size(withAttributes: [.font: font]).width)
        let indent = markWidth + 7
        let lines = text.components(separatedBy: "\n")
        for (j, line) in lines.enumerated() {
            let paragraph = style.paragraph(
                spacingAfter: j == lines.count - 1 ? spacingAfter : 0,
                headIndent: indent,
                firstLineHeadIndent: j == 0 ? 0 : indent,
                tabStop: indent)
            if j == 0 {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: marker, .paragraphStyle: paragraph,
                ]
                if let cell = style.typeface.cell {
                    AgentGrid.append(
                        mark, to: out, font: font, cell: cell, attributes: attributes
                    )
                    out.append(NSAttributedString(string: "\t", attributes: attributes))
                } else {
                    out.append(NSAttributedString(string: mark + "\t", attributes: attributes))
                }
            }
            append(line, to: out, size: style.bodySize, weight: .regular, color: color,
                   paragraph: paragraph, style: style)
        }
    }

    private static func append(
        _ text: String, to out: NSMutableAttributedString, size: CGFloat, weight: Font.Weight,
        color: NSColor, paragraph: NSParagraphStyle, style: AgentProseStyle
    ) {
        out.append(inline(
            AgentMarkdown.inline(text), size: size, weight: weight,
            strongWeight: style.strongWeight, color: color, paragraph: paragraph,
            typeface: style.typeface, strongColor: style.strongForeground.map { NSColor($0) }))
        out.append(NSAttributedString(string: "\n", attributes: [
            .font: style.typeface.nsFont(size: size, weight: AgentTypeface.nsWeight(weight)),
            .foregroundColor: color, .paragraphStyle: paragraph,
        ]))
    }

    /// `AttributedString` → `NSAttributedString`.
    ///
    ///
    static func inline(
        _ source: AttributedString, size: CGFloat, weight: Font.Weight,
        strongWeight: Font.Weight?, color: NSColor, paragraph: NSParagraphStyle,
        typeface: AgentTypeface, strongColor: NSColor? = nil
    ) -> NSAttributedString {
        let base = AgentTypeface.nsWeight(weight)
        let strong = strongWeight.map(AgentTypeface.nsWeight) ?? .bold
        let out = NSMutableAttributedString()
        for run in source.runs {
            let intent = run.inlinePresentationIntent ?? []
            let bold = intent.contains(.stronglyEmphasized)
            let italic = intent.contains(.emphasized)
            let want = NSFont.Weight(bold ? max(strong.rawValue, base.rawValue) : base.rawValue)
            let font = intent.contains(.code)
                ? typeface.inlineCode(size: size, weight: want, italic: italic)
                : typeface.nsFont(size: size, weight: want, italic: italic)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: bold ? (strongColor ?? color) : color, .paragraphStyle: paragraph,
            ]
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link { attributes[.link] = link }
            let text = String(source[run.range].characters)
            if let cell = typeface.cell {
                AgentGrid.append(
                    text, to: out, font: font, cell: cell, attributes: attributes
                )
            } else {
                out.append(NSAttributedString(string: text, attributes: attributes))
            }
        }
        return out
    }
}

struct AgentProseStyle: Equatable {
    var bodySize: CGFloat
    var lineSpacing: CGFloat
    var blockSpacing: CGFloat
    var itemSpacing: CGFloat
    var foreground: Color
    var strongWeight: Font.Weight?
    var typeface: AgentTypeface
    var componentSpacing: CGFloat? = nil
    var strongForeground: Color? = nil

    func paragraph(
        lineSpacing: CGFloat? = nil, spacingBefore: CGFloat = 0, spacingAfter: CGFloat = 0,
        headIndent: CGFloat = 0, firstLineHeadIndent: CGFloat = 0, tailIndent: CGFloat = 0,
        tabStop: CGFloat? = nil
    ) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        let leading = lineSpacing ?? self.lineSpacing
        paragraph.lineSpacing = leading
        paragraph.paragraphSpacingBefore = spacingBefore
        paragraph.paragraphSpacing = max(0, spacingAfter - leading)
        paragraph.headIndent = headIndent
        paragraph.firstLineHeadIndent = firstLineHeadIndent
        paragraph.tailIndent = tailIndent
        if let tabStop {
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: tabStop)]
            paragraph.defaultTabInterval = tabStop
        }
        return paragraph
    }
}


struct AgentProseView: NSViewRepresentable {
    let built: AgentProse.Built
    ///
    var fillsWidth = true

    @Environment(\.openURL) private var openURL

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentProseTextView {
        let view = AgentProseTextView()
        // SwiftUI assigns row height from sizeThatFits. TextKit must not also
        // resize the native view while applying text or filling layout holes.
        // Native document hosts keep AgentProseTextView's self-sizing default.
        view.isVerticallyResizable = false
        view.onOpen = { openURL($0) }
        view.apply(built)
        return view
    }

    func updateNSView(_ view: AgentProseTextView, context: NSViewRepresentableContext<Self>) {
        view.onOpen = { openURL($0) }
        view.apply(built)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: AgentProseTextView,
        context: NSViewRepresentableContext<Self>
    ) -> CGSize? {
        var size = nsView.measure(width: proposal.width)
        if fillsWidth, let width = proposal.width, width.isFinite { size.width = width }
        return size
    }
}

private let agentProseScrollingMirror = OSAllocatedUnfairLock(initialState: false)

final class AgentProseTextView: NSTextView {
    private static let deferredTrackingViews = NSHashTable<AgentProseTextView>.weakObjects()
    nonisolated static var isActivelyScrollingSnapshot: Bool { agentProseScrollingMirror.withLock { $0 } }
    static var isActivelyScrolling = false {
        didSet {
            let scrolling = isActivelyScrolling
            agentProseScrollingMirror.withLock { $0 = scrolling }
            guard oldValue, !isActivelyScrolling else { return }
            let pending = deferredTrackingViews.allObjects
            deferredTrackingViews.removeAllObjects()
            for view in pending where view.window != nil && !view.isHiddenOrHasHiddenAncestor {
                view.updateTrackingAreas()
                view.refreshHoveredLinkCursor()
            }
        }
    }
    var onOpen: ((URL) -> Void)?

    private(set) var built = AgentProse.Built.empty
    private(set) var replacedUTF16Count = 0
    private static let incrementalPrefix = ProcessInfo.processInfo.environment["TEXO_PROSE_INCREMENTAL_PREFIX"] != "0"
    var lazyLayout = false
    private var measured: (text: NSAttributedString, width: CGFloat, size: CGSize)?
    private var codeCopyButtons: [Int: AgentCodeCopyButton] = [:]
    private var codeTrackingAreas: [Int: NSTrackingArea] = [:]
    private var linkTrackingArea: NSTrackingArea?
    private struct CodeGeometry: Equatable {
        let revision: UInt64
        let width: CGFloat
        let containerSize: NSSize
        let fragmentPadding: CGFloat
        let origin: NSPoint
        let viewport: NSRect?
    }
    private var codeGeometry: CodeGeometry?
    private var nativeLinkHoverActive = false
    private var geometryRevision: UInt64 = 0
    private var decorationGeometry: CodeGeometry?
    private var decorationBounds: [NSRange: NSRect] = [:]
    private(set) var codeGeometryPassCount = 0
    private(set) var decorationBoundsQueryCount = 0
    private static let cacheCodeGeometry = ProcessInfo.processInfo.environment["TEXO_PROSE_CODE_GEOMETRY_CACHE"] != "0"

    init() {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)

        isEditable = false
        isSelectable = true
        drawsBackground = false
        isRichText = false
        allowsUndo = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        textContainerInset = .zero
        isHorizontallyResizable = false
        isVerticallyResizable = true
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                         height: CGFloat.greatestFiniteMagnitude)
        //
        linkTextAttributes = [
            .foregroundColor: NSColor(AppTheme.accent),
            .cursor: NSCursor.pointingHand,
        ]
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("用 init()") }

    override func draw(_ dirtyRect: NSRect) {
        AgentTextDrawing.withoutFontSmoothing { super.draw(dirtyRect) }
    }

    override var textContainerOrigin: NSPoint {
        var origin = super.textContainerOrigin
        origin.y += (built.leading - built.bottomInset) / 2
        return origin
    }


    ///
    ///
    func linkCursorRects(within rect: NSRect? = nil) -> [NSRect] {
        guard let storage = textStorage, let manager = layoutManager,
              let container = textContainer, storage.length > 0
        else { return [] }
        let origin = textContainerOrigin
        var out: [NSRect] = []
        let scope = rect.map { characters(in: $0) }
            ?? NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.link, in: scope) { value, range, _ in
            guard value != nil else { return }
            let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            manager.enumerateEnclosingRects(
                forGlyphRange: glyphs,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: container
            ) { rect, _ in
                out.append(rect.offsetBy(dx: origin.x, dy: origin.y))
            }
        }
        return out
    }

    override func resetCursorRects() {
    }

    override func cursorUpdate(with event: NSEvent) {
        updateLinkCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard isOverText(at: point) else { return }
        let overLink = linkRange(at: point) != nil
        // NSTextView also queries WindowServer for ordinary body movement.
        // Keep native URL hints on links and one cleanup when leaving a link;
        // plain body movement only needs the normal responder forwarding.
        if overLink || nativeLinkHoverActive {
            super.mouseMoved(with: event)
        } else {
            nextResponder?.mouseMoved(with: event)
        }
        nativeLinkHoverActive = overLink
        (overLink ? NSCursor.pointingHand : NSCursor.iBeam).set()
    }

    private func isOverText(at point: NSPoint) -> Bool {
        // On macOS 14+, visibleRect can include space outside this view's
        // bounds. Reject it before walking the window's SwiftUI responder tree.
        guard bounds.intersection(visibleRect).contains(point), !isHiddenOrHasHiddenAncestor,
              let content = window?.contentView else { return false }
        return content.hitTest(convert(point, to: content.superview)) === self
    }

    private func updateLinkCursor(at point: NSPoint) {
        guard isOverText(at: point) else { return }
        setLinkCursor(at: point)
    }

    private func setLinkCursor(at point: NSPoint) {
        (linkRange(at: point) == nil ? NSCursor.iBeam : NSCursor.pointingHand).set()
    }

    private func refreshHoveredLinkCursor() {
        guard !Self.isActivelyScrolling, let window, window.isKeyWindow else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.intersection(visibleRect).contains(point) else { return }
        updateLinkCursor(at: point)
    }

    ///
    func linkRange(at point: NSPoint) -> NSRange? {
        guard let storage = textStorage, let manager = layoutManager,
              let container = textContainer, storage.length > 0
        else { return nil }
        let origin = textContainerOrigin
        let inContainer = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        var fraction: CGFloat = 0
        let glyph = manager.glyphIndex(
            for: inContainer, in: container, fractionOfDistanceThroughGlyph: &fraction)
        guard glyph < manager.numberOfGlyphs else { return nil }
        let box = manager.boundingRect(
            forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        guard box.contains(inContainer) else { return nil }
        let index = manager.characterIndexForGlyph(at: glyph)
        guard index < storage.length else { return nil }
        var range = NSRange()
        guard storage.attribute(.link, at: index, effectiveRange: &range) != nil else { return nil }
        return range
    }

    override func setFrameSize(_ newSize: NSSize) {
        guard newSize != frame.size else { return }
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layoutCodeCopyButtons()
        if !codeCopyButtons.isEmpty || !codeTrackingAreas.isEmpty || linkTrackingArea == nil {
            updateTrackingAreas()
        }
        refreshHoveredLinkCursor()
    }

    private func layoutCodeCopyButtons() {
        guard let manager = layoutManager, let container = textContainer else { return }
        let geometry = geometryKey(container)
        if Self.cacheCodeGeometry, !lazyLayout, codeGeometry == geometry { return }
        codeGeometry = geometry
        codeGeometryPassCount += 1
        let scope = lazyLayout
            ? characters(in: visibleRect.insetBy(dx: 0, dy: -12))
            : NSRange(location: 0, length: built.text.length)
        var active: Set<Int> = []
        let origin = textContainerOrigin
        for decoration in built.decorations {
            guard let code = decoration.code,
                  NSLocationInRange(decoration.range.location, scope) else { continue }
            let start = decoration.range.location
            let glyphs = manager.glyphRange(
                forCharacterRange: NSRange(location: start, length: 1), actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            let firstLine = manager.boundingRect(forGlyphRange: glyphs, in: container)
            let button = codeCopyButtons[start] ?? AgentCodeCopyButton()
            if button.superview == nil { addSubview(button) }
            button.code = code
            let width = min(22, max(0, bounds.width - 2 * origin.x - 12))
            button.frame = NSRect(
                x: bounds.width - origin.x - width - 6,
                y: origin.y + firstLine.minY - 6,
                width: width, height: 22)
            let codeRange = NSIntersectionRange(
                decoration.range, NSRange(location: 0, length: built.text.length))
            var codeBox = (decorationRect(codeRange, manager: manager, container: container) ?? .zero)
                .offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: 0, dy: -10)
            codeBox.origin.x = origin.x
            codeBox.size.width = bounds.width - 2 * origin.x
            button.hoverRegion = codeBox
            codeCopyButtons[start] = button
            active.insert(start)
        }
        for key in Array(codeCopyButtons.keys) where !active.contains(key) {
            codeCopyButtons.removeValue(forKey: key)?.removeFromSuperview()
        }
    }

    private func geometryKey(_ container: NSTextContainer) -> CodeGeometry {
        CodeGeometry(revision: geometryRevision, width: bounds.width, containerSize: container.size,
                     fragmentPadding: container.lineFragmentPadding, origin: textContainerOrigin,
                     viewport: lazyLayout ? visibleRect : nil)
    }

    /// Chat text is laid out contiguously. Viewport movement changes neither
    /// its code/quote bounds nor its copy-control positions. Lazy documents
    /// can fill earlier layout holes, so keep their existing live queries.
    private func decorationRect(_ range: NSRange, manager: NSLayoutManager,
                                container: NSTextContainer) -> NSRect? {
        let cache = Self.cacheCodeGeometry && !lazyLayout
        if cache {
            let key = geometryKey(container)
            if decorationGeometry != key {
                decorationGeometry = key
                decorationBounds.removeAll(keepingCapacity: true)
            }
            if let cached = decorationBounds[range] { return cached }
        }
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        decorationBoundsQueryCount += 1
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        if cache { decorationBounds[range] = rect }
        return rect
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        codeGeometry = nil
        decorationGeometry = nil
        decorationBounds.removeAll(keepingCapacity: true)
        needsLayout = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if linkTrackingArea == nil {
            let area = NSTrackingArea(
                rect: .zero,
                options: [.cursorUpdate, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self, userInfo: nil)
            addTrackingArea(area)
            linkTrackingArea = area
        }
        guard !codeCopyButtons.isEmpty || !codeTrackingAreas.isEmpty else { return }
        if Self.isActivelyScrolling {
            Self.deferredTrackingViews.add(self)
            return
        }
        var active: Set<Int> = []
        let point = (!codeCopyButtons.isEmpty && window?.isKeyWindow == true)
            ? window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }
            : nil
        for (start, button) in codeCopyButtons {
            let rect = button.hoverRegion.intersection(visibleRect)
            guard !rect.isEmpty else { continue }
            active.insert(start)
            if codeTrackingAreas[start]?.rect != rect {
                if let old = codeTrackingAreas.removeValue(forKey: start) { removeTrackingArea(old) }
                let area = NSTrackingArea(
                    rect: rect, options: [.mouseEnteredAndExited, .activeInKeyWindow],
                    owner: self, userInfo: ["codeStart": start])
                addTrackingArea(area)
                codeTrackingAreas[start] = area
            }
            button.setHovered(window?.isKeyWindow == true && point.map(rect.contains) == true)
        }
        for start in Array(codeTrackingAreas.keys) where !active.contains(start) {
            if let old = codeTrackingAreas.removeValue(forKey: start) { removeTrackingArea(old) }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        if let start = event.trackingArea?.userInfo?["codeStart"] as? Int {
            codeCopyButtons[start]?.setHovered(true)
        } else {
            super.mouseEntered(with: event)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if let start = event.trackingArea?.userInfo?["codeStart"] as? Int {
            codeCopyButtons[start]?.setHovered(false)
        } else {
            super.mouseExited(with: event)
        }
    }

    func apply(_ next: AgentProse.Built) {
        guard let storage = textStorage else { return }
        let insetChange = next.leading + next.bottomInset - built.leading - built.bottomInset
        if insetChange != 0 {
            textContainerInset.height += insetChange / 2
            measured = nil
        }
        if built.text === next.text || built.text.isEqual(to: next.text) {
            if built.decorations != next.decorations {
                geometryRevision &+= 1
                invalidateProseDisplay()
                needsLayout = true
            }
            built = next
            return
        }
        let old = built.text
        geometryRevision &+= 1
        built = next
        let shared = sharedPrefix(old, next.text)
        replacedUTF16Count += old.length - shared
        storage.beginEditing()
        if shared > 0 {
            storage.replaceCharacters(
                in: NSRange(location: shared, length: old.length - shared),
                with: next.text.attributedSubstring(
                    from: NSRange(location: shared, length: next.text.length - shared)))
        } else {
            storage.setAttributedString(next.text)
        }
        storage.endEditing()
        // Notify the SwiftUI host that changed text can change this row's size.
        invalidateIntrinsicContentSize()
        invalidateProseDisplay()
        needsLayout = true
    }

    private func invalidateProseDisplay() {
        if isVerticallyResizable { needsDisplay = true }
        else {
            // A SwiftUI row may not have its final width yet. Mark it dirty
            // without making NSTextView fill layout holes at that old width.
            setNeedsDisplay(bounds, avoidAdditionalLayout: true)
        }
    }

    private func sharedPrefix(_ a: NSAttributedString, _ b: NSAttributedString) -> Int {
        if Self.incrementalPrefix { return AttributedTextPrefix.count(a, b) }
        // Same-binary diagnostic control for the former all-or-nothing path.
        let limit = min(a.length, b.length)
        guard limit > 0 else { return 0 }
        let head = NSRange(location: 0, length: limit)
        return a.attributedSubstring(from: head).isEqual(to: b.attributedSubstring(from: head))
            ? limit : 0
    }

    func measure(width: CGFloat?) -> CGSize {
        let proposed = width.flatMap { $0.isFinite && $0 >= 1 ? $0 : nil }
        let bound = proposed ?? 10_000
        if let measured, measured.width == bound, measured.text === built.text {
            return measured.size
        }
        guard built.text.length > 0 else {
            let empty = CGSize.zero
            measured = (built.text, bound, empty)
            return empty
        }
        var size: CGSize
        if !lazyLayout,
           let manager = layoutManager,
           let container = textContainer,
           let storage = textStorage,
           container.lineFragmentPadding == 0,
           textContainerInset.width == 0,
           storage.length == built.text.length,
           superview == nil || abs(container.size.width - bound) < 0.001
        {
            if abs(container.size.width - bound) >= 0.001 || container.size.height != CGFloat.greatestFiniteMagnitude {
                container.size = NSSize(width: bound, height: CGFloat.greatestFiniteMagnitude)
            }
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            size = CGSize(width: min(ceil(used.width), bound), height: ceil(used.height))
        } else {
            size = AgentTextMeasure.size(built.text, width: bound)
        }
        size.height = max(0, size.height - built.trailing + built.leading + built.bottomInset)
        measured = (built.text, bound, size)
        return size
    }

    private func characters(in rect: NSRect) -> NSRange {
        guard let manager = layoutManager, let container = textContainer else {
            return NSRange(location: 0, length: 0)
        }
        let origin = textContainerOrigin
        let glyphs = manager.glyphRange(
            forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        return manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let manager = layoutManager, let container = textContainer,
              !built.decorations.isEmpty
        else { return }
        let origin = textContainerOrigin
        let near = characters(in: rect.insetBy(dx: 0, dy: -12))
        for decoration in built.decorations {
            guard NSIntersectionRange(decoration.range, near).length > 0 else { continue }
            guard let glyphBounds = decorationRect(decoration.range, manager: manager, container: container) else { continue }
            var box = glyphBounds.offsetBy(dx: origin.x, dy: origin.y)
            guard box.insetBy(dx: 0, dy: -10).intersects(rect) else { continue }
            switch decoration.kind {
            case .quote:
                NSColor(AppTheme.hairline).setFill()
                NSRect(x: origin.x, y: box.minY, width: 2, height: box.height).fill()
            case .code:
                box.origin.x = origin.x
                box.size.width = bounds.width - 2 * origin.x
                box = box.insetBy(dx: 0, dy: -10)
                NSColor(AppTheme.surface).setFill()
                NSBezierPath(roundedRect: box, xRadius: MacRadius.medium, yRadius: MacRadius.medium).fill()
            case .rule:
                NSColor(AppTheme.hairline).setFill()
                NSRect(x: origin.x, y: floor(box.midY), width: bounds.width - 2 * origin.x,
                       height: 1).fill()
            }
        }
    }
}

final class AgentCodeCopyButton: NSButton {
    var code = "" {
        didSet {
            if code != oldValue {
                resetFeedback?.cancel()
                showCopied(false)
            }
        }
    }
    lazy var pasteboard: NSPasteboard = .general
    var hoverRegion = NSRect.zero
    private(set) var isCopied = false
    private var hovered = false
    private var resetFeedback: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        target = self
        action = #selector(copyCode)
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        contentTintColor = NSColor(AppTheme.mutedText)
        wantsLayer = true
        layer?.cornerRadius = MacRadius.small
        refreshFill()
        toolTip = "Copy Code"
        setAccessibilityLabel(L10n.tr("Copy Code"))
        showCopied(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("用 init()") }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshFill()
    }

    private func refreshFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(AppTheme.surfaceHover).cgColor
        }
    }

    func setHovered(_ hovered: Bool) {
        guard self.hovered != hovered else { return }
        self.hovered = hovered
        alphaValue = hovered || isCopied ? 1 : 0
    }

    @objc private func copyCode() {
        pasteboard.clearContents()
        guard pasteboard.setString(code, forType: .string) else { return }
        resetFeedback?.cancel()
        showCopied(true)
        resetFeedback = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.showCopied(false)
        }
    }

    private func showCopied(_ copied: Bool) {
        isCopied = copied
        image = NSImage(systemSymbolName: copied ? "checkmark" : "square.on.square",
                        accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: MacType.secondary, weight: .regular))
        alphaValue = hovered || copied ? 1 : 0
        toolTip = copied ? "Copied" : "Copy Code"
        setAccessibilityLabel(copied ? "Code Copied" : "Copy Code")
    }
}

extension AgentProseTextView: NSTextViewDelegate {
    func textView(_ view: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url: URL? = (link as? URL) ?? (link as? String).flatMap { URL(string: $0) }
        guard let url else { return false }
        onOpen?(url)
        return true
    }
}


@MainActor
enum AgentTextMeasure {
    private static let storage = NSTextStorage()
    private static let manager = NSLayoutManager()
    private static let container = NSTextContainer(
        size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))

    private static let ready: Bool = {
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        return true
    }()

    private struct MeasureKey: Hashable {
        let id: ObjectIdentifier
        let width: CGFloat
    }

    private struct WeakBox {
        weak var text: NSAttributedString?
        let size: CGSize
    }

    private static var cache: [MeasureKey: WeakBox] = [:]
    private static var cacheOrder: [MeasureKey] = []

    static func purgeCaches() {
        cache.removeAll(keepingCapacity: false)
        cacheOrder.removeAll(keepingCapacity: false)
        lastText = nil
        lastWidth = 0
        if storage.length > 0 {
            storage.setAttributedString(NSAttributedString())
        }
    }

    static func size(_ text: NSAttributedString, width: CGFloat) -> CGSize {
        guard text.length > 0 else { return .zero }
        let key = MeasureKey(id: ObjectIdentifier(text), width: width)
        if let hit = cache[key], hit.text === text {
            return hit.size
        }
        layout(text, width: width)
        let used = manager.usedRect(for: container)
        let size = CGSize(width: min(ceil(used.width), width), height: ceil(used.height))
        if cache[key] == nil {
            cacheOrder.append(key)
            if cacheOrder.count > 256 {
                let evicted = cacheOrder.removeFirst()
                cache.removeValue(forKey: evicted)
            }
        }
        cache[key] = WeakBox(text: text, size: size)
        return size
    }

    private static weak var lastText: NSAttributedString?
    private static var lastWidth: CGFloat = 0

    private static func layout(_ text: NSAttributedString, width: CGFloat) {
        _ = ready
        if lastWidth == width, lastText === text { return }
        if storage.length > 0, let prior = lastText, prior.length > 0 {
            let shared = AttributedTextPrefix.count(prior, text)
            if shared > 0 {
                storage.beginEditing()
                storage.replaceCharacters(
                    in: NSRange(location: shared, length: storage.length - shared),
                    with: text.attributedSubstring(from: NSRange(location: shared, length: text.length - shared)))
                storage.endEditing()
            } else {
                storage.setAttributedString(text)
            }
        } else {
            storage.setAttributedString(text)
        }
        if abs(container.size.width - width) >= 0.001 || container.size.height != CGFloat.greatestFiniteMagnitude {
            container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
        manager.ensureLayout(for: container)
        lastText = text
        lastWidth = width
    }
}


struct AgentBodyText: View {
    let source: AttributedString
    var size: CGFloat
    var weight: Font.Weight = .regular
    var color: Color
    var typeface: AgentTypeface = .system

    private var hasLink: Bool { source.runs.contains { $0.link != nil } }

    var body: some View {
        if hasLink {
            AgentProseView(
                built: AgentProse.Built(
                    text: AgentProse.inline(
                        source, size: size, weight: weight, strongWeight: nil,
                        color: NSColor(color), paragraph: NSParagraphStyle.default,
                        typeface: typeface),
                    decorations: []),
                fillsWidth: false)
        } else {
            Text(restyled)
                .font(typeface.font(size: size, weight: weight))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var restyled: AttributedString {
        guard case .named = typeface else { return source }
        var out = source
        for run in out.runs {
            let intent = run.inlinePresentationIntent ?? []
            let bold = intent.contains(.stronglyEmphasized)
            let italic = intent.contains(.emphasized)
            let want = AgentTypeface.nsWeight(bold ? .bold : weight)
            let font = intent.contains(.code)
                ? typeface.inlineCode(size: size, weight: want, italic: italic)
                : typeface.nsFont(size: size, weight: want, italic: italic)
            out[run.range].font = Font(font as CTFont)
        }
        return out
    }
}
