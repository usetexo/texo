import AppKit
import TexoCore
import SwiftUI

/// Native AppKit TextKit 1 Markdown editor supporting Typora/Obsidian-style
/// live preview (in-place rich rendering, active-span syntax reveal, smart lists,
/// clickable task checkboxes, Cmd+Click links) and pure source mode.
@MainActor
final class MarkdownLiveTextView: NSTextView {
    var editMode: MarkdownEditMode = .livePreview {
        didSet {
            if editMode != oldValue {
                restyle()
            }
        }
    }
    var onTextEdited: ((String) -> Void)?
    var onOpenURL: ((URL) -> Void)?
    var onCheckboxToggled: ((String) -> Void)?

    private var highlightPlan = MarkdownHighlightPlan(blocks: [], inlines: [], decorations: [])
    private var isRestyling = false
    private var lastStyledText = ""
    private var lastStyledSelection = NSRange(location: NSNotFound, length: 0)
    private var lastStyledMode: MarkdownEditMode?

    private static let bodyFont = NSFont.systemFont(ofSize: MacType.body, weight: .regular)
    private static let sourceFont = NSFont.monospacedSystemFont(ofSize: MacType.list, weight: .regular)
    private static let codeFont = NSFont.monospacedSystemFont(ofSize: MacType.code, weight: .regular)
    private static let hiddenFont = NSFont.systemFont(ofSize: 0.1, weight: .regular) // ds-allow: TextKit live-preview syntax hiding glyph

    private static func headingFont(level: Int) -> NSFont {
        let sizes: [CGFloat] = [22, 18, 15, 14, 13, 13]
        let idx = max(0, min(sizes.count - 1, level - 1))
        return NSFont.systemFont(ofSize: sizes[idx], weight: .semibold)
    }

    private static func traitFont(from base: NSFont, bold: Bool, italic: Bool) -> NSFont {
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        return NSFontManager.shared.convert(base, toHaveTrait: traits)
    }

    func setDocument(text: String, mode: MarkdownEditMode, resetUndo: Bool) {
        let changedText = self.string != text
        let changedMode = self.editMode != mode
        self.editMode = mode
        if changedText {
            isRestyling = true
            self.string = text
            isRestyling = false
            if resetUndo { undoManager?.removeAllActions() }
            self.setSelectedRange(NSRange(location: 0, length: 0))
            lastStyledText = ""
            restyle(force: true)
            scroll(.zero)
        } else if changedMode {
            restyle(force: true)
        }
    }

    func applyFormat(_ action: MarkdownFormatAction) {
        guard !hasMarkedText() else { return }
        let result = MarkdownEditorCommands.apply(action, to: string, selection: selectedRange())
        replaceFullDocumentWithUndo(result)
    }

    override func didChangeText() {
        super.didChangeText()
        guard !isRestyling else { return }
        onTextEdited?(string)
        if !hasMarkedText() {
            restyle(force: true)
        }
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard !isRestyling, !stillSelectingFlag, !hasMarkedText() else { return }
        if editMode == .livePreview {
            restyle(force: false)
        }
    }

    override func insertNewline(_ sender: Any?) {
        if !hasMarkedText(),
           let result = MarkdownEditorCommands.handleNewline(in: string, selection: selectedRange()) {
            replaceFullDocumentWithUndo(result)
            return
        }
        super.insertNewline(sender)
    }

