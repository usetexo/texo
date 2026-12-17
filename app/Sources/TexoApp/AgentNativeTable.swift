import AppKit
import SwiftUI

/// Measure rows once per width instead of negotiating every cell through a Grid.
/// Plain cells use the shared field editor; linked cells retain the prose renderer.
struct AgentNativeTable: NSViewRepresentable {
    let head: [String]
    let rows: [[String]]
    let typeface: AgentTypeface
    var strongWeight: Font.Weight? = nil
    var strongForeground: Color? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentNativeTableView {
        let view = AgentNativeTableView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: AgentNativeTableView, context: NSViewRepresentableContext<Self>) {
        view.onOpen = { openURL($0) }
        view.configure(head: head, rows: rows, typeface: typeface, scheme: colorScheme,
                       strongWeight: strongWeight, strongForeground: strongForeground)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AgentNativeTableView,
                     context: NSViewRepresentableContext<Self>) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? nsView.idealWidth
        return CGSize(width: width, height: nsView.metrics(width: width).height)
    }
}

final class AgentNativeTableView: NSView {
    fileprivate struct Cell: Hashable { let row: Int; let column: Int }
    struct Metrics { let heights: [CGFloat]; let height: CGFloat; fileprivate let textHeights: [Cell: CGFloat] }
    private var head: [String] = []
    private var rows: [[String]] = []
    private var typeface: AgentTypeface?
    private var scheme: ColorScheme?
    private var strongWeight: Font.Weight?
    private var strongForeground: Color?
    private struct Content { let text: NSAttributedString; let view: NSView }
    private var cells: [Cell: Content] = [:]
    private var widths: [CGFloat: Metrics] = [:]
    private var columns = 0
    private var background = NSColor.clear
    private var headerBackground = NSColor.clear
    private var rule = NSColor.clear
    private(set) var idealWidth: CGFloat = 1
    var onOpen: ((URL) -> Void)?
    private var drawnSize = NSSize.zero
    private var drawnHeights: [CGFloat] = []
    private var drawnColumns = 0
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(head: [String], rows: [[String]], typeface: AgentTypeface, scheme: ColorScheme,
                   strongWeight: Font.Weight? = nil, strongForeground: Color? = nil) {
        guard self.head != head || self.rows != rows || self.typeface != typeface || self.scheme != scheme
            || self.strongWeight != strongWeight || self.strongForeground != strongForeground else { return }
        self.head = head; self.rows = rows; self.typeface = typeface; self.scheme = scheme
        self.strongWeight = strongWeight; self.strongForeground = strongForeground
        columns = max(head.count, rows.map(\.count).max() ?? 0)
        drawnSize = .zero
        drawnHeights = []
        drawnColumns = 0
        widths.removeAll(keepingCapacity: true)
        background = NSColor(AppTheme.surface).withAlphaComponent(0.5)
        headerBackground = NSColor(AppTheme.surfaceHover)
        rule = NSColor(AppTheme.hairline)
        var active: Set<Cell> = []
        var widest: CGFloat = 0
        for (row, values) in ([head] + rows).enumerated() {
            for column in 0..<columns {
                let id = Cell(row: row, column: column)
                active.insert(id)
                let source = AgentMarkdown.inline(column < values.count ? values[column] : "")
                let attributed = AgentProse.inline(source, size: 12,
                    weight: row == 0 ? .semibold : .regular, strongWeight: strongWeight,
                    color: NSColor(row == 0 ? AppTheme.text : AppTheme.mutedText),
                    paragraph: NSParagraphStyle.default, typeface: typeface,
                    strongColor: strongForeground.map { NSColor($0) })
                let text: NSView
                if source.runs.contains(where: { $0.link != nil }) {
                    let prose = cells[id]?.view as? AgentProseTextView ?? AgentProseTextView()
                    prose.isVerticallyResizable = false
                    prose.onOpen = { [weak self] in self?.onOpen?($0) }
                    prose.apply(AgentProse.Built(text: attributed, decorations: []))
                    text = prose
                } else {
                    let label: AgentTableTextField
                    if let existing = cells[id]?.view as? AgentTableTextField {
                        label = existing
                    } else {
                        label = AgentTableTextField(wrappingLabelWithString: "")
                        label.isSelectable = true
                        label.isEditable = false
                        label.allowsEditingTextAttributes = true
                    }
                    if !label.attributedStringValue.isEqual(to: attributed) { label.attributedStringValue = attributed }
                    text = label
                }
                widest = max(widest, attributed.size().width + 18)
                if text.superview !== self {
                    (cells[id]?.view as? NSTextField)?.abortEditing()
                    cells[id]?.view.removeFromSuperview()
                    addSubview(text)
                }
                cells[id] = Content(text: attributed, view: text)
            }
        }
        for id in cells.keys.filter({ !active.contains($0) }) {
            let removed = cells.removeValue(forKey: id)
            (removed?.view as? NSTextField)?.abortEditing()
            removed?.view.removeFromSuperview()
        }
        idealWidth = max(1, widest * CGFloat(columns))
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    func metrics(width: CGFloat) -> Metrics {
        if let cached = widths[width] { return cached }
        guard columns > 0 else { return Metrics(heights: [], height: 0, textHeights: [:]) }
        let cellWidth = max(1, width / CGFloat(columns) - 18)
        let textHeights = cells.mapValues { content -> CGFloat in
            if let label = content.view as? NSTextField, let cell = label.cell {
                return ceil(cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: cellWidth + 4,
                                                          height: .greatestFiniteMagnitude)).height)
            }
            return AgentTextMeasure.size(content.text, width: cellWidth).height
        }
        let heights = (0...rows.count).map { row in
            (0..<columns).reduce(CGFloat.zero) { height, column in
                max(height, textHeights[Cell(row: row, column: column)] ?? 0)
            } + 10
        }
        let result = Metrics(heights: heights, height: heights.reduce(0, +), textHeights: textHeights)
        if widths.count >= 4 { widths.removeAll(keepingCapacity: true) }
        widths[width] = result
        return result
    }

    override func layout() {
        super.layout()
        guard columns > 0 else { return }
        let measured = metrics(width: bounds.width)
        let columnWidth = bounds.width / CGFloat(columns)
        var y: CGFloat = 0
        for (row, height) in measured.heights.enumerated() {
            for column in 0..<columns {
                let id = Cell(row: row, column: column)
                guard let text = cells[id]?.view else { continue }
                let inset: CGFloat = text is NSTextField ? 2 : 0
                let rect = NSRect(x: CGFloat(column) * columnWidth + 9 - inset, y: y + 5,
                                  width: max(1, columnWidth - 18 + 2 * inset), height: max(1, measured.textHeights[id] ?? 0))
                if text.frame != rect { text.frame = rect }
            }
            y += height
        }
        if drawnSize != bounds.size || drawnHeights != measured.heights || drawnColumns != columns {
            drawnSize = bounds.size
            drawnHeights = measured.heights
            drawnColumns = columns
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard columns > 0 else { return }
        let measured = metrics(width: bounds.width)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(roundedRect: bounds, xRadius: MacRadius.medium, yRadius: MacRadius.medium).addClip()
        background.setFill(); bounds.fill()
        headerBackground.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: measured.heights.first ?? 0).fill()
        rule.setFill()
        for column in 1..<columns {
            NSRect(x: CGFloat(column) * bounds.width / CGFloat(columns) - 1, y: 0,
                   width: 1, height: bounds.height).fill()
        }
        var y: CGFloat = 0
        for height in measured.heights.dropLast() {
            y += height
            NSRect(x: 0, y: y, width: bounds.width, height: 1).fill()
        }
    }
}

/// Match prose rasterization while retaining NSTextField's shared field editor.
final class AgentTableTextField: NSTextField {
    override func draw(_ dirtyRect: NSRect) {
        AgentTextDrawing.withoutFontSmoothing { super.draw(dirtyRect) }
    }
}
