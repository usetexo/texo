import AppKit

/// Session switches cross-fade the detail pane instead of cutting
/// render server — and skipped under Reduce Motion (Apple HIG: Motion; DS-21).
@MainActor
enum SessionSwitchMotion {
    /// Makes the main window's detail pane layer-backed so `crossfade` has a
    /// layer to animate. Called from the window's background view on layout;
    /// cheap when already done.
    static func prepare(in window: NSWindow?) {
        guard let content = window?.contentView, let split = outermostSplit(in: content),
              split.arrangedSubviews.count >= 2 else { return }
        let detail = split.arrangedSubviews[1]
        if !detail.wantsLayer { detail.wantsLayer = true }
    }

    static func crossfade(in window: NSWindow?) {
        guard let window, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let content = window.contentView,
              let split = outermostSplit(in: content), split.arrangedSubviews.count >= 2,
              let layer = split.arrangedSubviews[1].layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = MacMotion.fade
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: kCATransition)  // CA stores transitions under this key anyway
    }

    /// The outermost vertical split view (the main window's `HSplitView`):
    /// breadth-first, so an inner split in the detail column never wins.
    static func outermostSplit(in root: NSView) -> NSSplitView? {
        var queue = [root]
        var index = 0
        while index < queue.count {
            let view = queue[index]
            index += 1
            if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count >= 2 {
                return split
            }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }
}

/// Repaints the main window's `HSplitView` divider area with canvas and provides
/// a pure-AppKit drag handle aligned with the visible macOS 26 sidebar card edge.
///
/// `HSplitView` draws its thin divider solid black in dark mode, so `Strip` covers the
/// gap with canvas. Meanwhile, `MacShellSidebarCard` insets the card 8pt from the split
/// boundary while `NSSplitView` only hit-tests a few points around the 1-point divider.
/// `ResizeHandle` sits above `Strip` and spans the visible card edge through the
/// divider zone so dragging directly on the sidebar border always resizes 1:1.
@MainActor
final class SidebarDividerLine {
    /// How many points inside the visual sidebar right border belong to the resize
    /// target. Sidebar rows and top/bottom controls keep >= 8–12pt trailing inset,
    /// so 4pt never overlaps interactive buttons.
    static let inwardGrab: CGFloat = 4
    /// Outward reach past `detail.minX`: spans `[W - inset - 4, W + 3)`
    /// so there is no dead gap or cursor flicker over `NSSplitView`'s `[W - 2, W + 2]` zone.
    static let outwardGrab: CGFloat = 2

    static func resizeHandleRect(
        paneFrame: NSRect,
        detailFrame: NSRect,
        splitBounds: NSRect,
        inset: CGFloat = MacShell.inset
    ) -> NSRect {
        let visualRightEdge = paneFrame.maxX - inset
        let minX = max(splitBounds.minX, visualRightEdge - inwardGrab)
        let maxX = min(splitBounds.maxX, detailFrame.minX + outwardGrab)
        return NSRect(
            x: minX,
            y: splitBounds.minY,
            width: max(0, maxX - minX),
            height: splitBounds.height
        )
    }