    override func insertTab(_ sender: Any?) {
        if !hasMarkedText(),
           let result = MarkdownEditorCommands.handleIndent(in: string, selection: selectedRange(), outdent: false) {
            replaceFullDocumentWithUndo(result)
            return
        }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        if !hasMarkedText(),
           let result = MarkdownEditorCommands.handleIndent(in: string, selection: selectedRange(), outdent: true) {
            replaceFullDocumentWithUndo(result)
            return
        }
        super.insertBacktab(sender)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let charIndex = characterIndexForInsertion(at: point)

        // Cmd+Click opens Markdown links in live preview or source mode.
        if event.modifierFlags.contains(.command),
           let link = highlightPlan.inlines.first(where: {
               if case .link = $0.kind {
                   return NSLocationInRange(charIndex, $0.fullRange)
               }
               return false
           }),
           case let .link(rawURL) = link.kind,
           let url = URL(string: rawURL) ?? URL(string: "https://\(rawURL)"),
           url.scheme != nil {
            onOpenURL?(url)
            return
        }

        // Direct click on a task checkbox toggles [ ] <-> [x] in live preview.
        if editMode == .livePreview,
           let block = highlightPlan.blocks.first(where: {
               if case let .taskList(marker, _, _, _) = $0.kind {
                   return NSLocationInRange(charIndex, marker)
               }
               return false
           }),
           let result = MarkdownEditorCommands.toggleTaskAtOffset(block.lineRange.location, in: string) {
            replaceFullDocumentWithUndo(result)
            onCheckboxToggled?(result.text)
            return
        }

        super.mouseDown(with: event)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard editMode == .livePreview,
              let manager = layoutManager,
              let container = textContainer else { return }

        let inset = textContainerOrigin
        let codeFill = NSColor(AppTheme.surface)
        let codeBorder = NSColor(AppTheme.hairline)
        let quoteBar = NSColor(AppTheme.accentSoft).withAlphaComponent(0.55)
        let ruleColor = NSColor(AppTheme.hairline).withAlphaComponent(0.9)

        for deco in highlightPlan.decorations {
            guard deco.range.location < (string as NSString).length else { continue }
            let clamped = NSIntersectionRange(deco.range, NSRange(location: 0, length: (string as NSString).length))
            guard clamped.length > 0 else { continue }
            let glyphRange = manager.glyphRange(forCharacterRange: clamped, actualCharacterRange: nil)
            var box = manager.boundingRect(forGlyphRange: glyphRange, in: container)
            box.origin.x += inset.x
            box.origin.y += inset.y
            guard box.intersects(rect.insetBy(dx: -24, dy: -24)) else { continue }

            switch deco.kind {
            case .codeBlock:
                let drawRect = NSRect(
                    x: inset.x - 4,
                    y: box.minY - 3,
                    width: max(20, container.containerSize.width + 8),
                    height: box.height + 6)
                let path = NSBezierPath(roundedRect: drawRect, xRadius: MacRadius.medium, yRadius: MacRadius.medium)
                codeFill.setFill()
                path.fill()
                codeBorder.setStroke()
                path.lineWidth = 1
                path.stroke()
            case .blockquote:
                let bar = NSRect(x: inset.x + 2, y: box.minY + 2, width: 3, height: max(12, box.height - 4))
                quoteBar.setFill()
                NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
            case .horizontalRule:
                let line = NSRect(
                    x: inset.x,
                    y: box.midY - 0.5,
                    width: max(20, container.containerSize.width),
                    height: 1)
                ruleColor.setFill()
                line.fill()
            }
        }
    }

    private func replaceFullDocumentWithUndo(_ result: MarkdownEditResult) {
        let current = string as NSString
        let fullRange = NSRange(location: 0, length: current.length)
        guard shouldChangeText(in: fullRange, replacementString: result.text) else { return }
        isRestyling = true
        textStorage?.replaceCharacters(in: fullRange, with: result.text)
        isRestyling = false
        setSelectedRange(result.selectedRange)
        didChangeText()
        scrollRangeToVisible(result.selectedRange)
    }

