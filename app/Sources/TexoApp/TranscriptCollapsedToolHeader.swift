import AppKit
import TexoCore
import CoreText

/// A completed, collapsed group has a single button and no interactive children.
/// Expanded or live groups keep the existing component renderer.
final class TranscriptCollapsedToolHeader: NSButton {
    private struct CacheKey: Equatable {
        let headline: String
        let hasCommand: Bool
        let failed: Int
        let appearance: NSAppearance.Name
        let bodySize: CGFloat
        let smallSize: CGFloat
        let typeface: AgentTypeface
    }

    private static var cachedChevronKey: UInt32 = 0
    private static var cachedChevron: NSImage?
    private static func chevronImage(for muted: NSColor) -> NSImage? {
        let rgb = muted.usingColorSpace(.sRGB)
        let key: UInt32 = if let rgb {
            (UInt32((rgb.redComponent * 255).rounded()) << 24)
                | (UInt32((rgb.greenComponent * 255).rounded()) << 16)
                | (UInt32((rgb.blueComponent * 255).rounded()) << 8)
                | UInt32((rgb.alphaComponent * 255).rounded())
        } else { 0 }
        if key != 0, key == cachedChevronKey, let cachedChevron { return cachedChevron }
        let image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: MacIcon.micro, weight: .semibold))?
            .withSymbolConfiguration(.init(paletteColors: [muted.withAlphaComponent(0.7)]))
        if key != 0 {
            cachedChevronKey = key
            cachedChevron = image
        }
        return image
    }

    private var label = NSAttributedString()
    private var labelSize = NSSize.zero
    private var chevron: NSImage?
    private var showsTerminalIcon = false
    private var textX: CGFloat { showsTerminalIcon ? 4 + 13 + 8 : 4 }
    private var lineHeight: CGFloat = 0
    private var fullCTLine: CTLine?
    private var truncationToken: CTLine?
    private var truncatedCTLine: (width: CGFloat, line: CTLine)?
    private var cacheKey: CacheKey?
    private var activate: (() -> Void)?
    override var isFlipped: Bool { true }
    /// Overflow keeps the component path, including its separate failure label.
    var minimumWidth: CGFloat { ceil(labelSize.width + 24 + (showsTerminalIcon ? 21 : 0)) }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        action = #selector(openGroup)
        title = ""
        focusRingType = .default
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(headline: String, hasCommand: Bool, failed: Int, style: TranscriptProseStyle,
                   activate: @escaping () -> Void) -> CGFloat {
        self.activate = activate
        let pane = AgentPaneStyle.current
        let key = CacheKey(headline: headline, hasCommand: hasCommand, failed: failed, appearance: effectiveAppearance.name, bodySize: style.prose.bodySize,
                           smallSize: pane.smallSize, typeface: style.prose.typeface)
        if key == cacheKey, lineHeight > 0 {
            return lineHeight + 12
        }
        cacheKey = key
        showsTerminalIcon = hasCommand
        let font = MetricTypography.font(size: pane.smallSize)
        let muted = NSColor(pane.muted)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let label = NSMutableAttributedString(string: headline, attributes: [
            .font: font, .foregroundColor: muted, .paragraphStyle: paragraph
        ])
        if failed > 0 {
            label.append(NSAttributedString(string: L10n.tr(" · %lld failed", failed), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: pane.smallSize, weight: .regular), .foregroundColor: NSColor(AppTheme.stateFailed)
            ]))
        }
        self.label = label
        labelSize = label.size()
        lineHeight = ceil(labelSize.height)
        refreshInk()
        setAccessibilityLabel(label.string)
        needsDisplay = true
        return lineHeight + 12
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshInk()
    }

    private func refreshInk() {
        guard label.length > 0 else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fullCTLine = CTLineCreateWithAttributedString(label)
            truncationToken = nil
            truncatedCTLine = nil
            chevron = Self.chevronImage(for: NSColor(AgentPaneStyle.current.muted))
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let labelWidth = min(labelSize.width, max(0, bounds.width - 24 - (textX - 4)))
        if showsTerminalIcon, let ctx = NSGraphicsContext.current?.cgContext {
            let muted = NSColor(AgentPaneStyle.current.muted)
            SidebarGlyphs.drawKind(.terminal, in: CGRect(x: 4, y: 4 + (lineHeight - 13) / 2, width: 13, height: 13),
                                   color: muted, context: ctx)
        }
        if labelWidth > 0, let fullCTLine {
            let line: CTLine
            if let cached = truncatedCTLine, abs(cached.width - labelWidth) < 0.25 {
                line = cached.line
            } else {
                if labelWidth >= labelSize.width - 0.5 {
                    line = fullCTLine
                } else {
                    let token = truncationToken ?? CTLineCreateWithAttributedString(
                        NSAttributedString(string: "…", attributes: label.attributes(at: 0, effectiveRange: nil)))
                    truncationToken = token
                    line = CTLineCreateTruncatedLine(fullCTLine, Double(labelWidth), .end, token) ?? fullCTLine
                }
                truncatedCTLine = (labelWidth, line)
            }
            if let ctx = NSGraphicsContext.current?.cgContext {
                var ascent: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, nil, nil)
                AgentTextDrawing.withoutFontSmoothing {
                    ctx.saveGState()
                    ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                    ctx.textPosition = CGPoint(x: textX, y: 4 + ceil(ascent))
                    CTLineDraw(line, ctx)
                    ctx.restoreGState()
                }
            }
        }
        if let chevron {
            let size = chevron.size
            let cx = (textX + labelWidth + 5).rounded(.up)
            let cy = ((4 + (lineHeight - size.height) / 2) * 2).rounded() / 2
            chevron.draw(in: NSRect(x: cx, y: cy, width: size.width, height: size.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    @objc private func openGroup() { activate?() }

    @MainActor private static var cachedMetrics: (bodySize: CGFloat, smallSize: CGFloat, typeface: AgentTypeface, lineHeight: CGFloat)?

    @MainActor static func cellHeight(headline: String, failed: Int, style: TranscriptProseStyle, width: CGFloat) -> CGFloat? {
        let column = max(1, min(style.columnWidth, width - 2 * style.margin))
        let pane = AgentPaneStyle.current
        let singleLineHeight: CGFloat
        if let cached = cachedMetrics,
           cached.bodySize == style.prose.bodySize,
           cached.smallSize == pane.smallSize,
           cached.typeface == style.prose.typeface {
            singleLineHeight = cached.lineHeight
        } else {
            let sample = NSMutableAttributedString(string: "Ran 1 command", attributes: [
                .font: MetricTypography.font(size: pane.smallSize)
            ])
            sample.append(NSAttributedString(string: " · 1 failed", attributes: [
                .font: style.prose.typeface.nsFont(size: pane.smallSize)
            ]))
            let computed = ceil(sample.size().height)
            cachedMetrics = (style.prose.bodySize, pane.smallSize, style.prose.typeface, computed)
            singleLineHeight = computed
        }
        if !headline.utf8.contains(0x0A) {
            let maxEstimatedWidth = CGFloat(headline.count) * (style.prose.bodySize * 1.15) + (failed > 0 ? 110 : 32)
            if column >= maxEstimatedWidth {
                return max(1, ceil(singleLineHeight + 12 + style.gap))
            }
        }
        let font = MetricTypography.font(size: pane.smallSize)
        let muted = NSColor(pane.muted)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let label = NSMutableAttributedString(string: headline, attributes: [
            .font: font, .foregroundColor: muted, .paragraphStyle: paragraph
        ])
        if failed > 0 {
            label.append(NSAttributedString(string: L10n.tr(" · %lld failed", failed), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: pane.smallSize, weight: .regular), .foregroundColor: NSColor(AppTheme.stateFailed)
            ]))
        }
        let labelSize = label.size()
        guard column >= ceil(labelSize.width + 24) else { return nil }
        return max(1, ceil(ceil(labelSize.height) + 12 + style.gap))
    }
}

