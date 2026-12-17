import AppKit
import TexoCore

/// Lightweight pure-AppKit weak observer list (zero Combine, zero AnyCancellable, zero async hop).
@MainActor
final class DirectNotifier {
    private struct Entry {
        weak var owner: AnyObject?
        let id: ObjectIdentifier
        let handler: @MainActor () -> Void
    }
    private var entries: [Entry] = []

    func observe(_ owner: AnyObject, _ handler: @escaping @MainActor () -> Void) {
        let oid = ObjectIdentifier(owner)
        entries.removeAll { $0.owner == nil || $0.id == oid }
        entries.append(Entry(owner: owner, id: oid, handler: handler))
    }

    func remove(_ owner: AnyObject) {
        let oid = ObjectIdentifier(owner)
        entries.removeAll { $0.owner == nil || $0.id == oid }
    }

    func notify() {
        guard !entries.isEmpty else { return }
        var alive: [Entry] = []
        alive.reserveCapacity(entries.count)
        let snapshot = entries
        for entry in snapshot where entry.owner != nil {
            alive.append(entry)
        }
        entries = alive
        for entry in snapshot where entry.owner != nil {
            entry.handler()
        }
    }
}

@MainActor
final class DirectValueNotifier<Value> {
    private struct Entry {
        weak var owner: AnyObject?
        let id: ObjectIdentifier
        let handler: @MainActor (Value) -> Void
    }
    private var entries: [Entry] = []

    func observe(_ owner: AnyObject, _ handler: @escaping @MainActor (Value) -> Void) {
        let oid = ObjectIdentifier(owner)
        entries.removeAll { $0.owner == nil || $0.id == oid }
        entries.append(Entry(owner: owner, id: oid, handler: handler))
    }

    func remove(_ owner: AnyObject) {
        let oid = ObjectIdentifier(owner)
        entries.removeAll { $0.owner == nil || $0.id == oid }
    }

    func notify(_ value: Value) {
        guard !entries.isEmpty else { return }
        entries.removeAll { $0.owner == nil }
        let snapshot = entries
        for entry in snapshot where entry.owner != nil {
            entry.handler(value)
        }
    }
}

@MainActor
enum NativePanePalette {
    static func nsColor(_ color: ColorFallback) -> NSColor { color.nsColor }
    struct ColorFallback { let nsColor: NSColor }

    static let canvas = NSColor(AppTheme.canvas)
    static let surface = NSColor(AppTheme.surface)
    static let surfaceHover = NSColor(AppTheme.surfaceHover)
    static let hairline = NSColor(AppTheme.hairline)
    static let text = NSColor(AppTheme.text)
    static let foreground = text
    static let mutedText = NSColor(AppTheme.mutedText)
    static let faintText = NSColor(AppTheme.faintText)
    static let accent = NSColor(AppTheme.accent)
    static let stateWaiting = NSColor(AppTheme.stateWaiting)
    static let stateFailed = NSColor(AppTheme.stateFailed)

    private static var statusIconCache: [SidebarLayout.Status: NSImage] = [:]

    static func statusIcon(for status: SidebarLayout.Status, size: CGFloat = 15) -> NSImage {
        if size == 15, let hit = statusIconCache[status] { return hit }
        let tint = NSColor(StatusGlyph.color(status))
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let scale = min(rect.width, rect.height) / 16.0
            ctx.saveGState()
            ctx.scaleBy(x: scale, y: scale)
            ctx.setStrokeColor(tint.cgColor)
            ctx.setFillColor(tint.cgColor)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            let outline = CGMutablePath()
            outline.move(to: CGPoint(x: 8, y: 1.4))
            outline.addLine(to: CGPoint(x: 13.7, y: 4.7))
            outline.addLine(to: CGPoint(x: 13.7, y: 11.3))
            outline.addLine(to: CGPoint(x: 8, y: 14.6))
            outline.addLine(to: CGPoint(x: 2.3, y: 11.3))
            outline.addLine(to: CGPoint(x: 2.3, y: 4.7))
            outline.closeSubpath()
            ctx.setLineWidth(1.65)
            ctx.addPath(outline)
            ctx.strokePath()

            switch status {
            case .todo:
                break
            case .doing:
                let wedge = CGMutablePath()
                wedge.move(to: CGPoint(x: 8, y: 1.4))
                wedge.addLine(to: CGPoint(x: 8, y: 8))
                wedge.addLine(to: CGPoint(x: 13.7, y: 11.3))
                wedge.addLine(to: CGPoint(x: 13.7, y: 4.7))
                wedge.closeSubpath()
                ctx.addPath(wedge)
                ctx.fillPath()
            case .waiting:
                ctx.setLineWidth(1.45)
                ctx.move(to: CGPoint(x: 6.2, y: 5.5))
                ctx.addLine(to: CGPoint(x: 6.2, y: 10.5))
                ctx.move(to: CGPoint(x: 9.8, y: 5.5))
                ctx.addLine(to: CGPoint(x: 9.8, y: 10.5))
                ctx.strokePath()
            case .done:
                ctx.setLineWidth(1.65)
                ctx.move(to: CGPoint(x: 5, y: 8))
                ctx.addLine(to: CGPoint(x: 7.1, y: 10))
                ctx.addLine(to: CGPoint(x: 11.1, y: 6))
                ctx.strokePath()
            }
            ctx.restoreGState()
            return true
        }
        image.isTemplate = false
        if size == 15 { statusIconCache[status] = image }
        return image
    }

    struct Resolved {
        let canvas: NSColor
        let foreground: NSColor
        let strongForeground: NSColor
        let muted: NSColor
        let messageSurface: NSColor
        let card: NSColor
        let inset: NSColor
        let border: NSColor
        let ring: NSColor
        let hover: NSColor
        let primary: NSColor
        let destructive: NSColor
        let attention: NSColor

        init(_ style: AgentPaneStyle) {
            canvas = NSColor(style.canvas)
            foreground = NSColor(style.foreground)
            strongForeground = NSColor(style.strongForeground)
            muted = NSColor(style.muted)
            messageSurface = NSColor(style.messageSurface)
            card = NSColor(style.card)
            inset = NSColor(style.inset)
            border = NSColor(style.border)
            ring = NSColor(style.ring)
            hover = NSColor(style.hover)
            primary = NSColor(style.primary)
            destructive = NSColor(style.destructive)
            attention = NSColor(style.attention)
        }
    }

    private static var cachedDefault: Resolved?
    static func resolve(_ style: AgentPaneStyle) -> Resolved {
        if style.bodySize == AgentPaneStyle.current.bodySize,
           style.columnWidth == AgentPaneStyle.current.columnWidth,
           style.typeface == AgentPaneStyle.current.typeface,
           let cachedDefault {
            return cachedDefault
        }
        let r = Resolved(style)
        if style.bodySize == AgentPaneStyle.current.bodySize,
           style.columnWidth == AgentPaneStyle.current.columnWidth,
           style.typeface == AgentPaneStyle.current.typeface {
            cachedDefault = r
        }
        return r
    }

    private struct SymbolKey: Hashable {
        let name: String
        let size: CGFloat
        let weight: NSFont.Weight
        let rgba: UInt32
    }

    private static var symbolCache: [SymbolKey: NSImage] = [:]

    static func rgbaKey(_ color: NSColor) -> UInt32 {
        guard let rgb = color.usingColorSpace(.sRGB) else { return 0 }
        return (UInt32((rgb.redComponent * 255).rounded()) << 24)
            | (UInt32((rgb.greenComponent * 255).rounded()) << 16)
            | (UInt32((rgb.blueComponent * 255).rounded()) << 8)
            | UInt32((rgb.alphaComponent * 255).rounded())
    }

    static func purgeCaches() {
        symbolCache.removeAll(keepingCapacity: false)
        cachedDefault = nil
    }

    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor? = nil) -> NSImage? {
        let rgba = color.map(rgbaKey) ?? 0
        let key = SymbolKey(name: name, size: size, weight: weight, rgba: rgba)
        if let hit = symbolCache[key] { return hit }
        guard var img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight)) else { return nil }
        if let color {
            img = img.withSymbolConfiguration(.init(paletteColors: [color])) ?? img
            img.isTemplate = false
        }
        if symbolCache.count > 192 { symbolCache.removeAll(keepingCapacity: true) }
        symbolCache[key] = img
        return img
    }
}

