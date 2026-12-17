import AppKit
import TexoCore
import SwiftUI

///
///
///
struct CodeTextView: NSViewRepresentable {
    let text: String
    let lineRequest: LineRequest?

    static let font = NSFont.monospacedSystemFont(ofSize: MacType.secondary, weight: .regular)

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        manager.allowsNonContiguousLayout = true
        storage.addLayoutManager(manager)
        let container = NSTextContainer(
            size: NSSize(width: CGFloat.greatestFiniteMagnitude,
                         height: CGFloat.greatestFiniteMagnitude)
        )
        container.widthTracksTextView = false
        manager.addTextContainer(container)

        let view = NSTextView(frame: .zero, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isRichText = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.font = Self.font
        view.textColor = .textColor
        view.isHorizontallyResizable = true
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                              height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: 8, height: 8)
        view.string = text
        scroll.documentView = view

        context.coordinator.view = view
        context.coordinator.reveal(lineRequest)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: NSViewRepresentableContext<Self>) {
        guard let view = context.coordinator.view else { return }
        if view.string != text { view.string = text }
        context.coordinator.reveal(lineRequest)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        weak var view: NSTextView?
        private var applied: Int?

        func reveal(_ request: LineRequest?) {
            guard let request, request.serial != applied else { return }
            applied = request.serial
            DispatchQueue.main.async { [weak self] in
                guard let view = self?.view else { return }
                CodeTextView.reveal(line: request.line, in: view)
            }
        }
    }

    ///
    static func reveal(line: Int, in view: NSTextView) {
        guard let manager = view.layoutManager, let container = view.textContainer else { return }
        let range = Self.range(ofLine: line, in: view.string as NSString)
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        manager.ensureLayout(forGlyphRange: glyphs)
        var rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        rect.origin.y += view.textContainerOrigin.y
        if let clip = view.enclosingScrollView?.contentView {
            view.scroll(NSPoint(x: 0, y: max(0, rect.minY - clip.bounds.height / 3)))
        }
        view.setSelectedRange(range)
        if view.window != nil { view.showFindIndicator(for: range) }
    }

    static func range(ofLine line: Int, in text: NSString) -> NSRange {
        var start = 0
        var current = 1
        while current < line {
            let newline = text.range(
                of: "\n", options: .literal,
                range: NSRange(location: start, length: text.length - start)
            )
            guard newline.location != NSNotFound, NSMaxRange(newline) < text.length else { break }
            start = NSMaxRange(newline)
            current += 1
        }
        var end = 0
        text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
        return NSRange(location: start, length: end - start)
    }
}