    func restyle(force: Bool = false) {
        guard !isRestyling, !hasMarkedText(), let storage = textStorage else { return }
        let text = string
        let selection = selectedRange()

        if !force && text == lastStyledText && selection == lastStyledSelection && editMode == lastStyledMode {
            return
        }

        if text != lastStyledText || force {
            highlightPlan = MarkdownSyntaxHighlighter.parse(text)
        }
        lastStyledText = text
        lastStyledSelection = selection
        lastStyledMode = editMode

        let total = storage.length
        let baseColor = NSColor(AppTheme.text)
        let mutedColor = NSColor(AppTheme.mutedText)
        let accentColor = NSColor(AppTheme.accentSoft)
        let codeBg = NSColor(AppTheme.surfaceHover)
        let highlightBg = NSColor(AppTheme.stateWaiting).withAlphaComponent(0.24)
        let codeTint = NSColor(AppTheme.inlineCode)

        let defaultParagraph = NSMutableParagraphStyle()
        defaultParagraph.lineSpacing = editMode == .livePreview ? 5 : 4
        defaultParagraph.paragraphSpacing = editMode == .livePreview ? 4 : 1

        let baseFont = editMode == .livePreview ? Self.bodyFont : Self.sourceFont
        let baseTyping: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: baseColor,
            .paragraphStyle: defaultParagraph,
        ]
        typingAttributes = baseTyping

        guard total > 0 else {
            needsDisplay = true
            return
        }

        isRestyling = true
        storage.beginEditing()

        let fullRange = NSRange(location: 0, length: total)
        storage.setAttributes(baseTyping, range: fullRange)

        // Active line range (lines intersecting the current caret/selection).
        let activeLineUnion: NSRange = {
            let ns = text as NSString
            let safeLoc = max(0, min(selection.location, ns.length))
            let safeLen = max(0, min(selection.length, ns.length - safeLoc))
            return ns.lineRange(for: NSRange(location: safeLoc, length: safeLen))
        }()

        func isLineActive(_ block: MarkdownLineBlock) -> Bool {
            if selection.length == 0 {
                return selection.location >= block.lineRange.location
                    && selection.location <= NSMaxRange(block.lineRange)
            }
            return NSIntersectionRange(activeLineUnion, block.fullLineRange).length > 0
                || NSIntersectionRange(activeLineUnion, block.lineRange).length > 0
        }

        func isSpanActive(_ span: MarkdownInlineSpan) -> Bool {
            if selection.length == 0 {
                return selection.location >= span.fullRange.location
                    && selection.location <= NSMaxRange(span.fullRange)
            }
            return NSIntersectionRange(selection, span.fullRange).length > 0
        }

        func hideMarker(_ range: NSRange) {
            guard NSMaxRange(range) <= total, range.length > 0 else { return }
            storage.addAttributes([
                .font: Self.hiddenFont,
                .foregroundColor: NSColor.clear,
            ], range: range)
        }

        func dimMarker(_ range: NSRange, color: NSColor = mutedColor) {
            guard NSMaxRange(range) <= total, range.length > 0 else { return }
            storage.addAttribute(.foregroundColor, value: color, range: range)
        }

        // Track active code block ranges so fence markers reveal when cursor enters the block.
        let activeCodeBlocks = highlightPlan.decorations.filter {
            guard $0.kind == .codeBlock else { return false }
            if selection.length == 0 {
                return selection.location >= $0.range.location
                    && selection.location <= NSMaxRange($0.range)
            }
            return NSIntersectionRange(selection, $0.range).length > 0
        }

