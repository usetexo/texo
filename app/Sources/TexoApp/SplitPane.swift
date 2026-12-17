import AppKit
import TexoCore
import SwiftUI

///
///
///
///
struct SplitGeometry: Equatable {
    static let grabWidth: CGFloat = 9

    var left: CGRect
    var right: CGRect?
    var size: CGSize
    let gap: CGFloat
    let margin: CGFloat

    init(size: CGSize, rightFraction: Double?) {
        self.size = size
        gap = MacShell.inset
        margin = MacShell.inset
        guard let rightFraction, size.width > 2 * (gap + margin) else {
            left = CGRect(origin: .zero, size: size)
            right = nil
            return
        }
        let usable = size.width - gap - margin
        let rightWidth = (usable * rightFraction).rounded()
        let leftWidth = usable - rightWidth
        left = CGRect(x: 0, y: 0, width: leftWidth, height: size.height)
        right = CGRect(
            x: leftWidth + gap, y: 0,
            width: rightWidth, height: max(0, size.height - margin)
        )
    }

    var hasRight: Bool { right != nil }

    var dividerX: CGFloat { left.maxX + gap / 2 }

    func rect(of column: WorkspaceModel.PaneColumn) -> CGRect {
        switch column {
        case .left: left
        case .right: right ?? left
        }
    }

    func column(atX x: CGFloat) -> WorkspaceModel.PaneColumn {
        guard right != nil else { return .left }
        return x <= dividerX ? .left : .right
    }

    func fraction(forDividerX x: CGFloat) -> Double {
        let usable = size.width - gap - margin
        guard usable > 0 else { return SidebarLayout.defaultRightPaneFraction }
        let leftWidth = x - gap / 2
        return Double((usable - leftWidth) / usable)
    }
}

extension CGRect {
    ///
    func insetBy(top: CGFloat) -> CGRect {
        CGRect(x: minX, y: minY + top, width: width, height: max(0, height - top))
    }
}

struct SplitDivider: View {
    let split: SplitGeometry
    let onDrag: (Double) -> Void
    let onCommit: () -> Void

    var body: some View {
        Color.clear
            .frame(width: SplitGeometry.grabWidth)
            .contentShape(Rectangle())
            .background(ResizeCursor())
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named(SplitGeometry.space))
                    .onChanged { value in
                        onDrag(split.fraction(forDividerX: value.location.x))
                    }
                    .onEnded { value in
                        onDrag(split.fraction(forDividerX: value.location.x))
                        onCommit()
                    }
            )
    }
}

extension SplitGeometry {
    static let space = "ctx.detail.split"
}

///
private struct ResizeCursor: NSViewRepresentable {
    final class Area: NSView {
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }
    }

    func makeNSView(context _: NSViewRepresentableContext<Self>) -> Area { Area() }
    func updateNSView(_: Area, context _: NSViewRepresentableContext<Self>) {}
}

///
///
///
///
struct ColumnFocusArea: NSViewRepresentable {
    var split: SplitGeometry
    var onFocus: (WorkspaceModel.PaneColumn) -> Void

    final class Area: NSView {
        var split = SplitGeometry(size: .zero, rightFraction: nil)
        var onFocus: ((WorkspaceModel.PaneColumn) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                MainActor.assumeIsolated { self?.note(event) }
                return event
            }
        }

        private func note(_ event: NSEvent) {
            guard split.hasRight, let window, event.window === window else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return }
            onFocus?(split.column(atX: point.x))
        }

    }

    func makeNSView(context _: NSViewRepresentableContext<Self>) -> Area {
        let view = Area()
        view.split = split
        view.onFocus = onFocus
        return view
    }

    func updateNSView(_ view: Area, context _: NSViewRepresentableContext<Self>) {
        view.split = split
        view.onFocus = onFocus
    }
}
