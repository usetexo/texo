import AppKit

///
///
@MainActor
final class AnchoredCard: NSObject {
    final class Panel: NSPanel {
        var onCancel: (() -> Void)?
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        override func cancelOperation(_ sender: Any?) { onCancel?() }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { onCancel?() } else { super.keyDown(with: event) }
        }
    }

    final class Root: NativeSurfaceView {
        static let cornerRadius: CGFloat = 12
        private let plate: MacGlassPlate? = MacShell.glass ? MacGlassPlate(cornerRadius: Root.cornerRadius) : nil

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            if let plate {
                fillColor = .clear
                borderWidth = 0
                addSubview(plate)
            } else {
                fillColor = NSColor(AppTheme.floatingCard)
                borderColor = NSColor(AppTheme.floatingCardEdge)
                borderWidth = 1
            }
            cornerRadius = Self.cornerRadius
            layer?.masksToBounds = true
        }

        override func layout() {
            super.layout()
            plate?.frame = bounds
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        private(set) var content: NSView?

        func setContent(_ view: NSView) {
            content?.removeFromSuperview()
            content = view
            view.frame.origin = .zero
            addSubview(view)
        }
    }

    var gap: CGFloat = 8
    var onClose: (() -> Void)?
    private(set) var panel: Panel?
    private weak var anchor: NSView?
    private weak var parent: NSWindow?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    var isShown: Bool { panel?.isVisible == true }

    func show(_ controller: NSViewController, size: NSSize, anchor: NSView, activate: Bool = true) {
        close()
        guard let parent = anchor.window else { return }
        let panel = Panel(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        panel.contentViewController = controller
        panel.setContentSize(size)
        panel.onCancel = { [weak self] in self?.close() }
        self.panel = panel
        self.anchor = anchor
        self.parent = parent
        place()
        parent.addChildWindow(panel, ordered: .above)
        if activate { panel.makeKeyAndOrderFront(nil) } else { panel.orderFront(nil) }
        watch(panel: panel, parent: parent)
    }

    func resize(to size: NSSize) {
        guard let panel, panel.frame.size != size else { return }
        panel.setContentSize(size)
        place()
    }

    func close() {
        guard let panel else { return }
        self.panel = nil
        let restoreKey = panel.isKeyWindow
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentViewController = nil
        if restoreKey, let parent, parent.isVisible { parent.makeKey() }
        onClose?()
    }

    static func frame(for size: NSSize, anchor a: NSRect, gap: CGFloat, screen: NSRect) -> NSRect {
        var x = a.maxX - size.width
        x = min(max(x, screen.minX + 8), screen.maxX - 8 - size.width)
        var y = a.maxY + gap
        if y + size.height > screen.maxY - 4 { y = a.minY - gap - size.height }
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func place() {
        guard let panel else { return }
        guard let anchor, let window = anchor.window else { close(); return }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? .infinite
        panel.setFrame(Self.frame(for: panel.frame.size, anchor: rect, gap: gap, screen: screen), display: true)
        panel.invalidateShadow()
    }

    private func watch(panel: Panel, parent: NSWindow) {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, let current = self.panel else { return event }
            if event.window === current { return event }
            if let anchor = self.anchor, event.window === anchor.window,
               anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil)) {
                self.close()
                return nil
            }
            self.close()
            return event
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel === panel, NSApp.keyWindow !== panel else { return }
                if NSApp.keyWindow != nil || !NSApp.isActive { self.close() }
            }
        })
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
        observers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: parent, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        })
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: parent, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
    }
}