/// Zero-backing-store procedural surface for real windows (`wantsUpdateLayer == true`),
/// with fallback vector `draw(_:)` for offscreen `cacheDisplay` probes.
@MainActor
class NativeSurfaceView: NSView {
    var fillColor: NSColor = .clear { didSet { if fillColor != oldValue { invalidateAppearance() } } }
    var borderColor: NSColor = .clear { didSet { if borderColor != oldValue { invalidateAppearance() } } }
    var borderWidth: CGFloat = 0 { didSet { if borderWidth != oldValue { invalidateAppearance() } } }
    var cornerRadius: CGFloat = 0 { didSet { if cornerRadius != oldValue { invalidateAppearance() } } }
    var openBottom = false { didSet { if openBottom != oldValue { invalidateAppearance() } } }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { !openBottom }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func invalidateAppearance() {
        needsDisplay = true
        if wantsUpdateLayer { updateLayer() }
    }

    override func updateLayer() {
        guard let layer, !openBottom else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = fillColor.cgColor
            layer.borderColor = borderColor.cgColor
        }
        layer.borderWidth = borderWidth
        layer.cornerRadius = cornerRadius
        layer.cornerCurve = .continuous
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        if openBottom {
            let r = cornerRadius
            let fillPath = NSBezierPath()
            fillPath.move(to: NSPoint(x: bounds.minX, y: bounds.maxY))
            fillPath.line(to: NSPoint(x: bounds.minX, y: bounds.minY + r))
            fillPath.appendArc(from: NSPoint(x: bounds.minX, y: bounds.minY),
                               to: NSPoint(x: bounds.minX + r, y: bounds.minY), radius: r)
            fillPath.line(to: NSPoint(x: bounds.maxX - r, y: bounds.minY))
            fillPath.appendArc(from: NSPoint(x: bounds.maxX, y: bounds.minY),
                               to: NSPoint(x: bounds.maxX, y: bounds.minY + r), radius: r)
            fillPath.line(to: NSPoint(x: bounds.maxX, y: bounds.maxY))
            fillPath.close()
            if fillColor.alphaComponent > 0 {
                fillColor.setFill()
                fillPath.fill()
            }
            if borderWidth > 0, borderColor.alphaComponent > 0 {
                let inset = bounds.insetBy(dx: borderWidth * 0.5, dy: borderWidth * 0.5)
                let stroke = NSBezierPath()
                stroke.move(to: NSPoint(x: inset.minX, y: bounds.maxY))
                stroke.line(to: NSPoint(x: inset.minX, y: inset.minY + r))
                stroke.appendArc(from: NSPoint(x: inset.minX, y: inset.minY),
                                 to: NSPoint(x: inset.minX + r, y: inset.minY), radius: r)
                stroke.line(to: NSPoint(x: inset.maxX - r, y: inset.minY))
                stroke.appendArc(from: NSPoint(x: inset.maxX, y: inset.minY),
                                 to: NSPoint(x: inset.maxX, y: inset.minY + r), radius: r)
                stroke.line(to: NSPoint(x: inset.maxX, y: bounds.maxY))
                stroke.lineWidth = borderWidth
                borderColor.setStroke()
                stroke.stroke()
            }
            return
        }
        if fillColor.alphaComponent > 0 {
            fillColor.setFill()
            if cornerRadius > 0 {
                NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            } else {
                bounds.fill()
            }
        }
        if borderWidth > 0, borderColor.alphaComponent > 0 {
            let strokeRect = bounds.insetBy(dx: borderWidth * 0.5, dy: borderWidth * 0.5)
            let path = NSBezierPath(roundedRect: strokeRect, xRadius: max(0, cornerRadius - borderWidth * 0.5),
                                    yRadius: max(0, cornerRadius - borderWidth * 0.5))
            path.lineWidth = borderWidth
            borderColor.setStroke()
            path.stroke()
        }
    }
}

@MainActor
enum NativePlainTextMeasure {
    private static let storage = NSTextStorage()
    private static let manager = NSLayoutManager()
    private static let container: NSTextContainer = {
        let c = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        c.lineFragmentPadding = 0
        c.widthTracksTextView = false
        manager.addTextContainer(c)
        storage.addLayoutManager(manager)
        return c
    }()

    private struct CacheKey: Hashable {
        let textHash: Int
        let utf8Count: Int
        let widthQuarter: Int
        let fontSizeTenths: Int
        let weightRaw: Int
        let mono: Bool
        let lineSpacingTenths: Int
        let typeface: AgentTypeface
        let maxLines: Int
    }

    private static var cache: [CacheKey: (source: String, size: NSSize)] = [:]
    private static var cacheRing: [CacheKey?] = Array(repeating: nil, count: 192)
    private static var cacheCursor = 0

    static func purgeCache() {
        cache.removeAll(keepingCapacity: false)
        cacheRing = Array(repeating: nil, count: 192)
        cacheCursor = 0
        storage.setAttributedString(NSAttributedString())
    }

    static func buildAttributed(
        _ text: String,
        typeface: AgentTypeface,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        mono: Bool = false,
        tabularDigits: Bool = false,
        lineSpacing: CGFloat = 0,
        color: NSColor,
        alignment: NSTextAlignment = .left,
        lineBreakMode: NSLineBreakMode = .byWordWrapping
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.alignment = alignment
        paragraph.lineBreakMode = lineBreakMode
        let font = tabularDigits ? MetricTypography.font(size: size, weight: weight) : mono ? typeface.monoBlock(size: size, weight: weight) : typeface.nsFont(size: size, weight: weight)
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        if !tabularDigits, let cell = typeface.cell {
            let out = NSMutableAttributedString()
            let lines = text.components(separatedBy: "\n")
            for (idx, line) in lines.enumerated() {
                AgentGrid.append(line, to: out, font: font, cell: cell, attributes: baseAttrs)
                if idx + 1 < lines.count {
                    out.append(NSAttributedString(string: "\n", attributes: baseAttrs))
                }
            }
            return out
        }
        return NSAttributedString(string: text, attributes: baseAttrs)
    }

    static func measure(
        _ text: String,
        typeface: AgentTypeface,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        mono: Bool = false,
        lineSpacing: CGFloat = 0,
        width: CGFloat,
        maxLines: Int = 0
    ) -> NSSize {
        let clampedWidth = max(1, width)
        if text.isEmpty {
            let font = mono ? typeface.monoBlock(size: size, weight: weight) : typeface.nsFont(size: size, weight: weight)
            return NSSize(width: 0, height: ceil(manager.defaultLineHeight(for: font)))
        }
        let useCache = text.utf8.count <= 8192
        let key = CacheKey(
            textHash: text.hashValue,
            utf8Count: text.utf8.count,
            widthQuarter: Int((clampedWidth * 4).rounded()),
            fontSizeTenths: Int((size * 10).rounded()),
            weightRaw: Int((weight.rawValue * 1000).rounded()),
            mono: mono,
            lineSpacingTenths: Int((lineSpacing * 10).rounded()),
            typeface: typeface,
            maxLines: maxLines
        )
        if useCache, let hit = cache[key], hit.source == text {
            return hit.size
        }
        let attr = buildAttributed(
            text, typeface: typeface, size: size, weight: weight,
            mono: mono, lineSpacing: lineSpacing, color: .white
        )
        storage.setAttributedString(attr)
        container.maximumNumberOfLines = maxLines
        let targetSize = NSSize(width: clampedWidth, height: CGFloat.greatestFiniteMagnitude)
        if container.size != targetSize { container.size = targetSize }
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        let font = mono ? typeface.monoBlock(size: size, weight: weight) : typeface.nsFont(size: size, weight: weight)
        let minH = ceil(manager.defaultLineHeight(for: font))
        let result = NSSize(width: min(clampedWidth, ceil(used.width)), height: max(minH, ceil(used.height)))
        container.maximumNumberOfLines = 0
        if useCache {
            if cache[key] == nil {
                if let evicted = cacheRing[cacheCursor] { cache.removeValue(forKey: evicted) }
                cacheRing[cacheCursor] = key
                cacheCursor = (cacheCursor + 1) % cacheRing.count
            }
            cache[key] = (text, result)
        }
        return result
    }

