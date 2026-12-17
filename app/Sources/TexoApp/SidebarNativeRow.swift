import AppKit
import TexoCore

// MARK: - Items

/// One row of the pure AppKit sidebar list.
enum SidebarNativeItem: Equatable {
    case row(SidebarRowSnapshot)
    case creation(SidebarListSnapshot.Creation)
    case task(SidebarListSnapshot.TaskRow)
    case footer(hasTemporaryRows: Bool)

    var id: String {
        switch self {
        case let .row(snapshot): snapshot.row.id
        case let .creation(tab): tab.id
        case let .task(row): row.id
        case .footer: "sidebar-footer"
        }
    }
}

/// Values a row needs that do not live in the list snapshot: lookups the
/// coordinator resolves once per configuration.
struct SidebarRowExtras {
    var favicon: FaviconStore.Icon?
    var feedback: [FeedbackItem] = []
    var dropSlot: DropSlot?
    var tailTargeted = false
}

@MainActor
enum SidebarNativeMetrics {
    static let inset: CGFloat = 6
    static let indent: CGFloat = 16
    static let lead = MacSpace.x8
    static let pad = MacSpace.x8
    static let row = SidebarRowMetrics.height
    static let folderGap: CGFloat = 6
    static let folderHeader: CGFloat = 28
    static let metadata = SidebarRowMetrics.metadataHeight
    static let note: CGFloat = 15
    static let trailing: CGFloat = 22
    static let insertion: CGFloat = 2

    /// Same height rule the drag/drop and SwiftUI row shared (`RowView.height`).
    static func height(for snapshot: SidebarRowSnapshot) -> CGFloat {
        if case let .subagent(task, _) = snapshot.row.node {
            return row + (SidebarNativeRowView.subagentSubtitle(task) != nil ? metadata : 0)
        }
        if case .folder = snapshot.row.node { return folderGap + folderHeader }
        guard case .session = snapshot.row.node else { return row }
        let hasNote = !snapshot.note.isEmpty || snapshot.session?.noting == true
        return row + (hasNote ? note : 0)
    }
}

// MARK: - Text