        for block in highlightPlan.blocks {
            guard NSMaxRange(block.lineRange) <= total else { continue }
            let lineActive = isLineActive(block)

            if editMode == .source {
                switch block.kind {
                case let .heading(_, marker):
                    storage.addAttribute(.foregroundColor, value: accentColor, range: block.lineRange)
                    storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: MacType.list, weight: .semibold), range: block.lineRange)
                    dimMarker(marker, color: mutedColor)
                case let .blockquote(marker, _):
                    storage.addAttribute(.foregroundColor, value: mutedColor, range: block.lineRange)
                    dimMarker(marker, color: accentColor)
                case let .bulletList(marker, _), let .orderedList(marker, _):
                    dimMarker(marker, color: accentColor)
                case let .taskList(marker, _, checked, _):
                    dimMarker(marker, color: checked ? NSColor(AppTheme.accent) : accentColor)
                case .codeFence:
                    storage.addAttribute(.foregroundColor, value: mutedColor, range: block.lineRange)
                case .codeLine:
                    storage.addAttribute(.foregroundColor, value: codeTint, range: block.lineRange)
                case .horizontalRule:
                    storage.addAttribute(.foregroundColor, value: mutedColor, range: block.lineRange)
                case .tableRow:
                    storage.addAttribute(.foregroundColor, value: codeTint, range: block.lineRange)
                case .paragraph:
                    break
                }
                continue
            }

            // Live Preview mode block styling
            switch block.kind {
            case let .heading(level, marker):
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 4
                p.paragraphSpacingBefore = level <= 2 ? 10 : 6
                p.paragraphSpacing = 4
                storage.addAttributes([
                    .font: Self.headingFont(level: level),
                    .foregroundColor: baseColor,
                    .paragraphStyle: p,
                ], range: block.lineRange)
                if lineActive {
                    dimMarker(marker, color: accentColor.withAlphaComponent(0.7))
                } else {
                    hideMarker(marker)
                }

            case let .blockquote(marker, depth):
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 5
                p.paragraphSpacing = 4
                p.firstLineHeadIndent = CGFloat(14 * max(1, depth))
                p.headIndent = CGFloat(14 * max(1, depth))
                storage.addAttributes([
                    .paragraphStyle: p,
                    .foregroundColor: mutedColor,
                    .font: Self.traitFont(from: Self.bodyFont, bold: false, italic: true),
                ], range: block.lineRange)
                if lineActive {
                    dimMarker(marker, color: accentColor.withAlphaComponent(0.7))
                } else {
                    hideMarker(marker)
                }

            case let .bulletList(marker, indent), let .orderedList(marker, indent):
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 5
                p.paragraphSpacing = 3
                let pad = CGFloat(indent * 16)
                p.firstLineHeadIndent = pad
                p.headIndent = pad + 18
                storage.addAttribute(.paragraphStyle, value: p, range: block.lineRange)
                storage.addAttributes([
                    .foregroundColor: accentColor,
                    .font: NSFont.monospacedSystemFont(ofSize: MacType.list, weight: .semibold),
                ], range: marker)

            case let .taskList(marker, checkbox, checked, indent):
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 5
                p.paragraphSpacing = 3
                let pad = CGFloat(indent * 16)
                p.firstLineHeadIndent = pad
                p.headIndent = pad + 22
                storage.addAttribute(.paragraphStyle, value: p, range: block.lineRange)
                storage.addAttributes([
                    .foregroundColor: checked ? NSColor(AppTheme.accent) : accentColor,
                    .font: NSFont.monospacedSystemFont(ofSize: MacType.code, weight: .semibold),
                ], range: marker)
                storage.addAttribute(.backgroundColor, value: codeBg, range: checkbox)
                if checked {
                    let bodyStart = NSMaxRange(marker)
                    let bodyLen = NSMaxRange(block.lineRange) - bodyStart
                    if bodyLen > 0 {
                        let bodyRange = NSRange(location: bodyStart, length: bodyLen)
                        storage.addAttributes([
                            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                            .foregroundColor: mutedColor,
                        ], range: bodyRange)
                    }
                }

            case .codeFence:
                let inActiveBlock = activeCodeBlocks.contains {
                    NSIntersectionRange($0.range, block.lineRange).length > 0 || $0.range.location == block.lineRange.location
                }
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 3
                p.firstLineHeadIndent = 6
                p.headIndent = 6
                storage.addAttributes([
                    .font: Self.codeFont,
                    .foregroundColor: mutedColor,
                    .paragraphStyle: p,
                ], range: block.lineRange)
                if !inActiveBlock && !lineActive {
                    storage.addAttribute(.foregroundColor, value: mutedColor, range: block.lineRange)
                }

            case .codeLine:
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 3
                p.paragraphSpacing = 0
                p.firstLineHeadIndent = 6
                p.headIndent = 6
                storage.addAttributes([
                    .font: Self.codeFont,
                    .foregroundColor: codeTint,
                    .paragraphStyle: p,
                ], range: block.lineRange)

            case .horizontalRule:
                let p = NSMutableParagraphStyle()
                p.paragraphSpacingBefore = 8
                p.paragraphSpacing = 8
                storage.addAttribute(.paragraphStyle, value: p, range: block.lineRange)
                if lineActive {
                    dimMarker(block.lineRange, color: mutedColor)
                } else {
                    storage.addAttribute(.foregroundColor, value: NSColor.clear, range: block.lineRange)
                }

            case .tableRow:
                let p = NSMutableParagraphStyle()
                p.lineSpacing = 4
                p.paragraphSpacing = 2
                storage.addAttributes([
                    .font: Self.codeFont,
                    .foregroundColor: baseColor,
                    .paragraphStyle: p,
                ], range: block.lineRange)

            case .paragraph:
                break
            }
        }

        // Inline spans
        for span in highlightPlan.inlines {
            guard NSMaxRange(span.fullRange) <= total else { continue }

            if editMode == .source {
                dimMarker(span.openingMarker, color: mutedColor)
                dimMarker(span.closingMarker, color: mutedColor)
                switch span.kind {
                case .bold:
                    storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: MacType.list, weight: .bold), range: span.contentRange)
                case .italic:
                    storage.addAttribute(.foregroundColor, value: accentColor, range: span.contentRange)
                case .boldItalic:
                    storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: MacType.list, weight: .bold), range: span.contentRange)
                case .strikethrough:
                    storage.addAttributes([
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .foregroundColor: mutedColor,
                    ], range: span.contentRange)
                case .inlineCode:
                    storage.addAttributes([
                        .foregroundColor: codeTint,
                        .backgroundColor: codeBg,
                    ], range: span.contentRange)
                case .highlight:
                    storage.addAttribute(.backgroundColor, value: highlightBg, range: span.contentRange)
                case .link:
                    storage.addAttributes([
                        .foregroundColor: accentColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                    ], range: span.contentRange)
                }
                continue
            }

            // Live Preview inline styling
            let existingFont = (storage.attribute(.font, at: span.contentRange.location, effectiveRange: nil) as? NSFont) ?? Self.bodyFont
            let active = isSpanActive(span)

            switch span.kind {
            case .bold:
                storage.addAttribute(.font, value: Self.traitFont(from: existingFont, bold: true, italic: false), range: span.contentRange)
            case .italic:
                storage.addAttribute(.font, value: Self.traitFont(from: existingFont, bold: false, italic: true), range: span.contentRange)
            case .boldItalic:
                storage.addAttribute(.font, value: Self.traitFont(from: existingFont, bold: true, italic: true), range: span.contentRange)
            case .strikethrough:
                storage.addAttributes([
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .foregroundColor: mutedColor,
                ], range: span.contentRange)
            case .inlineCode:
                storage.addAttributes([
                    .font: Self.codeFont,
                    .foregroundColor: codeTint,
                    .backgroundColor: codeBg,
                ], range: span.contentRange)
            case .highlight:
                storage.addAttribute(.backgroundColor, value: highlightBg, range: span.contentRange)
            case .link:
                storage.addAttributes([
                    .foregroundColor: accentColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .cursor: NSCursor.pointingHand,
                ], range: span.contentRange)
            }

            if active {
                dimMarker(span.openingMarker, color: mutedColor)
                dimMarker(span.closingMarker, color: mutedColor)
            } else {
                hideMarker(span.openingMarker)
                hideMarker(span.closingMarker)
            }
        }

        storage.endEditing()

        // Match typingAttributes to the active block so IME composition on headings/code/quotes stays seamless.
        if editMode == .livePreview,
           let activeBlock = highlightPlan.blocks.first(where: { isLineActive($0) }) {
            switch activeBlock.kind {
            case let .heading(level, _):
                var attrs = baseTyping
                attrs[.font] = Self.headingFont(level: level)
                typingAttributes = attrs
            case .codeLine, .codeFence:
                var attrs = baseTyping
                attrs[.font] = Self.codeFont
                attrs[.foregroundColor] = codeTint
                typingAttributes = attrs
            case .blockquote:
                var attrs = baseTyping
                attrs[.font] = Self.traitFont(from: Self.bodyFont, bold: false, italic: true)
                attrs[.foregroundColor] = mutedColor
                typingAttributes = attrs
            default:
                typingAttributes = baseTyping
            }
        }

        isRestyling = false
        needsDisplay = true
    }
}

