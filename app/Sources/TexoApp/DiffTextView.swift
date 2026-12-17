import AppKit
import TexoCore
import SwiftUI

///
///
///
///
struct DiffTextView: NSViewRepresentable {
    let built: DiffRenderer.Built
    let expand: (() -> Void)?
    let copyReference: (Int) -> Void
    let openInEditor: (Int) -> Void

    var jumpToRow: Int? = nil

    static let font = NSFont.monospacedSystemFont(ofSize: MacType.secondary, weight: .regular)
    static let gutterWidth: CGFloat = 62

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(AppTheme.canvas)

        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(
            size: NSSize(width: CGFloat.greatestFiniteMagnitude,
                         height: CGFloat.greatestFiniteMagnitude)
        )
        container.widthTracksTextView = false
        manager.addTextContainer(container)
        let text = SelectableTextView(frame: .zero, textContainer: container)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.isRichText = false
        text.font = Self.font
        text.isHorizontallyResizable = true
        text.isVerticallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                              height: CGFloat.greatestFiniteMagnitude)
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.onDoubleClick = { line in openInEditor(line) }

        let gutter = DiffGutter()
        gutter.onClick = { copyReference($0) }
        gutter.onExpand = expand

        let split = SplitContainer()
        split.gutter = gutter
        split.text = text
        split.addSubview(gutter)
        split.addSubview(text)
        scroll.documentView = split

        context.coordinator.scroll = scroll
        context.coordinator.text = text
        context.coordinator.gutter = gutter
        context.coordinator.apply(built)
        context.coordinator.reveal(row: jumpToRow)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: NSViewRepresentableContext<Self>) {
        context.coordinator.gutter?.onClick = { copyReference($0) }
        context.coordinator.gutter?.onExpand = expand
        (context.coordinator.text as? SelectableTextView)?.onDoubleClick = { openInEditor($0) }
        context.coordinator.apply(built)
        context.coordinator.reveal(row: jumpToRow)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var scroll: NSScrollView?
        var text: NSTextView?
        var gutter: DiffGutter?
        private var rendered: NSAttributedString?
        private var revealed: Int?

        func reveal(row: Int?) {
            guard let row, revealed != row, let scroll else { return }
            guard scroll.contentView.bounds.height > 0 else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let scroll = self.scroll, scroll.contentView.bounds.height > 0 else { return }
                    self.reveal(row: row)
                }
                return
            }
            revealed = row
            let y = CGFloat(row) * DiffRenderer.lineHeight + 8
            let height = scroll.documentView?.bounds.size.height ?? 0
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(y, max(0, height - clip.bounds.height))))
            scroll.reflectScrolledClipView(clip)
        }

        func apply(_ built: DiffRenderer.Built) {
            guard rendered != built.body else { return }
            rendered = built.body
            revealed = nil
            guard let text, let gutter else { return }

            text.textStorage?.setAttributedString(built.body)
            (text as? SelectableTextView)?.rows = built.rows
            gutter.rows = built.rows
            gutter.lineHeight = DiffRenderer.lineHeight
            gutter.inset = 8
            (text.superview as? SplitContainer)?.relayout()
        }
    }
}

///
///
///
///
final class SplitContainer: NSView {
    weak var gutter: DiffGutter?
    weak var text: NSTextView?
    private var laying = false

    override var isFlipped: Bool { true }

    func relayout() {
        guard !laying, let gutter, let text,
              let container = text.textContainer, let manager = text.layoutManager
        else { return }
        laying = true
        defer { laying = false }

        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        let inset = text.textContainerInset
        let visible = enclosingScrollView?.contentSize ?? .zero

        let width = max(used.width + inset.width * 2, visible.width - DiffTextView.gutterWidth)
        let height = max(used.height + inset.height * 2, visible.height)

        let size = NSSize(width: DiffTextView.gutterWidth + width, height: height)
        if frame.size != size { setFrameSize(size) }
        gutter.frame = NSRect(x: 0, y: 0, width: DiffTextView.gutterWidth, height: height)
        text.frame = NSRect(x: DiffTextView.gutterWidth, y: 0, width: width, height: height)
        gutter.needsDisplay = true
    }