    static func size(
        text: String,
        font: NSFont,
        lineSpacing: CGFloat = 0,
        typeface: AgentTypeface = .system,
        mono: Bool = false,
        width: CGFloat
    ) -> NSSize {
        measure(
            text,
            typeface: typeface,
            size: font.pointSize,
            mono: mono,
            lineSpacing: lineSpacing,
            width: width
        )
    }
}

/// Lightweight read-only selectable NSTextView without SwiftUI or spellchecking overhead.
@MainActor
final class NativeSelectableTextView: NSTextView {
    override func draw(_ dirtyRect: NSRect) {
        if lastConfig?.mono == true {
            AgentTextDrawing.withoutFontSmoothing { super.draw(dirtyRect) }
        } else {
            super.draw(dirtyRect)
        }
    }

    private var lastConfig: (text: String, typeface: AgentTypeface, size: CGFloat, weight: NSFont.Weight,
                             mono: Bool, tabularDigits: Bool, lineSpacing: CGFloat, colorKey: UInt32, alignment: NSTextAlignment, width: CGFloat,
                             diff: Bool)?
    private(set) var measuredSize: NSSize = .zero

    convenience init() {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        manager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        isRichText = false
        allowsUndo = false
        drawsBackground = false
        textContainerInset = .zero
        isHorizontallyResizable = false
        isVerticallyResizable = false
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
    }

    @discardableResult
    func configure(
        text: String,
        typeface: AgentTypeface = .system,
        size: CGFloat,
        weight: NSFont.Weight = .regular,
        mono: Bool = false,
        tabularDigits: Bool = false,
        lineSpacing: CGFloat = 0,
        color: NSColor,
        alignment: NSTextAlignment = .left,
        width: CGFloat,
        preserveSelection: Bool = false,
        diff: Bool = false
    ) -> NSSize {
        let clampedWidth = max(1, width)
        let cKey = NativePanePalette.rgbaKey(color)
        if let cfg = lastConfig, cfg.diff == diff,
           cfg.text == text, cfg.typeface == typeface, cfg.size == size, cfg.weight == weight,
           cfg.mono == mono, cfg.tabularDigits == tabularDigits, cfg.lineSpacing == lineSpacing, cfg.colorKey == cKey,
           cfg.alignment == alignment, abs(cfg.width - clampedWidth) < 0.25 {
            return measuredSize
        }
        let priorSelection = selectedRange()
        let sameText = lastConfig?.text == text
        if !sameText || lastConfig?.typeface != typeface || lastConfig?.size != size || lastConfig?.weight != weight
            || lastConfig?.tabularDigits != tabularDigits || lastConfig?.mono != mono || lastConfig?.lineSpacing != lineSpacing || lastConfig?.colorKey != cKey
            || lastConfig?.alignment != alignment || lastConfig?.diff != diff {
            let attr = NativePlainTextMeasure.buildAttributed(
                text, typeface: typeface, size: size, weight: weight,
                mono: mono, tabularDigits: tabularDigits, lineSpacing: lineSpacing, color: color, alignment: alignment
            )
            if diff {
                let colored = NSMutableAttributedString(attributedString: attr)
                Self.colorDiff(colored)
                textStorage?.setAttributedString(colored)
            } else {
                textStorage?.setAttributedString(attr)
            }
        }
        if let container = textContainer, let manager = layoutManager {
            let target = NSSize(width: clampedWidth, height: CGFloat.greatestFiniteMagnitude)
            if container.size != target { container.size = target }
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            let font = tabularDigits ? MetricTypography.font(size: size, weight: weight) : mono ? typeface.monoBlock(size: size, weight: weight) : typeface.nsFont(size: size, weight: weight)
            let minH = ceil(manager.defaultLineHeight(for: font))
            measuredSize = NSSize(width: min(clampedWidth, ceil(used.width)), height: max(minH, ceil(used.height)))
        }
        lastConfig = (text, typeface, size, weight, mono, tabularDigits, lineSpacing, cKey, alignment, clampedWidth, diff)
        if preserveSelection, sameText, NSMaxRange(priorSelection) <= (text as NSString).length {
            if selectedRange() != priorSelection { setSelectedRange(priorSelection) }
        } else if selectedRange() != NSRange(location: 0, length: 0) {
            setSelectedRange(NSRange(location: 0, length: 0))
        }
        return measuredSize
    }

    static func looksLikeDiff(_ text: String) -> Bool {
        var minus = false, plus = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).prefix(400) {
            if line.hasPrefix("@@") { return true }
            if line.hasPrefix("--- ") { minus = true }
            if line.hasPrefix("+++ ") { plus = true }
            if minus && plus { return true }
        }
        return false
    }

    static func colorDiff(_ text: NSMutableAttributedString) {
        let added = NSColor(AppTheme.statePassed)
        let removed = NSColor(AppTheme.stateFailed)
        let hunk = NSColor(AppTheme.accentInk)
        let ns = text.string as NSString
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines, .substringNotRequired]) { _, range, enclosing, _ in
            let line = ns.substring(with: range)
            if line.hasPrefix("+"), !line.hasPrefix("+++") {
                text.addAttribute(.foregroundColor, value: added, range: range)
                text.addAttribute(.backgroundColor, value: added.withAlphaComponent(0.12), range: enclosing)
            } else if line.hasPrefix("-"), !line.hasPrefix("---") {
                text.addAttribute(.foregroundColor, value: removed, range: range)
                text.addAttribute(.backgroundColor, value: removed.withAlphaComponent(0.12), range: enclosing)
            } else if line.hasPrefix("@@") {
                text.addAttribute(.foregroundColor, value: hunk, range: range)
            }
        }
    }

    func resetForReuse() {
        lastConfig = nil
        measuredSize = .zero
        if selectedRange() != NSRange(location: 0, length: 0) {
            setSelectedRange(NSRange(location: 0, length: 0))
        }
        textStorage?.setAttributedString(NSAttributedString())
    }
}

/// Pure AppKit label factory (single-line or multi-line non-editable NSTextField).
@MainActor
enum NativeLabel {
    static func make(
        font: NSFont = .systemFont(ofSize: MacType.list),
        color: NSColor = NativePanePalette.text,
        lines: Int = 1,
        breakMode: NSLineBreakMode = .byTruncatingTail,
        selectable: Bool = false
    ) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.isEditable = false
        field.isSelectable = selectable
        field.drawsBackground = false
        field.isBezeled = false
        field.font = font
        field.textColor = color
        field.maximumNumberOfLines = lines
        field.usesSingleLineMode = lines == 1
        field.lineBreakMode = breakMode
        if let cell = field.cell as? NSTextFieldCell {
            cell.wraps = lines != 1
            cell.isScrollable = false
            cell.lineBreakMode = breakMode
        }
        return field
    }
}

/// Versatile pure AppKit button supporting hover highlight, circles, pills, chips, and MenuAnchor.
@MainActor
final class NativeCustomButton: NSControl {
    static let forcedHover = ProcessInfo.processInfo.environment["TEXO_COMPOSER_HOVER"] == "1"

    enum ShapeStyle {
        case circle
        case capsule
        case rounded(CGFloat)
    }

