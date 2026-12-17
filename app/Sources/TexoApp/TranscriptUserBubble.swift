import AppKit

/// Presentation values only; the transcript snapshot remains the text owner.
struct TranscriptUserBubbleStyle: Equatable {
    let font: NSFont
    let foreground: NSColor
    let surface: NSColor
    let lineSpacing: CGFloat
    let radius: CGFloat
    let columnWidth: CGFloat
    let margin: CGFloat
    let gap: CGFloat
    let turnGap: CGFloat
}

/// A selectable plain-text user message without a SwiftUI hosting tree.
/// Attachments, delivery status, and named/grid typefaces use the existing row.
@MainActor final class TranscriptUserBubble: NSView {
    let textView: NSTextView
    private let surface = NSView()
    private var source: String?
    private var style: TranscriptUserBubbleStyle?
    private var measuredWidth: CGFloat = 0
    private var measuredScale: CGFloat = 0
    private(set) var measuredHeight: CGFloat = 0
    private(set) var bubbleFrame = NSRect.zero
    private var textFrame = NSRect.zero

    override var isFlipped: Bool { true }

    private static let measureStorage = NSTextStorage()
    private static let measureManager = NSLayoutManager()
    private static let measureContainer: NSTextContainer = {
        let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        measureManager.addTextContainer(container)
        measureStorage.addLayoutManager(measureManager)
        return container
    }()

    static func cellHeight(text: String, width: CGFloat, style: TranscriptUserBubbleStyle) -> CGFloat {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        measureStorage.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: style.font, .foregroundColor: style.foreground, .paragraphStyle: paragraph
        ]))
        let column = max(1, min(style.columnWidth, width - 2 * style.margin))
        let bubbleWidth = max(1, min(style.columnWidth * 0.8, column - 24))
        let textWidth = max(1, bubbleWidth - 24)
        let targetContainerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
        if measureContainer.size != targetContainerSize { measureContainer.size = targetContainerSize }
        measureManager.ensureLayout(for: measureContainer)
        let used = measureManager.usedRect(for: measureContainer)
        let sizeHeight = max(1, ceil(used.height))
        return ceil(style.turnGap + sizeHeight + 24 + style.gap)
    }

    override init(frame: NSRect) {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        manager.addTextContainer(container)
        textView = NSTextView(frame: .zero, textContainer: container)
        super.init(frame: frame)
        surface.wantsLayer = true
        surface.layer?.cornerCurve = .continuous
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        addSubview(surface)
        addSubview(textView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, width: CGFloat, style: TranscriptUserBubbleStyle,
                   preserveSelection: Bool) -> CGFloat {
        if !preserveSelection, textView.selectedRange() != NSRange(location: 0, length: 0) {
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }
        let unchangedText = source == text
        let unchangedStyle = self.style == style
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        if unchangedText && unchangedStyle && measuredWidth == width && measuredScale == scale { return measuredHeight }
        let selected = textView.selectedRange()
        if !unchangedText || !unchangedStyle {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = style.lineSpacing
            paragraph.lineBreakMode = .byWordWrapping
            if !unchangedStyle { textView.defaultParagraphStyle = paragraph }
            textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
                .font: style.font, .foregroundColor: style.foreground, .paragraphStyle: paragraph
            ]))
        }
        source = text
        self.style = style
        measuredWidth = width
        measuredScale = scale
        let column = max(1, min(style.columnWidth, width - 2 * style.margin))
        let bubbleWidth = max(1, min(style.columnWidth * 0.8, column - 24))
        let textWidth = max(1, bubbleWidth - 24)
        if let container = textView.textContainer, let manager = textView.layoutManager {
            let targetContainerSize = NSSize(width: textWidth, height: CGFloat.greatestFiniteMagnitude)
            if container.size != targetContainerSize { container.size = targetContainerSize }
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            let size = NSSize(width: max(1, ceil(used.width * scale) / scale), height: max(1, ceil(used.height)))
            let right = (width + column) / 2
            bubbleFrame = NSRect(x: right - size.width - 24, y: style.turnGap,
                                 width: size.width + 24, height: size.height + 24)
            textFrame = NSRect(x: bubbleFrame.minX + 12, y: bubbleFrame.minY + 12,
                              width: size.width, height: size.height)
            if textView.frame != textFrame { textView.frame = textFrame }
            measuredHeight = ceil(bubbleFrame.maxY + style.gap)
        }
        refreshSurface()
        surface.layer?.cornerRadius = style.radius
        let targetSelection = if preserveSelection && unchangedText && NSMaxRange(selected) <= (text as NSString).length {
            selected
        } else {
            NSRange(location: 0, length: 0)
        }
        if textView.selectedRange() != targetSelection {
            textView.setSelectedRange(targetSelection)
        }
        needsLayout = true
        return measuredHeight
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshSurface()
    }

    private func refreshSurface() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            surface.layer?.backgroundColor = style?.surface.cgColor
        }
    }

    override func layout() {
        super.layout()
        if surface.frame != bubbleFrame { surface.frame = bubbleFrame }
        if textView.frame != textFrame { textView.frame = textFrame }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let source, let style, measuredWidth > 0 {
            _ = configure(text: source, width: measuredWidth, style: style, preserveSelection: true)
        }
    }
}