    override func layout() {
        super.layout()
        relayout()
    }
}

///
final class SelectableTextView: NSTextView {
    var onDoubleClick: ((Int) -> Void)?
    var rows: [DiffRenderer.Row] = []

    ///
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    ///
    override func writeSelection(
        to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]
    ) -> Bool {
        guard types.contains(.string) else {
            return super.writeSelection(to: pboard, types: types)
        }
        pboard.declareTypes([.string], owner: nil)
        return pboard.setString(cleanSelection(), forType: .string)
    }

    override func writeSelection(
        to pboard: NSPasteboard, type: NSPasteboard.PasteboardType
    ) -> Bool {
        guard type == .string else { return super.writeSelection(to: pboard, type: type) }
        return pboard.setString(cleanSelection(), forType: .string)
    }

    func cleanSelection() -> String {
        let ns = string as NSString
        let selection = selectedRange()
        guard selection.length > 0 else { return "" }

        var line = ns.substring(to: selection.location)
            .reduce(into: 0) { count, c in if c == "\n" { count += 1 } }

        var out = ""
        var pendingBreak = false
        var i = selection.location
        let end = NSMaxRange(selection)
        while i < end {
            let lineRange = ns.lineRange(for: NSRange(location: i, length: 0))
            let from = max(lineRange.location, selection.location)
            let to = min(NSMaxRange(lineRange), end)
            let piece = ns.substring(with: NSRange(location: from, length: to - from))
            let wholeLine = from == lineRange.location
            let kind = line < rows.count ? rows[line].kind : .code

            i = to
            line += 1

            if wholeLine, kind != .code {
                if !out.isEmpty { pendingBreak = true }
                continue
            }
            if pendingBreak {
                out += "\n"
                pendingBreak = false
            }
            out += piece
        }
        return out
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard event.clickCount == 2 else { return }
        let point = convert(event.locationInWindow, from: nil)
        let row = Int((point.y - textContainerInset.height) / DiffRenderer.lineHeight)
        if row >= 0 { onDoubleClick?(row) }
    }
}

final class DiffGutter: NSView {
    var rows: [DiffRenderer.Row] = []
    var lineHeight: CGFloat = 15
    var inset: CGFloat = 8
    var onClick: ((Int) -> Void)?
    var onExpand: (() -> Void)?

    override var isFlipped: Bool { true }

    override func draw(_ dirty: NSRect) {
        NSColor(AppTheme.canvas).setFill()
        dirty.fill()

        let font = NSFont.monospacedDigitSystemFont(ofSize: MacType.footnote, weight: .regular)
        let normal: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor(AppTheme.text),
        ]
        let accent: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor(AppTheme.accent),
        ]
        let faint: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor(AppTheme.mutedText),
        ]

        let first = max(0, Int((dirty.minY - inset) / lineHeight))
        let last = min(rows.count, Int((dirty.maxY - inset) / lineHeight) + 2)
        guard first < last else { return }

        for i in first ..< last {
            let y = inset + CGFloat(i) * lineHeight
            let row = rows[i]
            if row.isGap {
                let mark = NSAttributedString(string: "⋯", attributes: accent)
                mark.draw(at: NSPoint(x: bounds.width / 2 - 4, y: y))
                continue
            }
            //
            if let sign = row.sign {
                let color = sign == "+" ? NSColor(AppTheme.statePassed)
                                        : NSColor(AppTheme.stateFailed)
                let mark = NSAttributedString(
                    string: String(sign), attributes: [.font: font, .foregroundColor: color]
                )
                mark.draw(at: NSPoint(x: bounds.width - 11, y: y))
            }

            guard let number = row.reference else { continue }
            let attributes = row.newNumber == nil ? faint : normal
            let s = NSAttributedString(string: "\(number)", attributes: attributes)
            s.draw(at: NSPoint(x: bounds.width - 16 - s.size().width, y: y))
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let i = Int((point.y - inset) / lineHeight)
        guard i >= 0, i < rows.count else { return }
        if rows[i].isGap {
            onExpand?()
        } else {
            onClick?(i)
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}