/// SwiftUI representable hosting `MarkdownLiveTextView` inside an `NSScrollView`.
struct MarkdownRichTextView: NSViewRepresentable {
    let documentID: UUID
    let text: String
    let mode: MarkdownEditMode
    let focusRequest: Int
    let onTextChange: (String) -> Void
    let onOpenURL: (URL) -> Void
    let onBindView: (MarkdownLiveTextView?) -> Void

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        manager.allowsNonContiguousLayout = true
        storage.addLayoutManager(manager)
        let container = NSTextContainer(
            size: NSSize(width: max(200, scroll.contentSize.width), height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        manager.addTextContainer(container)

        let textView = MarkdownLiveTextView(frame: .zero, textContainer: container)
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = false
        textView.insertionPointColor = NSColor(AppTheme.accent)
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor(AppTheme.accent).withAlphaComponent(0.32),
            .foregroundColor: NSColor(AppTheme.text),
        ]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 22, height: 18)

        textView.onTextEdited = { updated in
            context.coordinator.lastEmitted = updated
            onTextChange(updated)
        }
        textView.onCheckboxToggled = { updated in
            context.coordinator.lastEmitted = updated
            onTextChange(updated)
        }
        textView.onOpenURL = onOpenURL

        scroll.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.currentDocumentID = documentID
        context.coordinator.lastFocusRequest = focusRequest
        textView.setDocument(text: text, mode: mode, resetUndo: true)
        onBindView(textView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: NSViewRepresentableContext<Self>) {
        guard let textView = context.coordinator.textView else { return }
        textView.onTextEdited = { updated in
            context.coordinator.lastEmitted = updated
            onTextChange(updated)
        }
        textView.onCheckboxToggled = { updated in
            context.coordinator.lastEmitted = updated
            onTextChange(updated)
        }
        textView.onOpenURL = onOpenURL
        onBindView(textView)

        let switchedDoc = context.coordinator.currentDocumentID != documentID
        if switchedDoc {
            context.coordinator.currentDocumentID = documentID
            context.coordinator.lastEmitted = text
            textView.setDocument(text: text, mode: mode, resetUndo: true)
        } else {
            if text != context.coordinator.lastEmitted && textView.string != text {
                context.coordinator.lastEmitted = text
                textView.setDocument(text: text, mode: mode, resetUndo: false)
            } else if textView.editMode != mode {
                textView.editMode = mode
            }
        }

        if focusRequest != context.coordinator.lastFocusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async { [weak textView] in
                guard let textView, let window = textView.window, window.isVisible else { return }
                window.makeFirstResponder(textView)
            }
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.onUnbind?()
        coordinator.textView = nil
    }

    func makeCoordinator() -> Coordinator {
        let c = Coordinator()
        c.onUnbind = { [onBindView] in onBindView(nil) }
        return c
    }

    @MainActor
    final class Coordinator {
        weak var textView: MarkdownLiveTextView?
        var currentDocumentID: UUID?
        var lastEmitted: String = ""
        var lastFocusRequest: Int = 0
        var onUnbind: (() -> Void)?
    }
}