@MainActor
enum SidebarText {
    private struct FontKey: Hashable { let size: CGFloat; let weight: CGFloat; let mono: Bool }
    private static var fonts: [FontKey: NSFont] = [:]
    private static var lineHeights: [FontKey: CGFloat] = [:]
    private static let measurer = NSLayoutManager()

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular, mono: Bool = false) -> NSFont {
        let key = FontKey(size: size, weight: weight.rawValue, mono: mono)
        if let hit = fonts[key] { return hit }
        let made = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            : NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        fonts[key] = made
        return made
    }

    static func lineHeight(_ font: NSFont) -> CGFloat {
        let key = FontKey(size: font.pointSize, weight: 0, mono: font.isFixedPitch)
        if let hit = lineHeights[key] { return hit }
        let height = ceil(measurer.defaultLineHeight(for: font))
        lineHeights[key] = height
        return height
    }

    static func make(_ string: String, font: NSFont, color: NSColor, strike: NSColor? = nil,
                     mode: NSLineBreakMode = .byTruncatingTail, kern: CGFloat = 0,
                     alignment: NSTextAlignment = .left) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = mode
        paragraph.alignment = alignment
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
        ]
        if let strike {
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attributes[.strikethroughColor] = strike
        }
        if kern != 0 { attributes[.kern] = kern }
        return NSAttributedString(string: string, attributes: attributes)
    }

    static func width(_ text: NSAttributedString) -> CGFloat { ceil(text.size().width) }

    /// One line, vertically centered on `midY`, truncated to `width`.
    static func draw(_ text: NSAttributedString, x: CGFloat, midY: CGFloat, width: CGFloat) {
        guard width > 1, let font = text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else { return }
        let height = lineHeight(font)
        text.draw(with: NSRect(x: x, y: midY - height / 2, width: width, height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
    }
}

// MARK: - Glyphs

@MainActor
enum SidebarGlyphs {
    private struct SymbolKey: Hashable {
        let name: String
        let size: CGFloat
        let weight: CGFloat
        let color: ObjectIdentifier
    }
    private static var symbols: [SymbolKey: NSImage] = [:]

    /// SF Symbol at a point size and weight, painted in `color` (a dynamic
    /// `NSColor` resolves in the drawing appearance). The size and palette
    /// configurations are combined; applying the palette alone would reset
    /// the point size to the default.
    static func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) -> NSImage? {
        let key = SymbolKey(name: name, size: size, weight: weight.rawValue, color: ObjectIdentifier(color))
        if let hit = symbols[key] { return hit }
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return nil }
        if symbols.count > 256 { symbols.removeAll(keepingCapacity: true) }
        symbols[key] = image
        return image
    }

    static func draw(_ image: NSImage?, centeredIn rect: CGRect) {
        guard let image else { return }
        let size = image.size
        image.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                              width: size.width, height: size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    static func drawTinted(_ image: NSImage, in rect: CGRect, color: NSColor, context ctx: CGContext) {
        ctx.saveGState()
        ctx.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        ctx.setBlendMode(.sourceAtop)
        ctx.setFillColor(color.cgColor)
        ctx.fill(rect)
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    /// `StatusSymbol` (hexagon + progress / pause / check) in Core Graphics.
    static func drawStatus(_ status: SidebarLayout.Status, in rect: CGRect, context ctx: CGContext) {
        let color = SidebarInk.stateIdle.cgColor
        let scale = min(rect.width, rect.height) / 16
        ctx.saveGState()
        ctx.translateBy(x: rect.midX - 8 * scale, y: rect.midY - 8 * scale)
        ctx.scaleBy(x: scale, y: scale)
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let outline = CGMutablePath()
        outline.move(to: CGPoint(x: 8, y: 1.4))
        for point in [CGPoint(x: 13.7, y: 4.7), CGPoint(x: 13.7, y: 11.3), CGPoint(x: 8, y: 14.6),
                      CGPoint(x: 2.3, y: 11.3), CGPoint(x: 2.3, y: 4.7)] { outline.addLine(to: point) }
        outline.closeSubpath()
        ctx.setLineWidth(1.65)
        ctx.addPath(outline)
        ctx.strokePath()
        switch status {
        case .todo: break
        case .doing:
            ctx.move(to: CGPoint(x: 8, y: 1.4))
            ctx.addLine(to: CGPoint(x: 8, y: 8))
            ctx.addLine(to: CGPoint(x: 13.7, y: 11.3))
            ctx.addLine(to: CGPoint(x: 13.7, y: 4.7))
            ctx.closePath()
            ctx.fillPath()
        case .waiting:
            ctx.setLineWidth(1.45)
            ctx.move(to: CGPoint(x: 6.2, y: 5.5)); ctx.addLine(to: CGPoint(x: 6.2, y: 10.5))
            ctx.move(to: CGPoint(x: 9.8, y: 5.5)); ctx.addLine(to: CGPoint(x: 9.8, y: 10.5))
            ctx.strokePath()
        case .done:
            ctx.setLineWidth(1.65)
            ctx.move(to: CGPoint(x: 5, y: 8))
            ctx.addLine(to: CGPoint(x: 7.1, y: 10))
            ctx.addLine(to: CGPoint(x: 11.1, y: 6))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    static let priorityWidth: CGFloat = 8

    static func drawHighPriority(in rect: CGRect, context ctx: CGContext) {
        let k = rect.width / 16
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: k, y: k)
        ctx.setStrokeColor(SidebarInk.priorityHigh.cgColor)
        ctx.setLineWidth(2)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.move(to: CGPoint(x: 8, y: 13)); ctx.addLine(to: CGPoint(x: 8, y: 3.5))
        ctx.move(to: CGPoint(x: 4.2, y: 7.2)); ctx.addLine(to: CGPoint(x: 8, y: 3.5)); ctx.addLine(to: CGPoint(x: 11.8, y: 7.2))
        ctx.strokePath()
        ctx.restoreGState()
    }

    enum Kind: Equatable {
        case agent, terminal, web, document
        init(_ session: Session) {
            switch session.kind {
            case .web: self = .web
            case .file, .page: self = .document
            case .agentStream: self = .agent
            case .terminal: self = session.isAgentSession ? .agent : .terminal
            }
        }
    }

    static func drawKind(_ kind: Kind, in rect: CGRect, color: NSColor, context ctx: CGContext) {
        let side = min(rect.width, rect.height)
        guard side > 0 else { return }
        let glyph = side * (15.0 / 16)
        let scale = glyph / 16
        ctx.saveGState()
        ctx.translateBy(x: rect.midX - glyph / 2, y: rect.midY - glyph / 2)
        ctx.scaleBy(x: scale, y: scale)
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.5 * 16 / 15)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let path = CGMutablePath()
        func line(_ a: (CGFloat, CGFloat), _ b: (CGFloat, CGFloat)) {
            path.move(to: CGPoint(x: a.0, y: a.1)); path.addLine(to: CGPoint(x: b.0, y: b.1))
        }
        switch kind {
        case .agent:
            line((8, 2.2), (8, 5.4)); line((8, 10.6), (8, 13.8))
            line((2.2, 8), (5.4, 8)); line((10.6, 8), (13.8, 8))
            line((4, 4), (6.1, 6.1)); line((9.9, 9.9), (12, 12))
            line((12, 4), (9.9, 6.1)); line((6.1, 9.9), (4, 12))
        case .terminal:
            path.addRoundedRect(in: CGRect(x: 2, y: 3, width: 12, height: 10), cornerWidth: 2, cornerHeight: 2)
            path.move(to: CGPoint(x: 5, y: 6.8)); path.addLine(to: CGPoint(x: 7, y: 8.4)); path.addLine(to: CGPoint(x: 5, y: 10))
            line((8.6, 10.2), (11, 10.2))
        case .web:
            path.addEllipse(in: CGRect(x: 2.4, y: 2.4, width: 11.2, height: 11.2))
            line((2.4, 8), (13.6, 8))
            path.move(to: CGPoint(x: 8, y: 2.4))
            path.addCurve(to: CGPoint(x: 8, y: 13.6), control1: CGPoint(x: 9.9, y: 4.4), control2: CGPoint(x: 9.9, y: 11.6))
            path.move(to: CGPoint(x: 8, y: 2.4))
            path.addCurve(to: CGPoint(x: 8, y: 13.6), control1: CGPoint(x: 6.1, y: 4.4), control2: CGPoint(x: 6.1, y: 11.6))
        case .document:
            path.move(to: CGPoint(x: 4, y: 2)); path.addLine(to: CGPoint(x: 9.2, y: 2)); path.addLine(to: CGPoint(x: 12, y: 4.8))
            path.addLine(to: CGPoint(x: 12, y: 14)); path.addLine(to: CGPoint(x: 4, y: 14)); path.closeSubpath()
            path.move(to: CGPoint(x: 9, y: 2)); path.addLine(to: CGPoint(x: 9, y: 5)); path.addLine(to: CGPoint(x: 12, y: 5))
            line((6, 8.2), (10, 8.2)); line((6, 10.8), (10, 10.8))
        }
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// `PriorityGlyph`: Jira-style direction + count, 8 points.
    static func drawPriority(_ priority: SidebarLayout.Priority, in rect: CGRect, context ctx: CGContext) {
        let size: CGFloat = 8
        switch priority {
        case .high:
            guard let chevron = symbol("chevron.up", size: size, weight: .bold, color: SidebarInk.priorityHigh) else { return }
            let h = chevron.size.height
            let overlap = size * 0.31
            let total = h * 2 - overlap
            let top = rect.midY - total / 2
            draw(chevron, centeredIn: CGRect(x: rect.minX, y: top, width: rect.width, height: h))
            draw(chevron, centeredIn: CGRect(x: rect.minX, y: top + h - overlap, width: rect.width, height: h))
        case .normal:
            let width = size * 0.86, bar = size * 0.22, gap = size * 0.28
            let top = rect.midY - (bar * 2 + gap) / 2
            ctx.setFillColor(SidebarInk.priorityNormal.cgColor)
            for y in [top, top + bar + gap] {
                ctx.addPath(CGPath(roundedRect: CGRect(x: rect.midX - width / 2, y: y, width: width, height: bar),
                                   cornerWidth: bar / 2, cornerHeight: bar / 2, transform: nil))
                ctx.fillPath()
            }
        case .low:
            draw(symbol("chevron.down", size: size, weight: .bold, color: SidebarInk.priorityLow), centeredIn: rect)
        case .none:
            break
        }
    }

    /// Clears `rects` down to the sidebar, then fills them with `backdrop`
    /// (the row's own hover / selection fill, or nothing).
    static func knockout(_ rects: [CGRect], backdrop: NSColor, context ctx: CGContext) {
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fill(rects)
        ctx.setBlendMode(.normal)
        let fill = backdrop.cgColor
        if fill.alpha > 0 {
            ctx.setFillColor(fill)
            ctx.fill(rects)
        }
        ctx.restoreGState()
    }

    /// Status dot (6×6) with the waiting halo or scheduled ring variants.
    static func drawDot(color: NSColor, at center: CGPoint, ring: Bool = false, halo: Bool = false, context ctx: CGContext) {
        let rect = CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)
        ctx.saveGState()
        if ring {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: rect.insetBy(dx: 0.75, dy: 0.75))
        } else {
            if halo {
                ctx.setFillColor(color.withAlphaComponent(0.18).cgColor)
                ctx.fillEllipse(in: rect.insetBy(dx: -3, dy: -3))
            }
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: rect)
        }
        ctx.restoreGState()
    }

    struct TagLayout {
        let chips: [(text: NSAttributedString, color: SidebarLayout.TagColor?, width: CGFloat)]
        let width: CGFloat
        let help: String
    }

    static func tags(_ tags: Set<String>, colors: [String: SidebarLayout.TagColor], limit: Int = 2) -> TagLayout? {
        guard !tags.isEmpty else { return nil }
        let sorted = tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var chips: [(NSAttributedString, SidebarLayout.TagColor?, CGFloat)] = []
        let font = SidebarText.font(MacType.footnote, .medium)
        for tag in sorted.prefix(limit) {
            let color = colors[tag]
            let text = SidebarText.make(tag, font: font, color: color == nil ? SidebarInk.muted : SidebarInk.text)
            chips.append((text, color, SidebarText.width(text) + 8))
        }
        if sorted.count > limit {
            let text = SidebarText.make("+\(sorted.count - limit)", font: MetricTypography.font(size: 10, weight: .medium), color: SidebarInk.muted)
            chips.append((text, nil, SidebarText.width(text) + 8))
        }
        let width = chips.reduce(0) { $0 + $1.2 } + CGFloat(max(0, chips.count - 1)) * 3
        let help = sorted.count <= 2 ? "Tags:" + sorted.joined(separator: L10n.tr(", "))
            : L10n.tr("Tags (%lld): ", sorted.count) + sorted.joined(separator: L10n.tr(", "))
        return TagLayout(chips: chips, width: width, help: help)
    }

    static func fittingTags(_ tags: Set<String>, colors: [String: SidebarLayout.TagColor], width: CGFloat) -> TagLayout? {
        for limit in stride(from: 2, through: 0, by: -1) {
            if let layout = Self.tags(tags, colors: colors, limit: limit), layout.width <= width { return layout }
        }
        return nil
    }

    /// Smallest width SwiftUI leaves a truncating chip: padding plus a sliver of text.
    static let chipMinimum: CGFloat = 12

    static func minimumWidth(_ layout: TagLayout) -> CGFloat {
        CGFloat(layout.chips.count) * chipMinimum + CGFloat(max(0, layout.chips.count - 1)) * 3
    }

    /// Chip widths compressed to `available` like SwiftUI's equal share: the
    /// narrow chips keep their size, the wide ones are capped evenly.
    static func chipWidths(_ layout: TagLayout, available: CGFloat) -> [CGFloat] {
        let natural = layout.chips.map(\.width)
        let gaps = CGFloat(max(0, natural.count - 1)) * 3
        var room = max(0, available - gaps)
        guard natural.reduce(0, +) > room else { return natural }
        var widths = Array(repeating: CGFloat(0), count: natural.count)
        var open = Array(natural.indices).sorted { natural[$0] < natural[$1] }
        while !open.isEmpty {
            let share = room / CGFloat(open.count)
            let first = open[0]
            if natural[first] <= share {
                widths[first] = natural[first]
                room -= natural[first]
                open.removeFirst()
            } else {
                for index in open { widths[index] = max(chipMinimum, floor(share)) }
                open.removeAll()
            }
        }
        return widths
    }

    static func drawTagOutline(in rect: CGRect, color: SidebarLayout.TagColor?, context ctx: CGContext) {
        let tint = SidebarInk.tag(color)
        let path = CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 3, cornerHeight: 3, transform: nil)
        if color != nil {
            ctx.setFillColor(tint.withAlphaComponent(0.12).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        }
        ctx.setStrokeColor(tint.withAlphaComponent(color == nil ? 0.35 : 0.5).cgColor)
        ctx.setLineWidth(1)
        ctx.addPath(path)
        ctx.strokePath()
    }

    static func drawTags(_ layout: TagLayout, x: CGFloat, midY: CGFloat, maxWidth: CGFloat, context ctx: CGContext) {
        var cursor = x
        let font = SidebarText.font(MacType.footnote, .medium)
        let height = SidebarText.lineHeight(font) + 2
        let widths = chipWidths(layout, available: maxWidth)
        for (index, chip) in layout.chips.enumerated() {
            let width = widths[index]
            let rect = CGRect(x: cursor, y: midY - height / 2, width: width, height: height)
            drawTagOutline(in: rect, color: chip.color, context: ctx)
            ctx.saveGState()
            ctx.clip(to: rect.insetBy(dx: 3, dy: 0))
            SidebarText.draw(chip.text, x: rect.minX + 4, midY: midY, width: max(chip.width - 8, width - 8))
            ctx.restoreGState()
            cursor += width + 3
        }
    }

    /// Draws a site favicon into a 14×14 centered square inside `rect`, clipping
    /// filled-square icons to a rounded rectangle.
    static func drawFavicon(_ favicon: FaviconStore.Icon, in rect: CGRect, context ctx: CGContext) {
        let side: CGFloat = 14
        let box = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        ctx.saveGState()
        if favicon.isFilledSquare {
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: side * 0.22, cornerHeight: side * 0.22, transform: nil))
            ctx.clip()
        }
        favicon.image.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                           hints: [.interpolation: NSImageInterpolation.high.rawValue])
        ctx.restoreGState()
    }

    /// The icon occupies 16 points. Its TUI badge can use the adjacent title gap.
    static func drawSessionIcon(_ session: Session, favicon: FaviconStore.Icon?, in rect: CGRect,
                                backdrop: NSColor = SidebarInk.sidebar, context ctx: CGContext) {
        if let icon = MenuIcon.session(program: session.brandProgram, kind: session.kind) {
            icon.drawSidebarIcon(in: rect, backdrop: backdrop === SidebarInk.noFill ? SidebarInk.sidebar : backdrop, context: ctx)
        } else {
            if case .web = session.kind, let favicon {
                drawFavicon(favicon, in: rect, context: ctx)
            } else if case let .file(path) = session.kind, !(path as NSString).pathExtension.isEmpty {
                draw(symbol(Files.isMarkdown(path) ? "doc.richtext" : "doc.text", size: MacType.list, weight: .medium,
                            color: SidebarInk.muted), centeredIn: rect)
            } else if case .file = session.kind {
                let height = 16 * 17.4 / 24
                NativeVectorMarks.drawFolder(open: false, in: CGRect(x: rect.minX, y: rect.midY - height / 2, width: 16, height: height),
                                             back: SidebarInk.accentSoft, front: SidebarInk.accent, context: ctx)
            } else if case .terminal = session.kind {
                draw(symbol("terminal", size: MacType.list, weight: .medium, color: SidebarInk.muted), centeredIn: rect)
            } else if case .web = session.kind {
                let image = WebIcon.nsImage(size: 16)
                let size = image.size
                drawTinted(image, in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                             width: size.width, height: size.height),
                           color: SidebarInk.accentSoft, context: ctx)
            } else {
                let name: String = switch session.kind {
                case .page: "rectangle.stack"
                case .agentStream: "bubble.left.and.bubble.right"
                default: "terminal"
                }
                draw(symbol(name, size: MacType.footnote, weight: .medium, color: SidebarInk.muted), centeredIn: rect)
            }
        }
    }
}

// MARK: - Row view

/// A sidebar row drawn entirely in AppKit: one layer-backed view, text and
/// glyphs drawn in `draw(_:)`, interactive parts are hit rectangles. Only a
/// rename/note editor and the CA busy ring are real subviews, and only while
/// they are needed. Configuration is a value comparison plus a redraw; there
/// is no view graph to build when a row scrolls into view.
@MainActor
final class SidebarNativeRowView: NSView, NSDraggingSource, NSTextFieldDelegate, NSViewToolTipOwner {
    static let identifier = NSUserInterfaceItemIdentifier("texo.sidebar.native-row")
    private static let iconHelp = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_ICON_HELP"] != "0"

    enum Hit: Equatable {
        case row, status, documents, changes, close, feedback, plus, expandAttention
        case pendingClose
    }

    private struct Region { let rect: CGRect; let hit: Hit }
    private struct Tip { let rect: CGRect; let text: String }
    fileprivate enum Editor: Equatable { case rename(String), note(String), folder(String) }