/// and chevron; expanded blocks keep the selectable SwiftUI/TextKit path.
final class TranscriptCollapsedReasoningHeader: NSButton {
    private struct CacheKey: Equatable {
        let smallSize: CGFloat
        let typeface: AgentTypeface
        let colorKey: UInt32
    }

    private static var cachedIconsKey: UInt32 = 0
    private static var cachedBrain: NSImage?
    private static var cachedChevron: NSImage?

    private static func rgbaKey(_ color: NSColor) -> UInt32 {
        guard let rgb = color.usingColorSpace(.sRGB) else { return 0 }
        return (UInt32((rgb.redComponent * 255).rounded()) << 24)
            | (UInt32((rgb.greenComponent * 255).rounded()) << 16)
            | (UInt32((rgb.blueComponent * 255).rounded()) << 8)
            | UInt32((rgb.alphaComponent * 255).rounded())
    }

    private static func icons(for muted: NSColor) -> (brain: NSImage?, chevron: NSImage?) {
        let key = rgbaKey(muted)
        if key != 0, key == cachedIconsKey { return (cachedBrain, cachedChevron) }
        let brain = NSImage(systemSymbolName: "brain", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: MacType.caption, weight: .regular))?
            .withSymbolConfiguration(.init(paletteColors: [muted]))
        let chevron = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: MacIcon.small, weight: .semibold))?
            .withSymbolConfiguration(.init(paletteColors: [muted.withAlphaComponent(0.7)]))
        if key != 0 {
            cachedIconsKey = key
            cachedBrain = brain
            cachedChevron = chevron
        }
        return (brain, chevron)
    }

    private var label: NSAttributedString?
    private var ctLine: CTLine?
    private var labelWidth: CGFloat = 0
    private var lineHeight: CGFloat = 0
    private var brain: NSImage?
    private var chevron: NSImage?
    private var cacheKey: CacheKey?
    private var activate: (() -> Void)?
    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        action = #selector(toggle)
        title = ""
        focusRingType = .default
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(style: TranscriptProseStyle, activate: @escaping () -> Void) -> CGFloat {
        self.activate = activate
        let pane = AgentPaneStyle.current
        let muted = NSColor(pane.muted)
        let key = CacheKey(smallSize: pane.smallSize, typeface: style.prose.typeface, colorKey: Self.rgbaKey(muted))
        if key == cacheKey, lineHeight > 0 { return lineHeight }
        cacheKey = key
        let font = style.prose.typeface.nsFont(size: pane.smallSize)
        let attr = NSAttributedString(string: "Reasoning", attributes: [
            .font: font, .foregroundColor: muted
        ])
        let size = attr.size()
        labelWidth = ceil(size.width)
        label = attr
        refreshInk()
        lineHeight = max(ceil(size.height), ceil(brain?.size.height ?? 14))
        setAccessibilityLabel(L10n.tr("Reasoning"))
        needsDisplay = true
        return lineHeight
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshInk()
    }

    private func refreshInk() {
        guard let label else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ctLine = CTLineCreateWithAttributedString(label)
            (brain, chevron) = Self.icons(for: NSColor(AgentPaneStyle.current.muted))
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        var x: CGFloat = 4
        if let brain {
            let s = brain.size
            let by = (((lineHeight - s.height) / 2) * 2).rounded() / 2
            brain.draw(in: NSRect(x: x, y: by, width: s.width, height: s.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += ceil(s.width) + 4
        }
        if let ctLine, let ctx = NSGraphicsContext.current?.cgContext {
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(ctLine, &ascent, &descent, nil)
            let textY = (lineHeight - (ascent + descent)) / 2 + ascent
            AgentTextDrawing.withoutFontSmoothing {
                ctx.saveGState()
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: x, y: ceil(textY))
                CTLineDraw(ctLine, ctx)
                ctx.restoreGState()
            }
            x += labelWidth + 4
        }
        if let chevron {
            let s = chevron.size
            let cy = (((lineHeight - s.height) / 2) * 2).rounded() / 2
            chevron.draw(in: NSRect(x: x, y: cy, width: s.width, height: s.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    @objc private func toggle() { activate?() }

    @MainActor private static var cachedMetrics: (smallSize: CGFloat, typeface: AgentTypeface, lineHeight: CGFloat)?

    @MainActor static func cellHeight(style: TranscriptProseStyle) -> CGFloat {
        let pane = AgentPaneStyle.current
        let lineHeight: CGFloat
        if let cached = cachedMetrics, cached.smallSize == pane.smallSize, cached.typeface == style.prose.typeface {
            lineHeight = cached.lineHeight
        } else {
            let font = style.prose.typeface.nsFont(size: pane.smallSize)
            let attr = NSAttributedString(string: "Reasoning", attributes: [.font: font])
            let icons = Self.icons(for: NSColor(pane.muted))
            let computed = max(ceil(attr.size().height), ceil(icons.brain?.size.height ?? 14))
            cachedMetrics = (pane.smallSize, style.prose.typeface, computed)
            lineHeight = computed
        }
        return max(1, ceil(lineHeight + style.gap))
    }
}