    var shapeStyle: ShapeStyle = .rounded(MacRadius.medium) { didSet { needsDisplay = true } }
    var normalFill: NSColor = .clear { didSet { needsDisplay = true } }
    var hoverFill: NSColor = .clear { didSet { needsDisplay = true } }
    var borderStroke: NSColor = .clear { didSet { needsDisplay = true } }
    var borderWidth: CGFloat = 0 { didSet { needsDisplay = true } }
    var iconImage: NSImage? { didSet { needsDisplay = true } }
    var iconTint: NSColor? { didSet { needsDisplay = true } }
    var trailingIconImage: NSImage? { didSet { needsDisplay = true } }
    var secondaryIconImage: NSImage? { didSet { needsDisplay = true } }
    var titleText: String = "" { didSet { setAccessibilityLabel(accessibilityCustomLabel ?? titleText); needsDisplay = true } }
    var badgeText: String? { didSet { needsDisplay = true } }
    var badgeColor: NSColor = NativePanePalette.stateWaiting { didSet { needsDisplay = true } }
    var titleFont: NSFont = .systemFont(ofSize: MacType.list) { didSet { needsDisplay = true } }
    var titleColor: NSColor = NativePanePalette.text { didSet { needsDisplay = true } }
    var hoverTitleColor: NSColor? { didSet { needsDisplay = true } }
    var horizontalPadding: CGFloat = 8 { didSet { needsDisplay = true } }
    var spacing: CGFloat = 5 { didSet { needsDisplay = true } }
    override var lineBreakMode: NSLineBreakMode {
        didSet { needsDisplay = true }
    }
    var accessibilityCustomLabel: String? {
        didSet { setAccessibilityLabel(accessibilityCustomLabel ?? titleText) }
    }
    var accessibilityCustomValue: String? {
        didSet { setAccessibilityValue(accessibilityCustomValue) }
    }
    var onTap: (() -> Void)?
    var contextMenu: (() -> NSMenu?)?
    private(set) var menuAnchor: MenuAnchor?
    private var anchorView: MenuAnchorView.Flipped?
    var dimsWhenDisabled = true
    private var hovered = NativeCustomButton.forcedHover
    private var pressed = false
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var isEnabled: Bool {
        didSet {
            alphaValue = isEnabled || !dimsWhenDisabled ? 1.0 : 0.45
            needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func isAccessibilityElement() -> Bool { true }

    func attachMenuAnchor() -> MenuAnchor {
        if let menuAnchor { return menuAnchor }
        let anchor = MenuAnchor()
        let flipped = MenuAnchorView.Flipped(frame: bounds)
        flipped.autoresizingMask = [.width, .height]
        anchor.view = flipped
        addSubview(flipped)
        self.menuAnchor = anchor
        self.anchorView = flipped
        return anchor
    }

    override func layout() {
        super.layout()
        anchorView?.frame = bounds
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !Self.forcedHover else { return }
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        guard !Self.forcedHover else { return }
        hovered = false
        needsDisplay = true
    }

    private var trackingMouseDown = false

    override func rightMouseDown(with event: NSEvent) {
        if let menu = contextMenu?() {
            ContextMenuIsland.present(menu, event, self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        if event.modifierFlags.contains(.control), let menu = contextMenu?() {
            ContextMenuIsland.present(menu, event, self)
            return
        }
        if menuAnchor != nil {
            pressed = true
            needsDisplay = true
            onTap?()
            pressed = false
            needsDisplay = true
            return
        }
        trackingMouseDown = true
        pressed = true
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard trackingMouseDown else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let inside = bounds.insetBy(dx: -4, dy: -4).contains(pt)
        if pressed != inside {
            pressed = inside
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard trackingMouseDown else { return }
        trackingMouseDown = false
        let pt = convert(event.locationInWindow, from: nil)
        let fire = isEnabled && bounds.insetBy(dx: -4, dy: -4).contains(pt)
        pressed = false
        needsDisplay = true
        if fire { onTap?() }
    }

    override func performClick(_ sender: Any?) {
        guard isEnabled else { return }
        onTap?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onTap?()
        return true
    }

    func fittingWidth(maxWidth: CGFloat = .greatestFiniteMagnitude) -> CGFloat {
        var w = horizontalPadding * 2
        var items = 0
        if let iconImage {
            w += ceil(iconImage.size.width)
            items += 1
        }
        if !titleText.isEmpty {
            if items > 0 { w += spacing }
            let size = (titleText as NSString).size(withAttributes: [.font: titleFont])
            w += ceil(size.width)
            items += 1
        }
        if let badgeText, !badgeText.isEmpty {
            if items > 0 { w += spacing }
            let size = (badgeText as NSString).size(withAttributes: [.font: titleFont])
            w += ceil(size.width)
            items += 1
        }
        if let secondaryIconImage {
            if items > 0 { w += 3 }
            w += ceil(secondaryIconImage.size.width)
            items += 1
        }
        if let trailingIconImage {
            if items > 0 { w += 3 }
            w += ceil(trailingIconImage.size.width)
        }
        return min(maxWidth, ceil(w))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let radius: CGFloat = switch shapeStyle {
        case .circle: min(bounds.width, bounds.height) * 0.5
        case .capsule: min(bounds.width, bounds.height) * 0.5
        case .rounded(let r): r
        }
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        if normalFill.alphaComponent > 0 {
            let fill = pressed ? normalFill.withAlphaComponent(normalFill.alphaComponent * 0.8) : normalFill
            fill.setFill()
            path.fill()
        }
        if (hovered || Self.forcedHover) && isEnabled && hoverFill.alphaComponent > 0 {
            hoverFill.setFill()
            path.fill()
        }
        if borderWidth > 0 && borderStroke.alphaComponent > 0 {
            let strokeRect = bounds.insetBy(dx: borderWidth * 0.5, dy: borderWidth * 0.5)
            let sp = NSBezierPath(roundedRect: strokeRect, xRadius: max(0, radius - borderWidth * 0.5),
                                  yRadius: max(0, radius - borderWidth * 0.5))
            sp.lineWidth = borderWidth
            borderStroke.setStroke()
            sp.stroke()
        }

        // Icon-only centered fast path
        if titleText.isEmpty && (badgeText == nil || badgeText?.isEmpty == true)
            && trailingIconImage == nil && secondaryIconImage == nil, let icon = iconImage {
            let sz = icon.size
            let rect = NSRect(x: floor((bounds.width - sz.width) * 0.5),
                              y: floor((bounds.height - sz.height) * 0.5),
                              width: sz.width, height: sz.height)
            drawIcon(icon, in: rect, tint: (hovered ? hoverTitleColor : nil) ?? iconTint ?? titleColor)
            return
        }

        var x = horizontalPadding
        var rightEdge = bounds.width - horizontalPadding
        let activeColor = (hovered ? hoverTitleColor : nil) ?? titleColor

        if let trailing = trailingIconImage {
            let sz = trailing.size
            rightEdge -= sz.width
            let rect = NSRect(x: rightEdge, y: floor((bounds.height - sz.height) * 0.5), width: sz.width, height: sz.height)
            drawIcon(trailing, in: rect, tint: activeColor)
            rightEdge -= 3
        }
        if let secondary = secondaryIconImage {
            let sz = secondary.size
            rightEdge -= sz.width
            let rect = NSRect(x: rightEdge, y: floor((bounds.height - sz.height) * 0.5), width: sz.width, height: sz.height)
            drawIcon(secondary, in: rect, tint: iconTint ?? activeColor)
            rightEdge -= 3
        }

        if let icon = iconImage {
            let sz = icon.size
            let rect = NSRect(x: x, y: floor((bounds.height - sz.height) * 0.5), width: sz.width, height: sz.height)
            drawIcon(icon, in: rect, tint: iconTint ?? activeColor)
            x += ceil(sz.width) + spacing
        }

        var badgeWidth: CGFloat = 0
        if let badgeText, !badgeText.isEmpty {
            let bSize = (badgeText as NSString).size(withAttributes: [.font: titleFont])
            badgeWidth = min(max(0, rightEdge - x), ceil(bSize.width))
        }

        if !titleText.isEmpty {
            let avail = max(0, rightEdge - x - (badgeWidth > 0 ? badgeWidth + spacing : 0))
            if avail > 1 {
                let p = NSMutableParagraphStyle()
                p.lineBreakMode = lineBreakMode
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: titleFont,
                    .foregroundColor: activeColor,
                    .paragraphStyle: p,
                ]
                let tSize = (titleText as NSString).size(withAttributes: attrs)
                let ty = floor((bounds.height - tSize.height) * 0.5)
                (titleText as NSString).draw(in: NSRect(x: x, y: ty, width: avail, height: ceil(tSize.height)), withAttributes: attrs)
                x += min(avail, ceil(tSize.width)) + spacing
            }
        }

        if let badgeText, !badgeText.isEmpty, badgeWidth > 0 {
            let p = NSMutableParagraphStyle()
            p.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: titleFont,
                .foregroundColor: badgeColor,
                .paragraphStyle: p,
            ]
            let bSize = (badgeText as NSString).size(withAttributes: attrs)
            let by = floor((bounds.height - bSize.height) * 0.5)
            (badgeText as NSString).draw(in: NSRect(x: x, y: by, width: max(0, rightEdge - x), height: ceil(bSize.height)), withAttributes: attrs)
        }
    }

    private func drawIcon(_ image: NSImage, in rect: NSRect, tint: NSColor) {
        if image.isTemplate {
            guard let ctx = NSGraphicsContext.current?.cgContext,
                  let cg = image.cgImage(forProposedRect: nil, context: NSGraphicsContext.current, hints: nil) else {
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                return
            }
            ctx.saveGState()
            ctx.translateBy(x: rect.minX, y: rect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            let local = CGRect(origin: .zero, size: rect.size)
            ctx.clip(to: local, mask: cg)
            ctx.setFillColor(tint.cgColor)
            ctx.fill(local)
            ctx.restoreGState()
        } else {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
}

@MainActor
final class NativeUnseenPillView: NSView {
    private let button = NativeCustomButton(frame: .zero)
    private var currentState: (unseen: TranscriptUnseen, away: Bool)?
    var onJump: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        button.normalFill = NSColor(AppTheme.surfaceHover)
        button.hoverFill = NativePanePalette.text.withAlphaComponent(0.06)
        button.borderStroke = NativePanePalette.text.withAlphaComponent(0.07)
        button.borderWidth = 1
        button.titleColor = NSColor(AppTheme.text)
        button.titleFont = .systemFont(ofSize: MacType.secondary)
        button.wantsLayer = true
        refreshShadow()
        button.layer?.shadowOpacity = Float(MacElevation.raised.opacity)
        button.layer?.shadowRadius = MacElevation.raised.blur
        button.layer?.shadowOffset = CGSize(width: 0, height: MacElevation.raised.y)
        button.onTap = { [weak self] in self?.onJump?() }
        addSubview(button)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshShadow()
    }

    private func refreshShadow() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            button.layer?.shadowColor = NSColor(AppTheme.shadow).cgColor
        }
    }

    func update(unseen: TranscriptUnseen, away: Bool) {
        if let cur = currentState, cur.unseen == unseen, cur.away == away { return }
        currentState = (unseen, away)
        if unseen.any {
            let label = unseen.count > 0 ? L10n.tr("New messages: %lld", unseen.count) : "New content"
            button.shapeStyle = .capsule
            button.iconImage = NativePanePalette.symbol("arrow.down", size: MacType.footnote, weight: .semibold, color: NSColor(AppTheme.text))
            button.titleText = label
            button.horizontalPadding = 12
            button.spacing = 6
            button.toolTip = "Go to Latest"
            button.accessibilityCustomLabel = label
            let w = button.fittingWidth()
            frame.size = NSSize(width: w, height: 28)
            button.frame = bounds
            button.layer?.cornerRadius = MacRadius.large
            isHidden = false
        } else if away {
            button.shapeStyle = .circle
            button.iconImage = NativePanePalette.symbol("arrow.down", size: MacType.caption, weight: .semibold, color: NSColor(AppTheme.text))
            button.titleText = ""
            button.toolTip = "Back to Bottom"
            button.accessibilityCustomLabel = "Back to Bottom"
            frame.size = NSSize(width: 28, height: 28)
            button.frame = bounds
            button.layer?.cornerRadius = MacRadius.large
            isHidden = false
        } else {
            isHidden = true
        }
        superview?.needsLayout = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isHidden ? nil : super.hitTest(point)
    }
}

/// Pure AppKit LocalFeedbackButton + NSPopover.
@MainActor
final class NativeLocalFeedbackButton: NSView {
    private let button = NativeCustomButton(frame: .zero)
    private var popover: NSPopover?
    private var titleText = ""
    private var errorText: String?
    private var labelText: String?
    private var recoveryTitle: String?
    private var recoverAction: (() -> Void)?
    private var secondaryTitle: String?
    private var secondaryAction: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        button.shapeStyle = .rounded(MacRadius.medium)
        button.hoverFill = NativePanePalette.text.withAlphaComponent(0.06)
        button.titleFont = .systemFont(ofSize: MacType.caption)
        button.titleColor = NSColor(AppTheme.stateWaiting)
        button.iconTint = NSColor(AppTheme.stateWaiting)
        button.horizontalPadding = 4
        button.spacing = 4
        button.onTap = { [weak self] in self?.showPopover() }
        addSubview(button)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var hasError: Bool { errorText != nil }

    var requiredSize: NSSize {
        guard errorText != nil else { return .zero }
        return NSSize(width: labelText == nil ? 24 : 84, height: 24)
    }

    func configure(
        title: String,
        error: String?,
        label: String? = nil,
        recoveryTitle: String? = nil,
        recover: (() -> Void)? = nil,
        secondaryTitle: String? = nil,
        secondaryAction: (() -> Void)? = nil
    ) {
        self.titleText = title
        self.errorText = error
        self.labelText = label
        self.recoveryTitle = recoveryTitle
        self.recoverAction = recover
        self.secondaryTitle = secondaryTitle
        self.secondaryAction = secondaryAction

        let visible = error != nil
        isHidden = !visible
        button.isEnabled = visible
        button.iconImage = NativePanePalette.symbol("exclamationmark.circle", size: MacType.secondary, weight: .regular, color: NSColor(AppTheme.stateWaiting))
        button.titleText = label ?? ""
        button.toolTip = title
        button.accessibilityCustomLabel = title
        if let popover, popover.isShown {
            (popover.contentViewController as? NativeFeedbackPopoverController)?.reload(
                title: title, error: error, recoveryTitle: recoveryTitle,
                recover: recover, secondaryTitle: secondaryTitle, secondaryAction: secondaryAction
            )
        }
    }

    override func layout() {
        super.layout()
        button.frame = bounds
    }

    private func showPopover() {
        guard errorText != nil else { return }
        if let existing = popover, existing.isShown {
            existing.performClose(nil)
            return
        }
        let vc = NativeFeedbackPopoverController(
            title: titleText,
            error: errorText,
            recoveryTitle: recoveryTitle,
            recover: recoverAction,
            secondaryTitle: secondaryTitle,
            secondaryAction: { [weak self] in
                self?.secondaryAction?()
                self?.popover?.performClose(nil)
            },
            close: { [weak self] in self?.popover?.performClose(nil) }
        )
        let pop = NSPopover()
        pop.behavior = .transient
        vc.popover = pop
        pop.contentViewController = vc
        vc.loadViewIfNeeded()
        if vc.preferredContentSize.width > 0, vc.preferredContentSize.height > 0 {
            pop.contentSize = vc.preferredContentSize
        }
        pop.show(relativeTo: bounds, of: self, preferredEdge: .minY)
        self.popover = pop
    }
}

@MainActor
private final class NativeFeedbackPopoverController: NSViewController {
    weak var popover: NSPopover?
    private var titleString: String
    private var errorString: String?
    private var recoveryTitle: String?
    private var recover: (() -> Void)?
    private var secondaryTitle: String?
    private var secondaryAction: (() -> Void)?
    private let onClose: () -> Void
    private var showsDetails = false

    init(
        title: String,
        error: String?,
        recoveryTitle: String?,
        recover: (() -> Void)?,
        secondaryTitle: String?,
        secondaryAction: (() -> Void)?,
        close: @escaping () -> Void
    ) {
        self.titleString = title
        self.errorString = error
        self.recoveryTitle = recoveryTitle
        self.recover = recover
        self.secondaryTitle = secondaryTitle
        self.secondaryAction = secondaryAction
        self.onClose = close
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = FlippedStackContainer(frame: .zero)
        rebuild()
    }

    func reload(
        title: String,
        error: String?,
        recoveryTitle: String?,
        recover: (() -> Void)?,
        secondaryTitle: String?,
        secondaryAction: (() -> Void)?
    ) {
        self.titleString = title
        self.errorString = error
        self.recoveryTitle = recoveryTitle
        self.recover = recover
        self.secondaryTitle = secondaryTitle
        self.secondaryAction = secondaryAction
        if isViewLoaded { rebuild() }
    }

    private func rebuild() {
        view.subviews.forEach { $0.removeFromSuperview() }
        let width: CGFloat = 320
        let pad: CGFloat = 16
        let contentW = width - pad * 2
        var y: CGFloat = pad

        let container = FlippedStackContainer(frame: .zero)
        let closeBtn = NSButton(title: L10n.tr("Close"), target: self, action: #selector(closeTapped))
        closeBtn.bezelStyle = .rounded
        closeBtn.controlSize = .small
        closeBtn.sizeToFit()
        closeBtn.frame.origin = NSPoint(x: width - pad - closeBtn.frame.width, y: y)
        container.addSubview(closeBtn)
        y += closeBtn.frame.height + 10

        guard let error = errorString else {
            let solved = NativeLabel.make(font: .systemFont(ofSize: MacType.list), color: NativePanePalette.text)
            solved.stringValue = L10n.tr("Related issue resolved")
            solved.frame = NSRect(x: pad, y: y, width: contentW, height: 20)
            container.addSubview(solved)
            y += 20 + pad
            container.frame = NSRect(x: 0, y: 0, width: width, height: y)
            view.addSubview(container)
            applyPopoverContentSize(container.frame.size, in: popover)
            return
        }

        let head = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .semibold), color: NativePanePalette.text, lines: 0, breakMode: .byWordWrapping)
        head.stringValue = titleString
        let headH = ceil(head.sizeThatFits(NSSize(width: contentW, height: .greatestFiniteMagnitude)).height)
        head.frame = NSRect(x: pad, y: y, width: contentW, height: headH)
        container.addSubview(head)
        y += headH + 8

        let summary = FeedbackText.summary(error)
        let msg = NativeSelectableTextView()
        let msgSize = msg.configure(text: summary, size: 12, color: NativePanePalette.text, width: contentW)
        msg.frame = NSRect(x: pad, y: y, width: contentW, height: msgSize.height)
        container.addSubview(msg)
        y += msgSize.height + 10

        var bx = pad
        if let recoveryTitle, recover != nil {
            let rBtn = NSButton(title: recoveryTitle, target: self, action: #selector(recoverTapped))
            rBtn.bezelStyle = .rounded
            rBtn.controlSize = .small
            rBtn.sizeToFit()
            rBtn.frame.origin = NSPoint(x: bx, y: y)
            container.addSubview(rBtn)
            bx += rBtn.frame.width + 8
        }
        let dBtn = NSButton(title: showsDetails ? "Hide Details" : "View Details", target: self, action: #selector(toggleDetails))
        dBtn.bezelStyle = .rounded
        dBtn.controlSize = .small
        dBtn.sizeToFit()
        dBtn.frame.origin = NSPoint(x: bx, y: y)
        container.addSubview(dBtn)
        y += dBtn.frame.height + 10

        if showsDetails {
            let diagnostics = FeedbackText.diagnostics(error)
            let scroll = NSScrollView(frame: NSRect(x: pad, y: y, width: contentW, height: 140))
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = true
            scroll.backgroundColor = NSColor(AppTheme.insetFill).withAlphaComponent(0.2)
            let detailText = NativeSelectableTextView()
            let dSize = detailText.configure(text: diagnostics, size: 11, mono: true, color: NativePanePalette.mutedText, width: max(1, contentW - 12))
            detailText.frame = NSRect(x: 0, y: 0, width: max(1, contentW - 12), height: dSize.height)
            scroll.documentView = detailText
            scroll.frame.size.height = min(160, max(44, dSize.height + 8))
            container.addSubview(scroll)
            y += scroll.frame.height + 8

            let copyBtn = NSButton(title: L10n.tr("Copy Diagnostics"), target: self, action: #selector(copyDiagnostics))
            copyBtn.bezelStyle = .rounded
            copyBtn.controlSize = .small
            copyBtn.sizeToFit()
            copyBtn.frame.origin = NSPoint(x: pad, y: y)
            container.addSubview(copyBtn)
            y += copyBtn.frame.height + 10
        }

        if let secondaryTitle, secondaryAction != nil {
            let sBtn = NSButton(title: secondaryTitle, target: self, action: #selector(secondaryTapped))
            sBtn.bezelStyle = .rounded
            sBtn.controlSize = .small
            sBtn.sizeToFit()
            sBtn.frame.origin = NSPoint(x: pad, y: y)
            container.addSubview(sBtn)
            y += sBtn.frame.height + 6

            let note = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 0, breakMode: .byWordWrapping)
            note.stringValue = L10n.tr("This only ends the local wait; the message is not retracted. Check the record before sending again.")
            let noteH = ceil(note.sizeThatFits(NSSize(width: contentW, height: .greatestFiniteMagnitude)).height)
            note.frame = NSRect(x: pad, y: y, width: contentW, height: noteH)
            container.addSubview(note)
            y += noteH + 8
        }

        y += pad - 8
        container.frame = NSRect(x: 0, y: 0, width: width, height: y)
        view.addSubview(container)
        applyPopoverContentSize(container.frame.size, in: popover)
    }

    @objc private func closeTapped() { onClose() }
    @objc private func recoverTapped() { recover?() }
    @objc private func secondaryTapped() { secondaryAction?() }
    @objc private func toggleDetails() {
        showsDetails.toggle()
        rebuild()
    }
    @objc private func copyDiagnostics() {
        guard let errorString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(FeedbackText.diagnostics(errorString), forType: .string)
    }
}

extension NSViewController {
    /// Applies dynamic content sizing for an `NSPopover` without overwriting
    /// AppKit's popover-managed `view.frame.origin` (which holds non-zero glass
    /// frame insets on macOS 26+).
    @MainActor
    func applyPopoverContentSize(_ size: NSSize, in popover: NSPopover? = nil) {
        if view.superview == nil {
            view.frame = NSRect(origin: .zero, size: size)
        }
        if preferredContentSize != size {
            preferredContentSize = size
        }
        if let popover, popover.contentSize != size {
            popover.contentSize = size
        }
    }
}

final class FlippedStackContainer: NSView {
    override var isFlipped: Bool { true }
}

/// Pure AppKit thumbnail button with proportional aspect fit and 8pt continuous corner radius.
@MainActor
final class NativeImageThumbnailButton: NSControl {
    private var image: NSImage?
    private var imageName = ""
    private var maxSize = NSSize(width: 200, height: 160)
    var onOpen: (() -> Void)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = MacRadius.medium
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func fittedSize(for image: NSImage, maxSize: NSSize) -> NSSize {
        let src = image.size
        guard src.width > 0, src.height > 0 else { return maxSize }
        let scale = min(1, maxSize.width / src.width, maxSize.height / src.height)
        return NSSize(width: max(1, ceil(src.width * scale)), height: max(1, ceil(src.height * scale)))
    }

    func configure(image: NSImage, name: String, maxSize: NSSize, onOpen: @escaping () -> Void) -> NSSize {
        self.image = image
        self.imageName = name
        self.maxSize = maxSize
        self.onOpen = onOpen
        toolTip = L10n.tr("Click to enlarge %@", name)
        setAccessibilityLabel(L10n.tr("Enlarge image: %@", name))
        needsDisplay = true
        return Self.fittedSize(for: image, maxSize: maxSize)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    private var trackingMouseDown = false

    override func mouseDown(with event: NSEvent) {
        trackingMouseDown = true
    }

    override func mouseUp(with event: NSEvent) {
        guard trackingMouseDown else { return }
        trackingMouseDown = false
        if bounds.insetBy(dx: -4, dy: -4).contains(convert(event.locationInWindow, from: nil)) {
            onOpen?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onOpen?()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, bounds.width > 0, bounds.height > 0 else { return }
        let path = NSBezierPath(roundedRect: bounds, xRadius: MacRadius.medium, yRadius: MacRadius.medium)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Pure AppKit image preview sheet replacing SwiftUI `.sheet(item: $expandedImage)`.
@MainActor
enum NativeImagePreviewSheet {
    private static var activeWindow: NSWindow?
    private static var activeController: PreviewController?

    static func present(_ item: AgentImagePreviewItem, in parentWindow: NSWindow?) {
        let host = parentWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        let screen = host?.screen?.visibleFrame.size ?? NSScreen.main?.visibleFrame.size ?? NSSize(width: 1200, height: 900)
        let size = NSSize(width: min(960, floor(screen.width * 0.85)), height: min(760, floor(screen.height * 0.85)))
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = NativePanePalette.surface
        let controller = PreviewController(item: item) { [weak host, weak panel] in
            guard let panel else { return }
            if let host, host.sheets.contains(panel) {
                host.endSheet(panel)
            } else {
                panel.orderOut(nil)
            }
            activeWindow = nil
            activeController = nil
        }
        panel.contentViewController = controller
        panel.setContentSize(size)
        activeWindow = panel
        activeController = controller
        if let host {
            host.beginSheet(panel)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    @MainActor
    private final class PreviewController: NSViewController {
        let item: AgentImagePreviewItem
        let onDismiss: () -> Void
        private let files: any AgentImageFiles = AgentImageFileService()
        private var saving = false
        private var saveError: String?
        private let feedback = NativeLocalFeedbackButton(frame: .zero)
        private var saveButton: NSButton?
        private let imageView = NSImageView()
        private let headerLine = NativeSurfaceView(frame: .zero)
        private let titleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .semibold), color: NativePanePalette.text, lines: 1, breakMode: .byTruncatingMiddle)
        private let closeButton = NativeCustomButton(frame: .zero)

        init(item: AgentImagePreviewItem, onDismiss: @escaping () -> Void) {
            self.item = item
            self.onDismiss = onDismiss
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func loadView() {
            let root = PreviewRootView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            root.onCancel = { [weak self] in self?.onDismiss() }
            titleLabel.stringValue = item.name
            root.addSubview(titleLabel)
            root.addSubview(feedback)
            if item.fileURL != nil {
                let btn = NSButton(title: L10n.tr("Save Original"), target: self, action: #selector(saveOriginal))
                btn.bezelStyle = .rounded
                btn.sizeToFit()
                root.addSubview(btn)
                saveButton = btn
            }
            closeButton.shapeStyle = .rounded(MacRadius.medium)
            closeButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.08)
            closeButton.iconImage = NativePanePalette.symbol("xmark", size: MacType.secondary, weight: .medium, color: NativePanePalette.mutedText)
            closeButton.toolTip = "Close Preview (Esc)"
            closeButton.accessibilityCustomLabel = "Close Image Preview"
            closeButton.onTap = { [weak self] in self?.onDismiss() }
            root.addSubview(closeButton)

            headerLine.fillColor = NativePanePalette.hairline
            root.addSubview(headerLine)

            imageView.image = item.image
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.setAccessibilityLabel(item.name)
            root.addSubview(imageView)

            root.onLayout = { [weak self, weak root] in
                guard let self, let root else { return }
                self.layout(in: root.bounds)
            }
            self.view = root
            syncState()
        }

        private func syncState() {
            saveButton?.isEnabled = !saving
            feedback.configure(
                title: "Couldn't save the image",
                error: saveError,
                recoveryTitle: "Choose Another Location",
                recover: { [weak self] in self?.saveOriginal() }
            )
            view.needsLayout = true
        }

        private func layout(in bounds: NSRect) {
            let headerH: CGFloat = 52
            var right = bounds.width - 16
            closeButton.frame = NSRect(x: right - 26, y: (headerH - 26) * 0.5, width: 26, height: 26)
            right -= 34
            if let saveButton {
                saveButton.sizeToFit()
                saveButton.frame = NSRect(x: right - saveButton.frame.width, y: floor((headerH - saveButton.frame.height) * 0.5),
                                          width: saveButton.frame.width, height: saveButton.frame.height)
                right = saveButton.frame.minX - 10
            }
            if feedback.hasError {
                let fSz = feedback.requiredSize
                feedback.frame = NSRect(x: right - fSz.width, y: (headerH - fSz.height) * 0.5, width: fSz.width, height: fSz.height)
                right = feedback.frame.minX - 8
            }
            let tSize = titleLabel.sizeThatFits(NSSize(width: max(40, right - 16), height: headerH))
            titleLabel.frame = NSRect(x: 16, y: floor((headerH - tSize.height) * 0.5), width: max(40, right - 16), height: ceil(tSize.height))
            headerLine.frame = NSRect(x: 0, y: headerH, width: bounds.width, height: 1)
            imageView.frame = NSRect(x: 16, y: headerH + 17, width: max(1, bounds.width - 32), height: max(1, bounds.height - headerH - 33))
        }

        @objc private func saveOriginal() {
            guard !saving, let source = item.fileURL else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = source.lastPathComponent
            panel.begin { [weak self] response in
                guard let self, response == .OK, let destination = panel.url,
                      destination.standardizedFileURL != source.standardizedFileURL else { return }
                self.saving = true
                self.syncState()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        self.saving = false
                        self.syncState()
                    }
                    do {
                        try await self.files.saveOriginal(from: source, to: destination)
                        self.saveError = nil
                    } catch {
                        if !FeedbackText.isCancellation(error) {
                            self.saveError = error.localizedDescription
                        }
                    }
                }
            }
        }
    }

    private final class PreviewRootView: NSView {
        var onLayout: (() -> Void)?
        var onCancel: (() -> Void)?
        override var isFlipped: Bool { true }
        override func layout() {
            super.layout()
            onLayout?()
        }
        override func cancelOperation(_ sender: Any?) {
            onCancel?()
        }
    }
}

/// Pure AppKit CtxAgentLogsSheet replacing SwiftUI `.sheet(isPresented: $showsLogs)`.
@MainActor
enum NativeCtxAgentLogsSheet {
    private static var activePanel: NSWindow?
    private static var activeController: LogsController?

    static func present(sessionID: String, remote: String?, in parentWindow: NSWindow?) {
        guard BuildEdition.current.agentDiagnosticsEnabled else { return }
        let host = parentWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = NativePanePalette.surface
        let controller = LogsController(sessionID: sessionID, remote: remote) { [weak host, weak panel] in
            guard let panel else { return }
            if let host, host.sheets.contains(panel) {
                host.endSheet(panel)
            } else {
                panel.orderOut(nil)
            }
            activePanel = nil
            activeController = nil
        }
        panel.contentViewController = controller
        activePanel = panel
        activeController = controller
        if let host {
            host.beginSheet(panel)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    @MainActor
    private final class LogsController: NSViewController {
        private let sessionID: String
        private let remote: String?
        private let directory: URL
        private let service: any AgentLogExporting = AgentLogExportService()
        private let onDismiss: () -> Void
        private var directoryExists = false
        private var exporting = false
        private var status = ""
        private var report: URL?

        init(sessionID: String, remote: String?, onDismiss: @escaping () -> Void) {
            self.sessionID = sessionID
            self.remote = remote
            self.directory = URL(fileURLWithPath: Paths.root()).appendingPathComponent("agents/\(sessionID)", isDirectory: true)
            self.onDismiss = onDismiss
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func loadView() {
            view = FlippedStackContainer(frame: NSRect(x: 0, y: 0, width: 560, height: 280))
            rebuild()
            if remote == nil {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.directoryExists = await self.service.directoryExists(sessionID: self.sessionID)
                    self.rebuild()
                }
            }
        }

        private func rebuild() {
            view.subviews.forEach { $0.removeFromSuperview() }
            let width: CGFloat = 560
            let pad: CGFloat = 24
            let contentW = width - pad * 2
            var y = pad

            let title = NativeLabel.make(font: .systemFont(ofSize: MacType.title, weight: .semibold), color: NativePanePalette.text)
            title.stringValue = L10n.tr("Session Log")
            title.sizeToFit()
            title.frame.origin = NSPoint(x: pad, y: y)
            view.addSubview(title)

            let doneBtn = NSButton(title: L10n.tr("Done"), target: self, action: #selector(closeTapped))
            doneBtn.bezelStyle = .rounded
            doneBtn.keyEquivalent = "\u{1b}"
            doneBtn.sizeToFit()
            doneBtn.frame.origin = NSPoint(x: width - pad - doneBtn.frame.width, y: y)
            view.addSubview(doneBtn)
            y += max(title.frame.height, doneBtn.frame.height) + 14

            let sub = NativeSelectableTextView()
            let subSz = sub.configure(text: L10n.tr("Session %@ · %@", sessionID, remote.map { L10n.tr("Remote %@", $0) } ?? L10n.tr("This Mac")),
                                      size: 11, color: NativePanePalette.mutedText, width: contentW)
            sub.frame = NSRect(x: pad, y: y, width: contentW, height: subSz.height)
            view.addSubview(sub)
            y += subSz.height + 12

            let desc = NativeLabel.make(font: .systemFont(ofSize: MacType.list), color: NativePanePalette.text, lines: 0, breakMode: .byWordWrapping)
            desc.stringValue = L10n.tr("By default keeps model requests and responses, tool output, approvals, and errors. Exports include the offline timeline and original files.")
            let descH = ceil(desc.sizeThatFits(NSSize(width: contentW, height: .greatestFiniteMagnitude)).height)
            desc.frame = NSRect(x: pad, y: y, width: contentW, height: descH)
            view.addSubview(desc)
            y += descH + 14

            if remote == nil {
                let dir = NativeSelectableTextView()
                let dirSz = dir.configure(text: directory.path, size: 11, mono: true, color: NativePanePalette.mutedText, width: contentW)
                dir.frame = NSRect(x: pad, y: y, width: contentW, height: dirSz.height)
                view.addSubview(dir)
                y += dirSz.height + 12

                let openBtn = NSButton(title: L10n.tr("Show Log Folder"), target: self, action: #selector(openDir))
                openBtn.bezelStyle = .rounded
                openBtn.isEnabled = directoryExists
                openBtn.sizeToFit()
                openBtn.frame.origin = NSPoint(x: pad, y: y)
                view.addSubview(openBtn)

                let expBtn = NSButton(title: exporting ? "Exporting…" : "Export and Open Visual Report", target: self, action: #selector(exportReport))
                expBtn.bezelStyle = .rounded
                expBtn.keyEquivalent = "\r"
                expBtn.isEnabled = !exporting
                expBtn.sizeToFit()
                expBtn.frame.origin = NSPoint(x: openBtn.frame.maxX + 10, y: y)
                view.addSubview(expBtn)
                y += max(openBtn.frame.height, expBtn.frame.height) + 12

                if report != nil {
                    let showBtn = NSButton(title: L10n.tr("Show Report in Finder"), target: self, action: #selector(revealReport))
                    showBtn.bezelStyle = .rounded
                    showBtn.sizeToFit()
                    showBtn.frame.origin = NSPoint(x: pad, y: y)
                    view.addSubview(showBtn)
                    y += showBtn.frame.height + 12
                }
            } else {
                let rNote = NativeLabel.make(font: .systemFont(ofSize: MacType.list), color: NativePanePalette.mutedText, lines: 0, breakMode: .byWordWrapping)
                rNote.stringValue = L10n.tr("Full logs stay on the remote machine. Logs for same-named sessions are not shown locally.")
                let rH = ceil(rNote.sizeThatFits(NSSize(width: contentW, height: .greatestFiniteMagnitude)).height)
                rNote.frame = NSRect(x: pad, y: y, width: contentW, height: rH)
                view.addSubview(rNote)
                y += rH + 12

                let copyBtn = NSButton(title: L10n.tr("Copy Remote Export Command"), target: self, action: #selector(copyRemoteCmd))
                copyBtn.bezelStyle = .rounded
                copyBtn.sizeToFit()
                copyBtn.frame.origin = NSPoint(x: pad, y: y)
                view.addSubview(copyBtn)
                y += copyBtn.frame.height + 12
            }

            if !status.isEmpty {
                let st = NativeSelectableTextView()
                let stSz = st.configure(text: status, size: 11, color: NativePanePalette.mutedText, width: contentW)
                st.frame = NSRect(x: pad, y: y, width: contentW, height: stSz.height)
                view.addSubview(st)
                y += stSz.height + 10
            }

            let foot = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 0, breakMode: .byWordWrapping)
            foot.stringValue = L10n.tr("The export is a snapshot at click time; running tasks keep recording. Share the entire report folder.")
            let footH = ceil(foot.sizeThatFits(NSSize(width: contentW, height: .greatestFiniteMagnitude)).height)
            foot.frame = NSRect(x: pad, y: y, width: contentW, height: footH)
            view.addSubview(foot)
            y += footH + pad

            view.frame = NSRect(x: 0, y: 0, width: width, height: y)
            preferredContentSize = view.frame.size
            view.window?.setContentSize(view.frame.size)
        }

        @objc private func closeTapped() { onDismiss() }
        @objc private func openDir() { NSWorkspace.shared.open(directory) }
        @objc private func revealReport() {
            if let report {
                NSWorkspace.shared.activateFileViewerSelecting([report])
            }
        }
        @objc private func copyRemoteCmd() {
            let quoted = "'" + sessionID.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let cmd = "texo-agent --home \"${TEXO_HOME:-$HOME/.texo}/agents\" --session \(quoted) logs export --output \"$HOME/texo-report-\(UUID().uuidString)\""
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cmd, forType: .string)
            status = "Copied. Run it in a remote terminal, then download the whole report folder and open it here."
            rebuild()
        }
        @objc private func exportReport() {
            guard !exporting, remote == nil else { return }
            exporting = true
            status = "Generating report…"
            rebuild()
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.exporting = false
                    self.rebuild()
                }
                do {
                    let out = try await self.service.export(sessionID: self.sessionID)
                    self.report = out
                    self.status = "Report exported."
                    if !NSWorkspace.shared.open(out.appendingPathComponent("index.html")) {
                        self.status = "Report exported; open index.html in Finder."
                    }
                } catch {
                    self.status = L10n.tr("Could not export logs: %@", error.localizedDescription)
                }
            }
        }
    }
}