    weak var host: SidebarNativeListCoordinator?
    private(set) var item: SidebarNativeItem?
    private(set) var extras = SidebarRowExtras()
    private var drawing: [(CGContext) -> Void] = []
    private var regions: [Region] = []
    private var tips: [Tip] = []
    private var hovering = false
    private var hoverPoint: CGPoint?
    private var disclosureRect: CGRect?
    private var changeBadgeRect: CGRect?
    /// Probes / UI gallery: where the change mark sits in this row.
    var changeMarkRect: CGRect? { changeBadgeRect }
    private var closeArmed = false
    private var closeTimer: Timer?
    private var downPoint: CGPoint?
    private var downHit: Hit?
    private var dragStarted = false
    private var busyRing: BusyRingLayerView?
    private var signal: StatusSignalView?
    private var signalPlan: (identity: String, phase: StatusSignalView.Phase, center: CGPoint, color: NSColor)?
    private var editor: NSTextField?
    private var editorKind: Editor?
    private var editorCommitted = false
    private var tracking: NSTrackingArea?
    private(set) var buildCount = 0

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        NotificationCenter.default.addObserver(self, selector: #selector(agentIconsChanged),
                                               name: AgentIconStore.changed, object: nil)
        identifier = Self.identifier
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @objc private func agentIconsChanged() {
        needsDisplay = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SidebarNativeRowView 不走 nib") }

    var rowID: String { item?.id ?? "" }

    // MARK: Configuration

    func configure(_ item: SidebarNativeItem, extras: SidebarRowExtras) {
        if self.item?.id != item.id { resetInteraction() }
        // Same row, selection changed: fade the highlight in / out instead of cutting.
        else if case let .row(old) = self.item, case let .row(new) = item, old.selected != new.selected {
            fadeNextDraw(0.18)
        }
        self.item = item
        self.extras = extras
        updateDragRegistration()
        rebuild()
    }

    /// Only the drop marker changed (one list-wide indicator).
    func setDropSlot(_ slot: DropSlot?) {
        guard extras.dropSlot != slot else { return }
        extras.dropSlot = slot
        rebuild()
    }

    func setTailTargeted(_ targeted: Bool) {
        guard extras.tailTargeted != targeted else { return }
        extras.tailTargeted = targeted
        rebuild()
    }

    /// Cross-fades the row's next redraw (hover / selection surface changes,
    /// DS-24 `hover`). Render-server only; skipped under Reduce Motion and for
    /// rows not on screen.
    private func fadeNextDraw(_ duration: Double) {
        guard window != nil, let layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: kCATransition)  // CA stores transitions under this key anyway
    }

    private func resetInteraction() {
        hovering = false
        hoverPoint = nil
        closeArmed = false
        closeTimer?.invalidate()
        closeTimer = nil
        downPoint = nil
        downHit = nil
        removeEditor()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed, item != nil { rebuild() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            closeTimer?.invalidate()
            closeTimer = nil
        }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        for step in drawing { step(ctx) }
    }

    private func rebuild() {
        buildCount += 1
        drawing.removeAll(keepingCapacity: true)
        regions.removeAll(keepingCapacity: true)
        tips.removeAll(keepingCapacity: true)
        disclosureRect = nil
        changeBadgeRect = nil
        var ring: (center: CGPoint, color: NSColor)?
        signalPlan = nil
        var accessibility = ""
        setAccessibilityHelp(nil)
        setAccessibilityIdentifier(nil)
        var editorPlan: (Editor, CGRect, NSFont, String, String)?
        if let item, bounds.width > 1 {
            switch item {
            case let .row(snapshot):
                switch snapshot.row.node {
                case let .session(session):
                    buildSession(snapshot, session, ring: &ring, label: &accessibility, editor: &editorPlan)
                case let .folder(folder, _):
                    buildFolder(snapshot, folder, label: &accessibility, editor: &editorPlan)
                case let .change(file, _):
                    buildChange(snapshot, file, label: &accessibility)
                case let .subagent(task, _):
                    buildSubagent(snapshot, task, label: &accessibility)
                case .external:
                    break
                }
            case let .creation(tab): buildCreation(tab, label: &accessibility)
            case let .task(row): buildTask(row, label: &accessibility)
            case .footer:
                if extras.tailTargeted {
                    fill(CGRect(x: SidebarNativeMetrics.inset, y: 0, width: width - SidebarNativeMetrics.inset * 2, height: rowHeight),
                         radius: 8, SidebarInk.dropTarget)
                }
            }
        }
        syncRing(ring)
        syncSignal()
        syncEditor(editorPlan)
        removeAllToolTips()
        toolTip = nil
        for tip in tips where !tip.text.isEmpty {
            if tip.rect == bounds { toolTip = tip.text } else { addToolTip(tip.rect, owner: self, userData: nil) }
        }
        setAccessibilityLabel(accessibility.isEmpty ? nil : accessibility)
        needsDisplay = true
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        tips.last { $0.rect.contains(point) && $0.rect != bounds }?.text ?? ""
    }

    // MARK: Shared row chrome

    private var width: CGFloat { bounds.width }
    private var rowHeight: CGFloat { bounds.height }

    ///
    private func disclosure(open: Bool, in rect: CGRect, lit: Bool, hit: Hit? = nil, tip: String? = nil) {
        disclosureRect = rect
        let hot = hovering && (hoverPoint.map { rect.contains($0) } ?? false)
        if hot {
            let side = min(14, rect.width + 2)
            fill(CGRect(x: rect.midX - side / 2, y: rect.midY - 9, width: side, height: 18), radius: 5, SidebarInk.chip)
        }
        image(SidebarGlyphs.symbol(open ? "chevron.down" : "chevron.right", size: 6.5, weight: .semibold,
                                   color: hot || lit || hovering ? SidebarInk.text : SidebarInk.muted), centeredIn: rect)
        if let hit {
            regions.append(Region(rect: rect.union(CGRect(x: rect.maxX, y: 0, width: SidebarNativeMetrics.pad,
                                                          height: rect.height)), hit: hit))
        }
        if let tip { tips.append(Tip(rect: rect, text: tip)) }
    }

    static let guideColumn: CGFloat = SidebarNativeMetrics.lead + 8

    static let titleDisclosureWidth: CGFloat = 13

