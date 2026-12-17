import AppKit

/// Both the transcript's offscreen measurement and the mounted view use these frames.
@MainActor
struct FlowchartLayout {
    static let font = NSFont.systemFont(ofSize: MacType.list, weight: .medium)
    static let copySpace = MacControl.compact + MacSpace.x12
    let chart: AgentFlowchart
    let frames: [NSRect]
    let canvas: NSSize
    let viewport: CGFloat
    let height: CGFloat

    init(_ chart: AgentFlowchart, width: CGFloat) {
        self.chart = chart
        let horizontal = chart.horizontal
        let gap = MacSpace.x32
        let padding = MacSpace.x12
        let rowGap = MacSpace.x16
        let widths = chart.labels.map {
            ceil(($0 as NSString).size(withAttributes: [.font: Self.font]).width) + 2 * MacSpace.x10
        }
        let extents = chart.layers.map { layer in
            horizontal ? layer.map { widths[$0] }.max() ?? 0 : MacSpace.x32
        }
        let spans = chart.layers.map { layer in
            layer.reduce(CGFloat.zero) { $0 + (horizontal ? MacSpace.x32 : widths[$1]) }
                + CGFloat(layer.count - 1) * rowGap
        }
        let length = extents.reduce(0, +) + CGFloat(extents.count - 1) * gap
        let breadth = spans.max() ?? 0
        let visible = max(1, width - Self.copySpace)
        let contentWidth = max(visible, (horizontal ? length : breadth) + padding * 2)
        let contentHeight = (horizontal ? breadth : length) + padding * 2
        var boxes = Array(repeating: NSRect.zero, count: widths.count)
        var along = horizontal ? (contentWidth - length) / 2 : padding
        for (i, layer) in chart.layers.enumerated() {
            let center = along + extents[i] / 2
            let main = chart.reversed ? (horizontal ? contentWidth : contentHeight) - center : center
            var across = ((horizontal ? contentHeight : contentWidth) - spans[i]) / 2
            for index in layer {
                let w = widths[index]
                boxes[index] = NSRect(x: horizontal ? main - w / 2 : across,
                                      y: horizontal ? across : main - MacSpace.x16,
                                      width: w, height: MacSpace.x32)
                across += (horizontal ? MacSpace.x32 : w) + rowGap
            }
            along += extents[i] + gap
        }
        frames = boxes
        viewport = visible
        canvas = NSSize(width: contentWidth, height: contentHeight)
        let bar = NSScroller.scrollerWidth(for: .small, scrollerStyle: .legacy)
        height = contentHeight + (contentWidth > visible ? bar : 0)
    }
}

@MainActor
final class NativeFlowchartView: NSView {
    private let scroll = HorizontalScrollView()
    private let canvas = Canvas(frame: .zero)
    private let copyButton = AgentCodeCopyButton()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.documentView = canvas
        // Keep a visible drag handle when the last nodes are outside the viewport.
        scroll.scrollerStyle = .legacy
        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.image)
        addSubview(scroll)
        copyButton.setHovered(true)
        addSubview(copyButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(source: String, layout: FlowchartLayout) {
        let changed = copyButton.code != source
        copyButton.code = source
        let side = MacControl.compact
        copyButton.frame = NSRect(x: layout.viewport + MacSpace.x6, y: (layout.canvas.height - side) / 2,
                                  width: side, height: side)
        scroll.frame = NSRect(x: 0, y: 0, width: layout.viewport, height: layout.height)
        scroll.hasHorizontalScroller = layout.canvas.width > layout.viewport
        scroll.horizontalScroller?.controlSize = .small
        canvas.frame = NSRect(origin: .zero, size: layout.canvas)
        canvas.diagram = layout
        canvas.setAccessibilityLabel(source)
        canvas.needsDisplay = true
        if changed {
            let fromRight = layout.chart.horizontal && layout.chart.reversed
            canvas.scroll(NSPoint(x: fromRight ? layout.canvas.width - layout.viewport : 0, y: 0))
        }
    }

    // A diagram inside the message list should only consume horizontal gestures.
    private final class HorizontalScrollView: NSScrollView {
        override func scrollWheel(with event: NSEvent) {
            if hasHorizontalScroller && abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
                super.scrollWheel(with: event)
            } else {
                nextResponder?.scrollWheel(with: event)
            }
        }
    }

    private final class Canvas: NSView {
        var diagram: FlowchartLayout?
        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            guard let diagram else { return }
            let chart = diagram.chart
            let ink = NSColor(AppTheme.mutedText)
            ink.setStroke()
            for edge in chart.edges {
                let a = diagram.frames[edge.from], b = diagram.frames[edge.to]
                let h = chart.horizontal, reverse = chart.reversed
                let start = NSPoint(x: h ? (reverse ? a.minX : a.maxX) : a.midX,
                                    y: h ? a.midY : (reverse ? a.minY : a.maxY))
                let end = NSPoint(x: h ? (reverse ? b.maxX : b.minX) : b.midX,
                                  y: h ? b.midY : (reverse ? b.maxY : b.minY))
                let midX = (start.x + end.x) / 2, midY = (start.y + end.y) / 2
                let arrow = NSBezierPath()
                arrow.move(to: start)
                arrow.curve(to: end, controlPoint1: h ? NSPoint(x: midX, y: start.y) : NSPoint(x: start.x, y: midY),
                             controlPoint2: h ? NSPoint(x: midX, y: end.y) : NSPoint(x: end.x, y: midY))
                let back = reverse ? MacSpace.x6 : -MacSpace.x6
                arrow.move(to: NSPoint(x: end.x + (h ? back : -MacSpace.x4), y: end.y + (h ? -MacSpace.x4 : back)))
                arrow.line(to: end)
                arrow.line(to: NSPoint(x: end.x + (h ? back : MacSpace.x4), y: end.y + (h ? MacSpace.x4 : back)))
                arrow.lineWidth = MacLine.hairline
                arrow.lineJoinStyle = .round
                arrow.stroke()
            }
            let attrs: [NSAttributedString.Key: Any] = [.font: FlowchartLayout.font,
                                                        .foregroundColor: NSColor(AppTheme.readingInk)]
            for (index, rect) in diagram.frames.enumerated() where rect.intersects(dirtyRect) {
                let shape = NSBezierPath(roundedRect: rect, xRadius: MacRadius.medium, yRadius: MacRadius.medium)
                NSColor(AppTheme.surface).setFill()
                shape.fill()
                NSColor(AppTheme.hairline).setStroke()
                shape.lineWidth = MacLine.hairline
                shape.stroke()
                let text = chart.labels[index] as NSString
                let size = text.size(withAttributes: attrs)
                text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                          withAttributes: attrs)
            }
        }
    }
}