    private final class Strip: NSView {
        private let line = CALayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            setAccessibilityElement(false)
            layer?.addSublayer(line)
            applyColor()
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            line.frame = bounds
            CATransaction.commit()
        }
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyColor()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyColor()
        }
        private func applyColor() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = SidebarInk.canvas.cgColor
                line.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    /// Transparent AppKit drag handle covering the visible sidebar boundary so users
    /// can drag directly on the sidebar edge without drifting right into the detail pane.
    final class ResizeHandle: NSView {
        private struct DragOrigin {
            let windowX: CGFloat
            let sidebarWidth: CGFloat
        }

        weak var split: NSSplitView?
        var onSync: (() -> Void)?
        private var dragOrigin: DragOrigin?

        var isDragging: Bool { dragOrigin != nil }

        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        func cancelDrag() {
            dragOrigin = nil
        }

        override func mouseDown(with event: NSEvent) {
            guard let split, split.arrangedSubviews.count >= 2 else { return }
            let pane = split.arrangedSubviews[0]
            guard !pane.isHidden, !split.isSubviewCollapsed(pane) else { return }
            dragOrigin = DragOrigin(windowX: event.locationInWindow.x, sidebarWidth: pane.frame.width)
            NSCursor.resizeLeftRight.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin = dragOrigin, let split, split.arrangedSubviews.count >= 2 else { return }
            let proposed = (origin.sidebarWidth + (event.locationInWindow.x - origin.windowX)).rounded()
            let clamped = min(max(proposed, SidebarSplitWidthMetrics.minimum), SidebarSplitWidthMetrics.maximum)
            split.setPosition(clamped, ofDividerAt: 0)
            split.layoutSubtreeIfNeeded()
            onSync?()
            let actual = split.arrangedSubviews[0].frame.width
            if proposed < actual - 0.5 {
                NSCursor.resizeRight.set()
            } else if proposed > actual + 0.5 {
                NSCursor.resizeLeft.set()
            } else {
                NSCursor.resizeLeftRight.set()
            }
        }

        override func mouseUp(with event: NSEvent) {
            guard dragOrigin != nil else { return }
            dragOrigin = nil
            window?.invalidateCursorRects(for: self)
            let local = convert(event.locationInWindow, from: nil)
            if bounds.contains(local) {
                NSCursor.resizeLeftRight.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    private let inset: CGFloat
    private let strip = Strip(frame: .zero)
    let handle = ResizeHandle()
    private weak var window: NSWindow?
    private var token: NSObjectProtocol?

    init(inset: CGFloat = MacShell.inset) {
        self.inset = inset
        handle.onSync = { [weak self] in self?.sync() }
    }

    func attach(to window: NSWindow) {
        detach()
        self.window = window
        token = NotificationCenter.default.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let split = note.object as? NSSplitView else { return }
            MainActor.assumeIsolated {
                guard let self, split.window === self.window else { return }
                self.sync()
            }
        }
        // SwiftUI lays the split view out after the window is attached.
        DispatchQueue.main.async { [weak self] in self?.sync() }
    }

    func detach() {
        if let token { NotificationCenter.default.removeObserver(token) }
        token = nil
        clearOverlays()
        window = nil
    }

    private func clearOverlays() {
        strip.removeFromSuperview()
        handle.removeFromSuperview()
        handle.cancelDrag()
        handle.split = nil
    }

    func sync() {
        guard let content = window?.contentView,
              let split = SessionSwitchMotion.outermostSplit(in: content), split.arrangedSubviews.count >= 2,
              let container = split.superview else {
            clearOverlays()
            return
        }
        let pane = split.arrangedSubviews[0], detail = split.arrangedSubviews[1]
        guard !pane.isHidden, !split.isSubviewCollapsed(pane), detail.frame.minX > pane.frame.maxX else {
            clearOverlays()
            return
        }
        let line = NSRect(x: pane.frame.maxX, y: split.bounds.minY,
                          width: detail.frame.minX - pane.frame.maxX, height: split.bounds.height)
        let rect = container.convert(line, from: split)
        let subviews = container.subviews
        if strip.superview !== container
            || (subviews.firstIndex(of: strip) ?? 0) < (subviews.firstIndex(of: split) ?? 0) {
            strip.removeFromSuperview()
            container.addSubview(strip, positioned: .above, relativeTo: split)
        }
        if strip.frame != rect { strip.frame = rect }

        let handleRectInSplit = Self.resizeHandleRect(
            paneFrame: pane.frame,
            detailFrame: detail.frame,
            splitBounds: split.bounds,
            inset: inset
        )
        let handleRect = container.convert(handleRectInSplit, from: split)
        let currentSubviews = container.subviews
        let handleIndex = currentSubviews.firstIndex(of: handle)
        let stripIndex = currentSubviews.firstIndex(of: strip)
        var needsCursorInvalidation = false
        if handle.superview !== container || (handleIndex ?? -1) < (stripIndex ?? Int.max) {
            handle.removeFromSuperview()
            container.addSubview(handle, positioned: .above, relativeTo: strip)
            needsCursorInvalidation = true
        }
        handle.split = split
        if handle.frame != handleRect {
            handle.frame = handleRect
            needsCursorInvalidation = true
        }
        if needsCursorInvalidation && !handle.isDragging {
            window?.invalidateCursorRects(for: handle)
        }
    }
}