    static func titleDisclosureSlot(textEnd: CGFloat, y: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: textEnd + 1, y: y, width: titleDisclosureWidth - 1, height: height)
    }

    var disclosureSlotForProbe: CGRect? { disclosureRect }

    private func coreRect(depth: Int) -> CGRect {
        let x = SidebarNativeMetrics.inset + CGFloat(depth) * SidebarNativeMetrics.indent
        return CGRect(x: x, y: 0, width: max(0, width - SidebarNativeMetrics.inset - x), height: rowHeight)
    }

    /// A row's own fill. The selection (design spec v2.5, "quiet workbench")
    /// is a flat brand-blue wash with a 2-point brand-blue rail on its leading
    /// edge, like a terminal caret; no raised pill, no shadow.
    private func rowFill(_ row: CGRect, _ color: NSColor) {
        let rect = row.insetBy(dx: 0, dy: 1)
        fill(rect, radius: 7, color)
        guard color === SidebarInk.surfaceSelected else { return }
        selectionRail(row, knockout: false)
    }

    static func selectionRailRect(_ row: CGRect) -> CGRect {
        let rect = row.insetBy(dx: 0, dy: 1)
        return CGRect(x: rect.minX + 3, y: rect.minY + 8, width: 2, height: max(0, rect.height - 16))
    }

    private func selectionRail(_ row: CGRect, knockout: Bool) {
        let rail = Self.selectionRailRect(row)
        drawing.append { ctx in
            if knockout {
                ctx.setFillColor(SidebarInk.surfaceSelected.cgColor)
                ctx.fill(rail.insetBy(dx: -1.5, dy: 0))
            }
            ctx.setFillColor(SidebarInk.selectionRail.cgColor)
            ctx.addPath(CGPath(roundedRect: rail, cornerWidth: 1, cornerHeight: 1, transform: nil))
            ctx.fillPath()
        }
    }

    private func guides(_ guides: [Tree.SessionGuide], core: CGRect, railed: Bool) {
        self.guides(guides, branchEnd: Self.guideBranchEnd(core: core))
        if railed, guides.contains(where: { $0.connection == .branch || $0.connection == .last }) {
            selectionRail(core, knockout: true)
        }
    }

    private func fill(_ rect: CGRect, radius: CGFloat, _ color: NSColor) {
        drawing.append { ctx in
            ctx.setFillColor(color.cgColor)
            if radius > 0 {
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            } else {
                ctx.fill(rect)
            }
        }
    }

    private func text(_ string: NSAttributedString, x: CGFloat, midY: CGFloat, width: CGFloat) {
        drawing.append { _ in SidebarText.draw(string, x: x, midY: midY, width: width) }
    }

    private func image(_ image: NSImage?, centeredIn rect: CGRect) {
        guard let image else { return }
        drawing.append { _ in SidebarGlyphs.draw(image, centeredIn: rect) }
    }

    private func insertion(_ core: CGRect) {
        guard let slot = extras.dropSlot, slot != .into else { return }
        let y = slot == .after ? core.maxY - SidebarNativeMetrics.insertion : core.minY
        fill(CGRect(x: core.minX, y: y, width: core.width, height: SidebarNativeMetrics.insertion),
             radius: SidebarNativeMetrics.insertion / 2, SidebarInk.accent)
    }

    static func drawnGuides(_ row: Tree.Row) -> [Tree.SessionGuide] {
        let outdent = row.outdent
        guard outdent != 0 else { return row.sessionGuides }
        return row.sessionGuides.map { Tree.SessionGuide(depth: $0.depth - outdent, connection: $0.connection) }
    }

    static func guideX(depth: Int) -> CGFloat {
        SidebarNativeMetrics.inset + CGFloat(depth) * SidebarNativeMetrics.indent + guideColumn
    }

    static let iconGap: CGFloat = 5

    ///
    static func guideBranchEnd(core: CGRect) -> CGFloat {
        core.minX + SidebarNativeMetrics.lead - iconGap
    }

    private func guides(_ guides: [Tree.SessionGuide], branchEnd end: CGFloat) {
        guard !guides.isEmpty else { return }
        let height = rowHeight
        drawing.append { ctx in
            let path = CGMutablePath()
            let mid = SidebarRowMetrics.height / 2
            let radius: CGFloat = 3
            for guide in guides {
                let x = Self.guideX(depth: guide.depth)
                switch guide.connection {
                case .start:
                    path.move(to: CGPoint(x: x, y: mid + 10))
                    path.addLine(to: CGPoint(x: x, y: height + 0.5))
                case .through:
                    path.move(to: CGPoint(x: x, y: -0.5))
                    path.addLine(to: CGPoint(x: x, y: height + 0.5))
                case .branch:
                    path.move(to: CGPoint(x: x, y: -0.5))
                    path.addLine(to: CGPoint(x: x, y: height + 0.5))
                    path.move(to: CGPoint(x: x, y: mid))
                    path.addLine(to: CGPoint(x: end, y: mid))
                case .last:
                    path.move(to: CGPoint(x: x, y: -0.5))
                    path.addLine(to: CGPoint(x: x, y: mid - radius))
                    path.addQuadCurve(to: CGPoint(x: x + radius, y: mid), control: CGPoint(x: x, y: mid))
                    path.addLine(to: CGPoint(x: end, y: mid))
                }
            }
            ctx.setStrokeColor(SidebarInk.guide.cgColor)
            ctx.setLineWidth(1)
            ctx.setLineCap(.round)
            ctx.addPath(path)
            ctx.strokePath()
        }
    }

    private func trailingChip(_ symbolName: String, size: CGFloat, weight: NSFont.Weight, slot: CGRect, hit: Hit, tip: String) {
        let plate = CGRect(x: slot.minX, y: slot.midY - 11, width: 22, height: 22)
        fill(plate, radius: 6, SidebarInk.chip)
        image(SidebarGlyphs.symbol(symbolName, size: size, weight: weight, color: SidebarInk.muted), centeredIn: plate)
        regions.append(Region(rect: slot, hit: hit))
        tips.append(Tip(rect: slot, text: tip))
    }

    private struct ChangeBadge {
        enum Part {
            case text(NSAttributedString)
            case image(NSImage?)
        }
        let width: CGFloat
        let draw: (CGRect) -> Void
        let help: String
    }

    ///
    private func changeBadge(total: Int, pending: Int, expanded: Bool, incomplete: Bool = false,
                             unmanaged: Int = 0, detail: String? = nil) -> ChangeBadge? {
        guard total > 0 || incomplete else { return nil }
        let lit = expanded || hovering
        let ink = lit ? SidebarInk.text : SidebarInk.muted
        let help = ChangeDisclosureBadge.help(total: total, pending: pending, unmanaged: unmanaged,
                                              expanded: expanded, detail: detail)
        let mid = SidebarNativeMetrics.row / 2
        let parts: [(content: ChangeBadge.Part, width: CGFloat)]
        if pending > 0 {
            let count = SidebarText.make("\(pending)", font: MetricTypography.font(size: 10, weight: .medium), color: ink)
            parts = [(.text(count), SidebarText.width(count))]
        } else if total > 0 {
            let check = SidebarGlyphs.symbol("checkmark", size: MacIcon.micro, weight: .semibold, color: ink)
            parts = [(.image(check), ceil(check?.size.width ?? 10))]
        } else {
            let tilde = SidebarText.make("~", font: SidebarText.font(MacType.footnote, .medium), color: ink)
            parts = [(.text(tilde), SidebarText.width(tilde))]
        }
        let chevron = SidebarGlyphs.symbol(expanded ? "chevron.down" : "chevron.right", size: 6, weight: .semibold, color: ink)
        let all = parts + [(.image(chevron), 6)]
        let gap: CGFloat = 3, pad: CGFloat = 3
        let width = pad * 2 + all.map(\.width).reduce(0, +) + gap * CGFloat(all.count - 1)
        return ChangeBadge(width: width, draw: { [weak self] rect in
            guard let self else { return }
            let hot = self.hovering && (self.hoverPoint.map { rect.contains($0) } ?? false)
            let height = SidebarRowMetrics.badgeHeight
            self.fill(CGRect(x: rect.minX, y: mid - height / 2, width: rect.width, height: height), radius: 5,
                      hot || expanded ? SidebarInk.markPlateHot : SidebarInk.markPlate)
            var x = rect.minX + pad
            for part in all {
                switch part.content {
                case let .text(text): self.text(text, x: x, midY: mid, width: part.width + 1)
                case let .image(image):
                    self.image(image, centeredIn: CGRect(x: x, y: 0, width: part.width, height: SidebarNativeMetrics.row))
                }
                x += part.width + gap
            }
        }, help: help)
    }

    // MARK: Session

    private func background(selected: Bool, pinned: Bool) -> NSColor? {
        if extras.dropSlot == .into { return SidebarInk.dropInto }
        if selected { return SidebarInk.surfaceSelected }
        if pinned { return SidebarInk.pinned }
        if hovering { return SidebarInk.surfaceHover }
        return nil
    }

    private func backdrop(selected: Bool, pinned: Bool) -> NSColor {
        if selected { return SidebarInk.surfaceSelected }
        if pinned { return SidebarInk.pinned }
        if hovering { return SidebarInk.surfaceHover }
        return SidebarInk.noFill
    }

    private func buildSession(_ snapshot: SidebarRowSnapshot, _ session: Session,
                              ring: inout (center: CGPoint, color: NSColor)?, label: inout String,
                              editor: inout (Editor, CGRect, NSFont, String, String)?) {
        let bits = snapshot.session ?? .empty
        let core = coreRect(depth: snapshot.row.indent)
        if let bg = background(selected: snapshot.selected, pinned: snapshot.inRightColumn) { rowFill(core, bg) }
        insertion(core)
        guides(Self.drawnGuides(snapshot.row), core: core,
               railed: background(selected: snapshot.selected, pinned: snapshot.inRightColumn) === SidebarInk.surfaceSelected)

        let parts = Self.cardParts(session, snapshot: snapshot)
        let archived = parts.archived
        let displayed = parts.displayed
        let terminalProgress = parts.terminalProgress
        let description = parts.description
        label = displayed

        let mid = SidebarNativeMetrics.row / 2
        let left = core.minX + SidebarNativeMetrics.lead
        let right = core.maxX - SidebarNativeMetrics.pad

        let iconRect = CGRect(x: left, y: mid - 8, width: 16, height: 16)
        let kind = SidebarGlyphs.Kind(session)
        if kind == .agent {
            let backdrop = backdrop(selected: snapshot.selected, pinned: snapshot.inRightColumn)
            drawing.append { ctx in
                SidebarGlyphs.drawSessionIcon(session, favicon: nil, in: iconRect, backdrop: backdrop, context: ctx)
            }
        } else if kind == .web, let favicon = extras.favicon {
            drawing.append { ctx in SidebarGlyphs.drawFavicon(favicon, in: iconRect, context: ctx) }
        } else {
            drawing.append { ctx in SidebarGlyphs.drawKind(kind, in: iconRect, color: SidebarInk.muted, context: ctx) }
        }
        if Self.iconHelp {
            var tip = description
            if case let .agent(agent, inApp) = MenuIcon.session(program: session.brandProgram, kind: session.kind),
               let glyph = AgentGlyph.glyph(for: agent) {
                let name = inApp ? glyph.name : glyph.name + " · TUI"
                tip = [name, bits.runtimeMetadata?.model, description].compactMap { $0 }
                    .filter { !$0.isEmpty }.joined(separator: " · ")
            }
            tips.append(Tip(rect: iconRect.insetBy(dx: -2, dy: -4), text: tip))
        }

        // Right block: [change badge] 8 [feedback 20] 4 [trailing 22].
        var x = right
        let trailing = CGRect(x: x - SidebarNativeMetrics.trailing, y: 0, width: SidebarNativeMetrics.trailing,
                              height: SidebarNativeMetrics.row)
        x = trailing.minX - 4
        let feedbackRect = CGRect(x: x - 20, y: mid - 10, width: 20, height: 20)
        if !extras.feedback.isEmpty {
            x = feedbackRect.minX
            let plate = backdrop(selected: snapshot.selected, pinned: snapshot.inRightColumn)
            drawing.append { ctx in
                ctx.saveGState()
                ctx.addEllipse(in: feedbackRect)
                ctx.clip()
                SidebarGlyphs.knockout([feedbackRect], backdrop: plate, context: ctx)
                ctx.restoreGState()
            }
            image(SidebarGlyphs.symbol("exclamationmark.circle", size: MacType.list, color: SidebarInk.stateWaiting), centeredIn: feedbackRect)
            regions.append(Region(rect: feedbackRect, hit: .feedback))
            tips.append(Tip(rect: feedbackRect, text: extras.feedback.first?.title ?? ""))
        }
        if let badge = changeBadge(total: snapshot.changeCount, pending: snapshot.pendingCount, expanded: snapshot.expanded,
                                   unmanaged: snapshot.unmanagedCount) {
            x -= 8
            let rect = CGRect(x: x - badge.width, y: 0, width: badge.width, height: SidebarNativeMetrics.row)
            changeBadgeRect = rect
            badge.draw(rect)
            regions.append(Region(rect: rect, hit: .changes))
            tips.append(Tip(rect: rect, text: badge.help))
            x = rect.minX
        }
        // Title group.
        let effectiveState: SessionState = bits.restarting ? .busy(what: "Reopening") : session.state
        let bold = effectiveState.wantsAttention
        let ink: NSColor = {
            if archived || bits.interrupted { return SidebarInk.muted }
            if effectiveState.wantsAttention { return SidebarInk.text }
            if case .exited(0) = effectiveState { return SidebarInk.muted }
            if bits.suspended || bits.status == .done || bits.priority == .low { return SidebarInk.muted }
            return SidebarInk.text
        }()
        let titleFont = SidebarText.font(MacType.list, bold ? .semibold : .regular)
        let title = SidebarText.make(displayed, font: titleFont, color: ink,
                                     strike: bits.status == .done ? SidebarInk.faint : nil)
        let titleX = iconRect.maxX + 8
        let renaming = renamingAllowed(bits.renaming)
        let docWidth: CGFloat = snapshot.documentCount > 0 && !renaming ? Self.titleDisclosureWidth : 0
        let showsPriority = bits.priority == .high
        let showsStatus = bits.status != nil
        let shownTags = bits.tags
        var fixed: CGFloat = 0
        var present = 0
        if showsPriority { fixed += 12; present += 1 }
        if showsStatus { fixed += 13; present += 1 }
        let tagLayout = shownTags.isEmpty ? nil : SidebarGlyphs.tags(shownTags, colors: bits.tagColors)
        if tagLayout != nil { present += 1 }
        let spacing = CGFloat(max(0, present - 1)) * 4
        let natural = SidebarText.width(title) + docWidth
        let titleMinimum = min(natural, 48)
        let metadataEnd = x - MacSpace.x8
        let tagNatural = tagLayout?.width ?? 0
        let markGap = present == 0 ? 0 : MacSpace.x8
        let marksWidth = fixed + spacing + tagNatural + markGap
        let machine = drawMachineName(renaming ? nil : bits.runtimeMetadata?.machineLabel, from: titleX, to: metadataEnd,
                                      titleWidth: natural, titleFont: titleFont, marksWidth: marksWidth, midY: mid)
        let titleMid = machine.titleMid
        let titleBand = titleMid * 2
        let limit = x - MacSpace.x20
        let total = max(0, min(limit - MacSpace.x8, metadataEnd - machine.inlineWidth - markGap) - titleX)
        let titleWidth = min(natural, max(titleMinimum, total - fixed - spacing - tagNatural))
        let flexible = max(0, total - titleWidth - fixed - spacing)
        let fittedTags = shownTags.isEmpty ? nil : SidebarGlyphs.fittingTags(shownTags, colors: bits.tagColors, width: flexible)
        let tagWidth = fittedTags?.width ?? 0
        if renaming {
            editor = (.rename(session.id), CGRect(x: titleX, y: mid - 9, width: max(40, limit - titleX), height: 18),
                      SidebarText.font(MacType.list), displayed, "")
        } else {
            text(title, x: titleX, midY: titleMid, width: titleWidth - docWidth)
        }
        if docWidth > 0 {
            let slot = Self.titleDisclosureSlot(textEnd: titleX + titleWidth - docWidth, y: 0, height: titleBand)
            disclosure(open: snapshot.documentsExpanded, in: slot,
                       lit: snapshot.selected, hit: .documents,
                       tip: snapshot.documentsExpanded
                           ? L10n.tr("Collapse %lld subsessions or files", snapshot.documentCount) : L10n.tr("Expand %lld subsessions or files", snapshot.documentCount))
        }
        let extrasStart = titleX + titleWidth + machine.inlineWidth
        var gx = extrasStart + MacSpace.x8
        if showsPriority {
            let rect = CGRect(x: gx, y: titleMid - 6, width: 12, height: 12)
            drawing.append { ctx in SidebarGlyphs.drawHighPriority(in: rect, context: ctx) }
            gx = rect.maxX + 4
        }
        if showsStatus, let status = bits.status {
            let rect = CGRect(x: gx, y: titleMid - 7, width: 13, height: 14)
            drawing.append { ctx in SidebarGlyphs.drawStatus(status, in: CGRect(x: rect.minX, y: titleMid - 6.5, width: 13, height: 13), context: ctx) }
            let hitRect = rect.insetBy(dx: -2, dy: -4).intersection(CGRect(x: 0, y: 0, width: width, height: titleBand))
            regions.append(Region(rect: hitRect, hit: .status))
            tips.append(Tip(rect: rect, text: Self.statusHelp(status)))
            gx = rect.maxX + 4
        }
        if let fittedTags, tagWidth > 0 {
            let tx = gx
            drawing.append { ctx in SidebarGlyphs.drawTags(fittedTags, x: tx, midY: titleMid, maxWidth: tagWidth, context: ctx) }
            tips.append(Tip(rect: CGRect(x: gx, y: 0, width: tagWidth, height: titleBand), text: fittedTags.help))
            gx += tagWidth + 4
        }
        if !renaming, let linked = bits.linkedTask, let taskTag = linked.inlineLabel {
            let tagColor: NSColor = switch linked.status {
            case .inReview: SidebarInk.statePassed
            case .needsAttention: SidebarInk.stateWaiting
            case .running: SidebarInk.stateBusy
            default: SidebarInk.faint
            }
            let small = SidebarText.font(MacType.caption, .medium)
            let tagStr = SidebarText.make(taskTag, font: small, color: tagColor)
            let drewGlyphs = gx > extrasStart + MacSpace.x8
            let sx = drewGlyphs ? gx + DesignTokens.Space.tight : extrasStart + DesignTokens.Space.small
            let tagW = SidebarText.width(tagStr)
            if sx + tagW <= metadataEnd {
                let baseline = titleMid - SidebarText.lineHeight(titleFont) / 2 + titleFont.ascender
                let midY = baseline - small.ascender + SidebarText.lineHeight(small) / 2
                text(tagStr, x: sx, midY: midY, width: tagW + 1)
            }
        }

        // Trailing control (`trailingControl`).
        let dotCenter = CGPoint(x: trailing.midX, y: mid)
        if archived {
            image(SidebarGlyphs.symbol("archivebox.fill", size: MacType.footnote, color: SidebarInk.muted), centeredIn: trailing)
        } else if closeArmed, !bits.renaming {
            trailingChip(session.isAgentSession ? "archivebox" : "xmark", size: 11, weight: .medium, slot: trailing,
                         hit: .close, tip: session.isAgentSession ? "Archive Session" : "End Session")
        } else {
            stateBadge(session, bits: bits, center: dotCenter, slot: trailing, ring: &ring)
        }

        // OSC 9;4 progress (`SidebarProgressBar`): a 2 pt line under the main
        // line, title-aligned, clear of the trailing slot, no height of its own.
        if let terminalProgress {
            let x0 = left + 16 + 8
            let x1 = right - SidebarNativeMetrics.trailing - 4
            let thickness: CGFloat = 2
            let y = SidebarNativeMetrics.row - thickness - (titleMid < mid ? 0 : 3)
            if x1 - x0 > 8 {
                let tint = SidebarInk.flagship(terminalProgress.tone)
                let fraction = terminalProgress.fraction
                drawing.append { ctx in
                    ctx.saveGState()
                    if let fraction {
                        let track = CGRect(x: x0, y: y, width: x1 - x0, height: thickness)
                        ctx.setFillColor(tint.withAlphaComponent(0.22).cgColor)
                        ctx.addPath(CGPath(roundedRect: track, cornerWidth: 1, cornerHeight: 1, transform: nil))
                        ctx.fillPath()
                        let filled = CGRect(x: x0, y: y, width: max(thickness, (x1 - x0) * fraction), height: thickness)
                        ctx.setFillColor(tint.cgColor)
                        ctx.addPath(CGPath(roundedRect: filled, cornerWidth: 1, cornerHeight: 1, transform: nil))
                        ctx.fillPath()
                    } else {
                        ctx.setStrokeColor(tint.cgColor)
                        ctx.setLineWidth(thickness)
                        ctx.setLineCap(.round)
                        ctx.setLineDash(phase: 0, lengths: [3, 3])
                        ctx.move(to: CGPoint(x: x0, y: y + thickness / 2))
                        ctx.addLine(to: CGPoint(x: x1, y: y + thickness / 2))
                        ctx.strokePath()
                    }
                    ctx.restoreGState()
                }
            }
        }

        // Second line: only the note (the machine name sits after the title).
        let lineY = SidebarNativeMetrics.row
        let detailX = left + 24
        if bits.noting || !(bits.note?.text ?? "").isEmpty {
            let noteMid = lineY + SidebarNativeMetrics.note / 2
            if bits.noting {
                editor = (.note(session.id), CGRect(x: detailX, y: noteMid - 7, width: max(40, right - detailX), height: 14),
                          SidebarText.font(MacType.footnote), bits.note?.text ?? "", "What's Next…")
            } else {
                let note = SidebarText.make(bits.note?.text ?? "", font: SidebarText.font(MacType.footnote), color: SidebarInk.muted)
                text(note, x: detailX, midY: noteMid, width: right - detailX)
                tips.append(Tip(rect: CGRect(x: detailX, y: lineY, width: right - detailX, height: SidebarNativeMetrics.note),
                                text: Self.noteTooltip(bits.note)))
            }
        }
        setAccessibilityHelp(description)
    }

    private func drawMachineName(_ name: String?, from left: CGFloat, to right: CGFloat, titleWidth: CGFloat,
                                 titleFont: NSFont, marksWidth: CGFloat, midY: CGFloat) -> (inlineWidth: CGFloat, titleMid: CGFloat) {
        let available = right - left
        guard let name, available > MacSpace.x8 else { return (0, midY) }
        let font = SidebarText.font(MacType.caption)
        let label = SidebarText.make(name, font: font, color: SidebarInk.muted, mode: .byTruncatingMiddle)
        let width = min(SidebarText.width(label) + 1, available)
        let inlineWidth = MacSpace.x8 + width
        let inline = titleWidth + inlineWidth + marksWidth <= available
        let height = SidebarNativeMetrics.metadata
        let bottom = SidebarNativeMetrics.row - MacSpace.x2
        let titleMid = inline ? midY : (bottom - height) / 2
        let baseline = titleMid - SidebarText.lineHeight(titleFont) / 2 + titleFont.ascender
        let labelMid = inline ? baseline - font.ascender + SidebarText.lineHeight(font) / 2 : bottom - height / 2
        let start = inline ? left + titleWidth + MacSpace.x8 : left
        text(label, x: start, midY: labelMid, width: width)
        let tipY = inline ? 0 : titleMid * 2
        tips.append(Tip(rect: CGRect(x: start, y: tipY, width: width, height: SidebarNativeMetrics.row - tipY),
                        text: L10n.tr("Execution machine: %@%@", name, "")))
        return (inline ? inlineWidth : 0, titleMid)
    }

    private func renamingAllowed(_ renaming: Bool) -> Bool { renaming }

    private static func statusTitle(_ status: SidebarLayout.Status) -> String {
        status == .waiting ? "Waiting" : status.label
    }

    private static func statusHelp(_ status: SidebarLayout.Status) -> String {
        L10n.tr("%@ — click to mark as “%@”", statusTitle(status), statusTitle(status.next))
    }

    private func stateBadge(_ session: Session, bits: SidebarRowSnapshot.SessionBits, center: CGPoint, slot: CGRect,
                            ring: inout (center: CGPoint, color: NSColor)?) {
        if bits.interrupted {
            image(SidebarGlyphs.symbol(DesignTokens.State.paused.symbol, size: MacType.caption, weight: .medium, color: SidebarInk.stateIdle), centeredIn: slot)
            signalPlan = (session.id, .interrupted, center, SidebarInk.stateIdle)
            return
        }
        let effectiveState: SessionState = bits.restarting ? .busy(what: "Reopening") : session.state
        let busy: Bool = { if case .busy = effectiveState { true } else { false } }()
        let scheduled: Bool = { if case .scheduled = effectiveState { true } else { false } }()
        let showsDot: Bool = switch session.kind {
        case .terminal: true
        case .agentStream: true
        case .web: busy
        case .file, .page: false
        }
        let color = SidebarInk.session(effectiveState)
        let attention = bits.restarting ? false : bits.wantsAttention
        signalPlan = (session.id, StatusSignalView.phase(effectiveState, wantsAttention: attention, interrupted: false,
                                                          showsDot: showsDot), center, color)
        guard showsDot else { return }
        let waiting: Bool = { if case .waiting = effectiveState { true } else { false } }()
        let failed: Bool = { if case let .exited(code) = effectiveState { code != 0 } else { false } }()
        if busy { ring = (center, color); return }
        guard scheduled || waiting || attention || failed else { return }
        let halo = !scheduled && attention && !bits.interrupted
        drawing.append { ctx in SidebarGlyphs.drawDot(color: color, at: center, ring: scheduled, halo: halo, context: ctx) }
    }

    static func stateDescription(_ session: Session, bits: SidebarRowSnapshot.SessionBits, machineLabel: String?) -> String {
        let machine = machineLabel.map { L10n.tr("On %@ · ", $0) } ?? ""
        func shortenHome(_ path: String) -> String {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
        }
        if session.isShellSession, case let .terminal(_, cwd, _, _) = session.kind {
            return machine + [bits.interrupted ? "Interrupted (origin machine offline)" : bits.restarting ? "Reopening" : session.shellStatusLabel ?? "Waiting for Input", shortenHome(cwd)].joined(separator: " · ")
        }
        let current: String = {
            if bits.interrupted { return "Interrupted (origin machine offline)" }
            if bits.restarting { return "Reopening" }
            switch session.state {
            case let .waiting(why): return why.map { L10n.tr("Waiting for you: %@", SessionState.displayReason($0)) } ?? "Waiting on You"
            case let .scheduled(nextAt, interval):
                var parts = ["Waiting for Scheduled Wake"]
                if let interval {
                    let minutes = max(1, Int((interval / 60).rounded()))
                    parts.append(interval >= 60 ? L10n.tr("Every %lld min", minutes) : L10n.tr("Every %lld sec", Int(interval)))
                }
                if let nextAt { parts.append(L10n.tr("Next: %@", nextAt.formatted(date: .omitted, time: .shortened))) }
                parts.append("Can Be Ignored")
                return parts.joined(separator: " · ")
            case let .busy(what): return what.map(SessionState.displayReason) ?? L10n.tr("Running")
            case let .exited(code): return code == 0 ? "Finished" : L10n.tr("Exited (%lld)", Int64(code))
            case .idle:
                switch session.kind {
                case let .terminal(_, cwd, _, _): return shortenHome(cwd)
                case let .agentStream(_, cwd, _, _): return shortenHome(cwd)
                case let .web(url, _, _): return bits.webProfileName.map { "\($0) · \(url)" } ?? url
                case let .file(path): return path
                case .page: return ""
                }
            }
        }()
        if session.hostIsStale() {
            return L10n.tr("%@Running on an older Core (%@). Close and reopen the session to update. · %@", machine, session.hostBuild ?? L10n.tr("Unknown version"), current)
        }
        if bits.needsNewerCore {
            return L10n.tr("%@Changes unavailable. Update Core on that machine with texo remote install. · %@", machine, current)
        }
        if bits.needsHooks {
            return L10n.tr("%@No changes reported. Click Install or Trust at the bottom of the sidebar, then restart the agent. · %@", machine, current)
        }
        return machine + current
    }

    private static func noteTooltip(_ note: SidebarLayout.Note?) -> String {
        guard let note else { return "" }
        guard let at = note.at else { return note.text }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = L10n.locale
        let when = formatter.localizedString(for: Date(timeIntervalSince1970: at), relativeTo: Date())
        return L10n.tr("%@\n\nWritten %@", note.text, when)
    }

    // MARK: Folder

    private func buildFolder(_ snapshot: SidebarRowSnapshot, _ folder: SidebarLayout.Folder, label: inout String,
                             editor: inout (Editor, CGRect, NSFont, String, String)?) {
        let bits = snapshot.folder ?? .empty
        let core = coreRect(depth: snapshot.row.indent)
        let header = CGRect(x: core.minX, y: SidebarNativeMetrics.folderGap, width: core.width,
                            height: SidebarNativeMetrics.folderHeader)
        if let bg = background(selected: snapshot.selected, pinned: false) { fill(header, radius: 8, bg) }
        insertion(core)
        label = folder.name
        let mid = header.midY
        let right = header.maxX - 8
        let open = !folder.collapsed
        let nameX = header.minX + SidebarNativeMetrics.lead
        var limit = right
        if hovering {
            let slot = CGRect(x: header.maxX - 4 - SidebarNativeMetrics.trailing, y: header.minY,
                              width: SidebarNativeMetrics.trailing, height: header.height)
            trailingChip("plus", size: 10, weight: .semibold, slot: slot, hit: .plus, tip: "New Here…")
            limit = slot.minX - 6
        } else {
            var parts: [String] = []
            if !bits.directories.subtitle.isEmpty { parts.append(bits.directories.subtitle) }
            if bits.count > 0 { parts.append("\(bits.count)") }
            if !parts.isEmpty {
                let count = SidebarText.make(parts.joined(separator: " · "), font: SidebarText.font(MacType.caption), color: SidebarInk.faint)
                let width = min(SidebarText.width(count), max(0, (right - nameX) * 0.5))
                text(count, x: right - width, midY: mid, width: width)
                limit = right - width - 8
            }
        }
        if bits.renaming {
            editor = (.folder(folder.id), CGRect(x: nameX, y: mid - 9, width: max(40, limit - nameX), height: 18),
                      SidebarText.font(MacType.secondary, .semibold), folder.name, "")
            return
        }
        if folder.collapsed, let summary = snapshot.row.attention.label {
            let failed = snapshot.row.attention.kind == .failed
            let ink = failed ? SidebarInk.stateFailed : SidebarInk.stateWaiting
            let state: DesignTokens.State = failed ? .blocked : .waiting
            let badge = SidebarText.make(summary, font: MetricTypography.font(size: 11, weight: .semibold), color: ink)
            let available = max(0, limit - nameX)
            let badgeWidth = min(available * 0.65, SidebarText.width(badge) + 18)
            let rect = CGRect(x: limit - badgeWidth, y: header.minY, width: badgeWidth, height: header.height)
            label += "，" + summary
            if badgeWidth > 18 {
                image(SidebarGlyphs.symbol(state.symbol, size: MacType.caption, color: ink),
                      centeredIn: CGRect(x: rect.minX, y: rect.minY, width: 14, height: rect.height))
                text(badge, x: rect.minX + 17, midY: mid, width: badgeWidth - 17)
                regions.append(Region(rect: rect, hit: .expandAttention))
                tips.append(Tip(rect: rect, text: summary + L10n.tr(", expand group")))
                limit = rect.minX - 4
            }
        }
        let faded = bits.status == .done || bits.priority == .low
        let name = SidebarText.make(folder.name, font: SidebarText.font(MacType.secondary, .semibold),
                                    color: faded ? SidebarInk.faint : SidebarInk.muted,
                                    strike: bits.status == .done ? SidebarInk.faint : nil)
        var fixed: CGFloat = Self.titleDisclosureWidth
        if bits.priority == .high { fixed += 12 + 6 }
        if bits.status != nil { fixed += 13 + 6 }
        let tagMin = SidebarGlyphs.tags(bits.tags, colors: bits.tagColors, limit: 0).map { $0.width + 6 } ?? 0
        let available = max(0, limit - nameX - fixed)
        let nameWidth = min(SidebarText.width(name), max(0, available - tagMin))
        text(name, x: nameX, midY: mid, width: nameWidth)
        let arrow = Self.titleDisclosureSlot(textEnd: nameX + nameWidth, y: header.minY, height: header.height)
        disclosure(open: open, in: arrow, lit: snapshot.selected)
        var x = arrow.maxX
        let room = available - nameWidth
        if bits.priority == .high {
            let rect = CGRect(x: x + 6, y: mid - 6, width: 12, height: 12)
            drawing.append { ctx in SidebarGlyphs.drawHighPriority(in: rect, context: ctx) }
            x = rect.maxX
        }
        if let status = bits.status {
            let rect = CGRect(x: x + 6, y: mid - 7, width: 13, height: 14)
            drawing.append { ctx in SidebarGlyphs.drawStatus(status, in: CGRect(x: rect.minX, y: mid - 6.5, width: 13, height: 13), context: ctx) }
            regions.append(Region(rect: rect.insetBy(dx: -2, dy: -4), hit: .status))
            tips.append(Tip(rect: rect, text: Self.statusHelp(status)))
            x = rect.maxX
        }
        if let fitted = SidebarGlyphs.fittingTags(bits.tags, colors: bits.tagColors, width: room - 6) {
            let tx = x + 6
            drawing.append { ctx in SidebarGlyphs.drawTags(fitted, x: tx, midY: mid, maxWidth: fitted.width, context: ctx) }
            tips.append(Tip(rect: CGRect(x: tx, y: header.minY, width: fitted.width, height: header.height), text: fitted.help))
        }
        if !bits.directories.tooltip.isEmpty { tips.insert(Tip(rect: bounds, text: bits.directories.tooltip), at: 0) }
    }

    // MARK: Change / subagent

    private static func changeColor(_ status: FileChange.Status) -> NSColor {
        switch status {
        case .modified: SidebarInk.stateWaiting
        case .added: SidebarInk.statePassed
        case .deleted: SidebarInk.stateFailed
        case .renamed: SidebarInk.accent
        case .untracked, .committed, .clean, .unmanaged: SidebarInk.muted
        }
    }

    /// One `ChangeRow` line inside `rect` (row height 31); returns nothing, appends drawing.
    private func changeLine(_ file: FileChange, in rect: CGRect) {
        let mid = rect.midY
        let left = rect.minX + SidebarNativeMetrics.lead
        var right = rect.maxX - SidebarNativeMetrics.pad
        let symbol = SidebarText.make(file.status.symbol, font: SidebarText.font(MacType.footnote, .bold, mono: true),
                                      color: Self.changeColor(file.status), alignment: .center)
        text(symbol, x: left, midY: mid, width: 12)
        if let added = file.added, let removed = file.removed {
            let minus = SidebarText.make("−\(removed)", font: SidebarText.font(MacType.footnote, mono: true), color: SidebarInk.removed)
            let plus = SidebarText.make("+\(added)", font: SidebarText.font(MacType.footnote, mono: true), color: SidebarInk.added)
            let mw = SidebarText.width(minus), pw = SidebarText.width(plus)
            text(minus, x: right - mw, midY: mid, width: mw + 1)
            text(plus, x: right - mw - 8 - pw, midY: mid, width: pw + 1)
            right -= mw + 8 + pw + 8 + 4
        } else {
            right -= 4
        }
        let directory = (file.path as NSString).deletingLastPathComponent
        let name = (file.path as NSString).lastPathComponent
        let path = NSMutableAttributedString()
        let font = SidebarText.font(MacType.caption)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingHead
        if !directory.isEmpty {
            path.append(NSAttributedString(string: directory + "/", attributes: [.font: font, .foregroundColor: SidebarInk.muted]))
        }
        path.append(NSAttributedString(string: name, attributes: [.font: font, .foregroundColor: SidebarInk.text]))
        path.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: path.length))
        let px = left + 12 + 8
        text(path, x: px, midY: mid, width: max(0, right - px))
    }

    private func buildChange(_ snapshot: SidebarRowSnapshot, _ file: FileChange, label: inout String) {
        let core = coreRect(depth: snapshot.row.indent)
        if let bg = background(selected: snapshot.showsOpenedChange, pinned: false) { rowFill(core, bg) }
        guides(Self.drawnGuides(snapshot.row), branchEnd: core.minX)
        changeLine(file, in: CGRect(x: core.minX, y: 0, width: core.width, height: SidebarNativeMetrics.row))
        tips.append(Tip(rect: bounds, text: file.path))
        label = file.path
    }

    nonisolated static func subagentSubtitle(_ task: AgentBackgroundTask) -> String? {
        guard task.isLive || task.needsReply || task.isFailed else { return nil }
        let summary = task.activitySummary
        guard !summary.isEmpty, summary != "暂无动态" else { return nil }
        return summary
    }

    private func buildSubagent(_ snapshot: SidebarRowSnapshot, _ task: AgentBackgroundTask, label: inout String) {
        let core = coreRect(depth: snapshot.row.indent)
        if let bg = background(selected: snapshot.showsOpenedSubagent, pinned: false) { rowFill(core, bg) }
        guides(Self.drawnGuides(snapshot.row), core: core,
               railed: background(selected: snapshot.showsOpenedSubagent, pinned: false) === SidebarInk.surfaceSelected)
        let mid = SidebarNativeMetrics.row / 2
        let left = core.minX + SidebarNativeMetrics.lead
        let right = core.maxX - SidebarNativeMetrics.pad
        let color = SidebarInk.subagent(task)
        let iconName = task.displayState?.symbol ?? "arrow.triangle.branch"
        image(SidebarGlyphs.symbol(iconName, size: 11.5, weight: .medium, color: color),
              centeredIn: CGRect(x: left, y: mid - 8, width: 16, height: 16))
        // Trailing indicator, right-aligned.
        var x = right
        let small = SidebarText.font(MacType.footnote)
        func labelled(_ text: String, ink: NSColor, dot: NSColor) {
            let dotCenter = CGPoint(x: x - 3, y: mid)
            drawing.append { ctx in SidebarGlyphs.drawDot(color: dot, at: dotCenter, context: ctx) }
            let string = SidebarText.make(text, font: small, color: ink)
            let width = min(SidebarText.width(string), 90)
            self.text(string, x: x - 6 - 4 - width, midY: mid, width: width + 1)
            x -= 6 + 4 + width
        }
        if task.isFailed {
            let image = SidebarGlyphs.symbol(DesignTokens.State.blocked.symbol, size: MacType.secondary, color: color)
            let w = image?.size.width ?? 12
            self.image(image, centeredIn: CGRect(x: x - w, y: 0, width: w, height: SidebarNativeMetrics.row)); x -= w
        } else if task.needsReply || task.state == "waiting" {
            labelled(task.statusLabel, ink: SidebarInk.stateWaiting, dot: SidebarInk.stateWaiting)
        } else if task.state == "running" || task.state == "starting" {
            labelled(task.statusLabel, ink: SidebarInk.muted, dot: color)
        } else if task.state == "completed" {
            let image = SidebarGlyphs.symbol(DesignTokens.State.passed.symbol, size: MacType.caption, color: color)
            let w = image?.size.width ?? 11
            self.image(image, centeredIn: CGRect(x: x - w, y: 0, width: w, height: SidebarNativeMetrics.row)); x -= w
        } else if task.isInterrupted || task.state == "stopped" {
            let image = SidebarGlyphs.symbol(DesignTokens.State.paused.symbol, size: MacType.caption, color: SidebarInk.muted)
            let w = image?.size.width ?? 11
            self.image(image, centeredIn: CGRect(x: x - w, y: 0, width: w, height: SidebarNativeMetrics.row)); x -= w
        } else {
            let string = SidebarText.make(task.statusLabel, font: small, color: SidebarInk.muted)
            let width = min(SidebarText.width(string), 90)
            text(string, x: x - width, midY: mid, width: width + 1); x -= width
        }
        let titleColor: NSColor = {
            if task.isFailed || task.needsReply || task.state == "waiting" { return color }
            if task.state == "completed" || task.state == "stopped" || task.isInterrupted { return SidebarInk.muted }
            return SidebarInk.text
        }()
        let titleX = left + 16 + 8
        let title = SidebarText.make(task.displayTitle, font: SidebarText.font(MacType.secondary), color: titleColor)
        text(title, x: titleX, midY: mid, width: max(0, x - 12 - titleX))
        if let subtitle = Self.subagentSubtitle(task) {
            let line = SidebarText.make(subtitle, font: small, color: SidebarInk.muted)
            text(line, x: left + 24, midY: SidebarNativeMetrics.row + SidebarText.lineHeight(small) / 2, width: right - left - 24)
        }
        var lines = ["\(task.displayTitle)（\(task.statusLabel)）"]
        let summary = task.activitySummary
        if !summary.isEmpty, summary != "暂无动态" { lines.append(summary) }
        tips.append(Tip(rect: bounds, text: lines.joined(separator: "\n")))
        label = task.displayTitle
    }

    // MARK: Creation, new-session block

    private func buildTask(_ row: SidebarListSnapshot.TaskRow, label: inout String) {
        let task = row.task
        setAccessibilityIdentifier("sidebar-task-\(task.entityId)")
        let core = coreRect(depth: row.indent)
        if let bg = background(selected: row.selected, pinned: false) { rowFill(core, bg) }

        let mid = SidebarNativeMetrics.row / 2
        let left = core.minX + SidebarNativeMetrics.lead
        let right = core.maxX - SidebarNativeMetrics.pad
        let iconRect = CGRect(x: left, y: mid - 8, width: 16, height: 16)

        let (symbolName, symbolColor): (String, NSColor) = switch task.status {
        case .needsAttention: ("exclamationmark.circle.fill", SidebarInk.stateWaiting)
        case .inReview: ("checkmark.circle", SidebarInk.statePassed)
        case .running: ("circle.dotted", SidebarInk.stateBusy)
        default: ("circle.dashed", SidebarInk.muted)
        }
        image(SidebarGlyphs.symbol(symbolName, size: MacType.list, weight: .medium, color: symbolColor), centeredIn: iconRect)

        let trailing = CGRect(x: right - SidebarNativeMetrics.trailing, y: 0, width: SidebarNativeMetrics.trailing, height: SidebarNativeMetrics.row)
        let dotCenter = CGPoint(x: trailing.midX, y: mid)
        switch task.status {
        case .needsAttention:
            drawing.append { ctx in SidebarGlyphs.drawDot(color: SidebarInk.stateWaiting, at: dotCenter, halo: true, context: ctx) }
        case .inReview:
            drawing.append { ctx in SidebarGlyphs.drawDot(color: SidebarInk.statePassed, at: dotCenter, halo: false, context: ctx) }
        case .running:
            drawing.append { ctx in SidebarGlyphs.drawDot(color: SidebarInk.stateBusy, at: dotCenter, halo: false, context: ctx) }
        default:
            break
        }

        let bold = task.status == .needsAttention || task.status == .inReview
        let titleFont = SidebarText.font(MacType.list, bold ? .semibold : .regular)
        let titleColor = task.status == .queued ? SidebarInk.muted : SidebarInk.text
        let title = SidebarText.make(task.title, font: titleFont, color: titleColor)
        let subtitleText = ControlPlaneSidebarProjection.sidebarSubtitle(for: task)
        let subtitleColor: NSColor = switch task.status {
        case .needsAttention: SidebarInk.stateWaiting
        case .inReview: SidebarInk.statePassed
        case .running: SidebarInk.stateBusy
        default: SidebarInk.faint
        }
        let small = SidebarText.font(MacType.caption, task.status == .queued ? .regular : .medium)
        let subtitle = SidebarText.make(subtitleText, font: small, color: subtitleColor)

        let titleX = iconRect.maxX + 8
        let limit = trailing.minX - 6
        let subW = SidebarText.width(subtitle)
        let available = max(0, limit - titleX)
        let naturalTitleW = SidebarText.width(title)
        let titleW: CGFloat
        let drawSubtitle: Bool
        if available >= naturalTitleW + 6 + subW {
            titleW = naturalTitleW
            drawSubtitle = true
        } else if available >= 48 + 6 + subW {
            titleW = available - 6 - subW
            drawSubtitle = true
        } else {
            titleW = available
            drawSubtitle = false
        }
        text(title, x: titleX, midY: mid, width: titleW)
        if drawSubtitle {
            let baseline = mid - SidebarText.lineHeight(titleFont) / 2 + titleFont.ascender
            let midY = baseline - small.ascender + SidebarText.lineHeight(small) / 2
            text(subtitle, x: titleX + titleW + 6, midY: midY, width: subW + 1)
        }

        let tipParts = [
            "\(task.title)（\(task.status.label) · P\(task.priority)）",
            task.waitingReason.map { L10n.tr("Waiting: %@", $0) },
            task.dispatchError.map { L10n.tr("Error: %@", $0) },
            task.attentionReason.map { L10n.tr("Needs attention: %@", $0) },
            task.isolationMode.map { L10n.tr("Isolation: %@", $0) },
        ].compactMap { $0 }
        tips.append(Tip(rect: core, text: tipParts.joined(separator: "\n")))
        regions.append(Region(rect: core, hit: .row))
        label = "\(task.title)，\(subtitleText)"
    }

    private func buildCreation(_ tab: SidebarListSnapshot.Creation, label: inout String) {
        let frame = CGRect(x: SidebarNativeMetrics.inset, y: 0, width: width - SidebarNativeMetrics.inset * 2, height: rowHeight)
        if tab.selected { fill(frame, radius: 0, SidebarInk.pendingSelected) }
        let mid = rowHeight / 2
        let left = frame.minX + 10 + CGFloat(tab.indent) * SidebarNativeMetrics.indent
        let right = frame.maxX - 10
        let closeImage = SidebarGlyphs.symbol("xmark", size: MacType.footnote, color: NSColor.labelColor)
        let closeWidth = max(12, closeImage?.size.width ?? 10)
        let closeRect = CGRect(x: right - closeWidth, y: 0, width: closeWidth, height: rowHeight)
        image(closeImage, centeredIn: closeRect)
        regions.append(Region(rect: closeRect.insetBy(dx: -4, dy: 0), hit: .pendingClose))
        let dashed = SidebarGlyphs.symbol("square.dashed", size: MacType.list, color: NSColor.labelColor)
        let iconWidth = dashed?.size.width ?? 14
        image(dashed, centeredIn: CGRect(x: left, y: 0, width: iconWidth, height: rowHeight))
        let title = SidebarText.make(tab.title, font: SidebarText.font(MacType.list), color: NSColor.labelColor)
        let titleX = left + iconWidth + 8
        text(title, x: titleX, midY: mid, width: max(0, closeRect.minX - 8 - titleX))
        label = tab.title
    }

    private func stroke(_ rect: CGRect, radius: CGFloat, _ color: NSColor) {
        drawing.append { ctx in
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(1)
            ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.strokePath()
        }
    }

    // MARK: Busy ring / editor subviews

    private func syncRing(_ ring: (center: CGPoint, color: NSColor)?) {
        guard let ring else {
            busyRing?.removeFromSuperview()
            busyRing = nil
            return
        }
        let view = busyRing ?? BusyRingLayerView()
        if busyRing == nil { addSubview(view); busyRing = view }
        view.frame = CGRect(x: ring.center.x - 4, y: ring.center.y - 4, width: 8, height: 8)
        view.configure(color: ring.color, spinning: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func syncSignal() {
        guard let plan = signalPlan else {
            signal?.removeFromSuperview()
            signal = nil
            return
        }
        let view = signal ?? StatusSignalView(effectsOnly: true)
        if signal == nil { addSubview(view); signal = view }
        view.frame = CGRect(x: plan.center.x - 22, y: plan.center.y - 22, width: 44, height: 44)
        view.configure(identity: plan.identity, phase: plan.phase,
                       palette: .init(ink: plan.color, passed: SidebarInk.statePassed, onPassed: SidebarInk.sidebar))
    }

    var signalEffectCount: Int { signal?.activeEffectCount ?? 0 }
    var tipsForProbe: [(rect: CGRect, text: String)] { tips.map { ($0.rect, $0.text) } }

    private func syncEditor(_ plan: (Editor, CGRect, NSFont, String, String)?) {
        guard let plan else { removeEditor(); return }
        let (kind, rect, font, initial, placeholder) = plan
        if let editor, editorKind == kind {
            editor.frame = rect
            return
        }
        removeEditor()
        let field = NSTextField(frame: rect)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = font
        field.textColor = SidebarInk.text
        field.placeholderString = placeholder.isEmpty ? nil : placeholder
        field.stringValue = initial
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.target = self
        field.action = #selector(commitEditor)
        addSubview(field)
        editor = field
        editorKind = kind
        editorCommitted = false
        // Like the SwiftUI `.task { await Task.yield(); focused = true }`: focus
        // after this configuration pass, never while the table is updating.
        DispatchQueue.main.async { [weak self, weak field] in
            guard let self, let field, self.editor === field, let window = self.window else { return }
            window.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        }
    }

    private func removeEditor() {
        guard let editor else { return }
        editor.delegate = nil
        editor.removeFromSuperview()
        self.editor = nil
        editorKind = nil
    }

    var isEditing: Bool { editor != nil }
    /// Interactive parts currently laid out (probes).
    var hitKinds: [Hit] { regions.map(\.hit) }

    @objc private func commitEditor() {
        guard let editor, let kind = editorKind, !editorCommitted else { return }
        editorCommitted = true
        host?.commitEdit(kind: kind.hostKind, text: editor.stringValue)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        commitEditor()
    }

    // MARK: Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private var hoverAware: Bool {
        guard let item else { return false }
        switch item {
        case .row, .task: return true
        case .creation, .footer: return false
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard hoverAware, !SidebarScrollActivity.isScrolling else { return }
        setHover(true, point: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        guard hoverAware else { return }
        let point = convert(event.locationInWindow, from: nil)
        if !hovering {
            guard !SidebarScrollActivity.isScrolling else { return }
            setHover(true, point: point)
        } else if [disclosureRect, changeBadgeRect].contains(where: { rect in
            rect.map { $0.contains(point) != (hoverPoint.map($0.contains) ?? false) } ?? false
        }) {
            hoverPoint = point
            fadeNextDraw(DesignTokens.Motion.hover)
            rebuild()
        }
    }

    override func mouseExited(with event: NSEvent) {
        setHover(false, point: nil)
    }

    private func setHover(_ value: Bool, point: CGPoint?) {
        hoverPoint = point
        guard hovering != value else { return }
        hovering = value
        fadeNextDraw(DesignTokens.Motion.hover)
        closeTimer?.invalidate()
        closeTimer = nil
        if value {
            if case let .row(snapshot) = item, case .session = snapshot.row.node {
                // Same 350 ms reveal as `RowView.closeRevealDelay`.
                let timer = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.hovering else { return }
                        self.closeArmed = true
                        self.rebuild()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                closeTimer = timer
            }
        } else {
            closeArmed = false
        }
        rebuild()
    }

    struct CardParts {
        let displayed: String
        let archived: Bool
        let terminalProgress: TerminalProgress?
        let hidden: [String?]
        let description: String
    }

    static func cardParts(_ session: Session, snapshot: SidebarRowSnapshot) -> CardParts {
        let bits = snapshot.session ?? .empty
        let archived = session.archived
        let displayed = session.renamed ? session.title : session.displayName
        // Same sentence as the SwiftUI row: state, then the terminal's own progress.
        let terminalProgress = archived ? nil : (session.programRecords.first?.terminalProgress ?? session.progress)
        let hidden: [String?] = [
            bits.priority == .normal ? "Medium Priority" : (bits.priority == .low ? "Low Priority" : nil),
            bits.tags.isEmpty ? nil : "Tags:" + bits.tags.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.joined(separator: L10n.tr(", ")),
            archived ? nil : bits.runtimeProgress,
        ]
        let description = ([Self.stateDescription(session, bits: bits, machineLabel: snapshot.machineLabel),
                            terminalProgress?.summary] + hidden).compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return CardParts(displayed: displayed, archived: archived, terminalProgress: terminalProgress,
                         hidden: hidden, description: description)
    }

    static func cardInfo(_ session: Session, snapshot: SidebarRowSnapshot) -> SessionCardInfo {
        let parts = cardParts(session, snapshot: snapshot)
        return makeCard(session: session, snapshot: snapshot, bits: snapshot.session ?? .empty, title: parts.displayed,
                        archived: parts.archived, progress: parts.terminalProgress?.summary, hidden: parts.hidden)
    }

    private static func makeCard(session: Session, snapshot: SidebarRowSnapshot, bits: SidebarRowSnapshot.SessionBits,
                                 title: String, archived: Bool, progress: String?, hidden: [String?]) -> SessionCardInfo {
        var facts: [(String, String)] = []
        facts.append(("Machine", snapshot.machineLabel ?? "This Mac"))
        if let model = bits.runtimeMetadata?.model, !model.isEmpty { facts.append(("Model", model)) }
        if let directory = SessionPlace.directory(of: session) {
            facts.append(("Directory", (directory as NSString).abbreviatingWithTildeInPath))
        }
        if snapshot.changeCount > 0 {
            var line = L10n.tr("Files: %lld", snapshot.changeCount)
            if snapshot.pendingCount > 0 { line += L10n.tr(", pending review: %lld", snapshot.pendingCount) }
            facts.append(("Changes", line))
        }
        if snapshot.documentCount > 0 { facts.append(("Subsession / Files", L10n.tr("%lld items", snapshot.documentCount))) }
        if !archived, let running = progress ?? bits.runtimeProgress, !running.isEmpty { facts.append(("Progress", running)) }
        if let record = session.programRecords.first { facts.append(("Program Status", record.detail)) }
        let marks = hidden.compactMap { $0 }.filter { !$0.isEmpty && $0 != bits.runtimeProgress }
        if !marks.isEmpty { facts.append(("Flag", marks.joined(separator: " · "))) }
        let status: DesignTokens.State
        if bits.interrupted || bits.restarting {
            status = .waiting
        } else {
            switch session.state {
            case .idle: status = .paused
            case .busy: status = .running
            case .waiting, .scheduled: status = .waiting
            case .exited(let code): status = code == 0 ? .passed : .blocked
            }
        }
        return SessionCardInfo(title: title,
                               state: stateDescription(session, bits: bits, machineLabel: nil),
                               status: status, facts: facts)
    }

    // MARK: Mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func hit(at point: CGPoint) -> Hit {
        regions.last { $0.rect.contains(point) }?.hit ?? .row
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        if let editor, editor.frame.contains(point) { return }
        downPoint = point
        downHit = hit(at: point)
        dragStarted = false
        pressPulse()
    }

    /// A pressed row gives a little (design spec v2.5): scales to 98 % about
    /// its center and back. Presentation only, so layout and hit testing never
    /// see it; skipped under Reduce Motion.
    private func pressPulse() {
        guard let layer, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        var pressed = CATransform3DMakeTranslation(center.x, center.y, 0)
        pressed = CATransform3DScale(pressed, 0.98, 0.98, 1)
        pressed = CATransform3DTranslate(pressed, -center.x, -center.y, 0)
        let pulse = CAKeyframeAnimation(keyPath: "transform")
        pulse.values = [CATransform3DIdentity, pressed, CATransform3DIdentity].map { NSValue(caTransform3D: $0) }
        pulse.keyTimes = [0, 0.4, 1]
        pulse.duration = MacMotion.fade
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(pulse, forKey: "press")
    }

    override func mouseDragged(with event: NSEvent) {
        guard let downPoint, !dragStarted, downHit == .row, let payload = dragPayload else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - downPoint.x, point.y - downPoint.y) > 4 else { return }
        dragStarted = true
        host?.clearDrop(rowID: nil)
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(payload, forType: .string)
        let dragItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
        let frame = dragFrame
        dragItem.setDraggingFrame(frame, contents: snapshotImage(of: frame))
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        defer { downPoint = nil; downHit = nil }
        guard !dragStarted, let downHit else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), hit(at: point) == downHit else { return }
        guard let item else { return }
        host?.perform(downHit, on: item, from: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let item else { return nil }
        return host?.contextMenu(for: item)
    }

    private var dragPayload: String? {
        switch item {
        case let .row(snapshot):
            switch snapshot.row.node {
            case .change, .subagent: return nil
            default: return snapshot.row.id
            }
        default: return nil
        }
    }

    private var dragFrame: CGRect {
        if case let .row(snapshot) = item { return coreRect(depth: snapshot.row.indent) }
        return coreRect(depth: 0)
    }

    private func snapshotImage(of rect: CGRect) -> NSImage {
        let image = NSImage(size: rect.size)
        if let rep = bitmapImageRepForCachingDisplay(in: rect) {
            cacheDisplay(in: rect, to: rep)
            image.addRepresentation(rep)
        }
        return image
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragStarted = false
        host?.clearDrop(rowID: nil)
    }

    // MARK: Drop

    /// What a drop on this row targets: a tree node with the row's drop height,
    /// or the blank tail below the list (sessions only: lands last, after the groups).
    private enum DropRole { case node(TreeNode, height: CGFloat), tail }

    private var dropRole: DropRole? {
        switch item {
        case let .row(snapshot):
            switch snapshot.row.node {
            case .change, .subagent: return nil
            default: return .node(snapshot.row.node, height: SidebarNativeMetrics.height(for: snapshot))
            }
        case .footer: return .tail
        default: return nil
        }
    }

    private func updateDragRegistration() {
        if dropRole == nil {
            if !registeredDraggedTypes.isEmpty { unregisterDraggedTypes() }
        } else if registeredDraggedTypes.isEmpty {
            registerForDraggedTypes([.string])
        }
    }

    private func payload(from info: NSDraggingInfo) -> DragPayload? {
        info.draggingPasteboard.string(forType: .string).flatMap(DragPayload.init(text:))
    }

    private func slot(for info: NSDraggingInfo) -> DropSlot? {
        guard case let .node(node, height) = dropRole else { return nil }
        let point = convert(info.draggingLocation, from: nil)
        return DropSlot.at(y: point.y, height: height, canContain: node.canContain)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        switch dropRole {
        case .node:
            guard payload(from: sender) != nil, let slot = slot(for: sender) else { return [] }
            host?.showDrop(slot, on: rowID)
            return .move
        case .tail:
            guard case .session = payload(from: sender) else { return [] }
            host?.clearDrop(rowID: nil)
            host?.setTailTargeted(true)
            return .move
        case nil:
            return []
        }
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if case .tail = dropRole { host?.setTailTargeted(false) }
        else { host?.clearDrop(rowID: rowID) }
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        host?.clearDrop(rowID: nil)
        host?.setTailTargeted(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer {
            host?.clearDrop(rowID: nil)
            host?.setTailTargeted(false)
        }
        guard let payload = payload(from: sender) else { return false }
        switch dropRole {
        case let .node(node, _):
            guard let slot = slot(for: sender), payload.text != rowID else { return false }
            host?.drop(payload, onto: node, slot: slot)
            return true
        case .tail:
            guard case let .session(id) = payload else { return false }
            host?.moveToTail(id)
            return true
        case nil:
            return false
        }
    }
}

extension SidebarNativeRowView {
    enum EditKind { case renameSession(String), note(String), renameFolder(String) }
}

private extension SidebarNativeRowView.Editor {
    var hostKind: SidebarNativeRowView.EditKind {
        switch self {
        case let .rename(id): .renameSession(id)
        case let .note(id): .note(id)
        case let .folder(id): .renameFolder(id)
        }
    }
}

