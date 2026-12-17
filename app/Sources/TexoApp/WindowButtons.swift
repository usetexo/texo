import AppKit

///
///
@MainActor
enum WindowButtons {
    static let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    private final class BaselineX {
        let origins: [CGFloat]
        init(_ origins: [CGFloat]) { self.origins = origins }
    }

    private static let baselineXStore = NSMapTable<NSWindow, BaselineX>.weakToStrongObjects()

    private static func fallbackBaselineX() -> [CGFloat] {
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 {
            return [9, 32, 55]
        }
        return [7, 27, 47]
    }

    /// Captures and caches AppKit's unshifted natural X origins for this window's traffic lights
    /// before any horizontal offset is applied, preserving the OS's native button pitch.
    static func baselineX(for window: NSWindow) -> [CGFloat] {
        if let cached = baselineXStore.object(forKey: window) {
            return cached.origins
        }
        let buttons = buttonTypes.compactMap { window.standardWindowButton($0) }
        if buttons.count == buttonTypes.count,
           buttons.allSatisfy({ $0.frame.width > 0 && $0.frame.height > 0 })
        {
            let origins = buttons.map(\.frame.origin.x)
            let isRTL = window.windowTitlebarLayoutDirection == .rightToLeft
            let monotonic = isRTL
                ? (origins[0] > origins[1] && origins[1] > origins[2])
                : (origins[0] < origins[1] && origins[1] < origins[2])
            if monotonic {
                baselineXStore.setObject(BaselineX(origins), forKey: window)
                return origins
            }
        }
        return fallbackBaselineX()
    }

    /// Returns the window's `NSTitlebarContainerView` when present in the standard AppKit hierarchy.
    static func titlebarContainer(for window: NSWindow) -> NSView? {
        guard let host = window.standardWindowButton(.closeButton)?.superview,
              let container = host.superview,
              let theme = window.contentView?.superview,
              container !== theme,
              container.superview === theme
        else { return nil }
        return container
    }

    static func align(
        in window: NSWindow,
        to barHeight: CGFloat = AppTheme.topBarHeight,
        inset: CGFloat = MacShell.inset
    ) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        let windowHeight = window.frame.height
        guard windowHeight > 0 else { return }

        let buttons = buttonTypes.compactMap { window.standardWindowButton($0) }
        guard !buttons.isEmpty,
              buttons.allSatisfy({ $0.frame.width > 0 && $0.frame.height > 0 })
        else { return }

        // Read AppKit's natural X origins before mutating any frames.
        let naturalX = baselineX(for: window)
        let shift = max(0, inset)
        let horizontalShift = window.windowTitlebarLayoutDirection == .rightToLeft ? -shift : shift

        // Expand the titlebar container downward when inset pushes the buttons below its default
        // height so hit-testing still reaches the bottom edge of every traffic light button.
        let maxButtonHeight = buttons.map(\.frame.height).max() ?? 14
        let neededBottomFromTop = ceil(barHeight / 2 + shift + maxButtonHeight / 2)
        if let container = titlebarContainer(for: window),
           neededBottomFromTop > container.frame.height + 0.5,
           abs(container.frame.maxY - windowHeight) <= 1.0
        {
            let oldBounds = container.bounds
            let targetHeight = neededBottomFromTop + 2
            container.frame = NSRect(
                x: container.frame.origin.x,
                y: windowHeight - targetHeight,
                width: container.frame.width,
                height: targetHeight
            )
            if let host = buttons[0].superview,
               host.superview === container,
               abs(host.frame.height - oldBounds.height) <= 1.0,
               abs(host.frame.height - targetHeight) > 0.5
            {
                host.frame = container.bounds
            }
        }

        // Use `window.frame.height` rather than `contentView.frame.height`, which can lag during
        // `NSWindow.setFrame(_:display:)` before AppKit finishes updating the content subtree.
        let centerY = windowHeight - barHeight / 2 - shift
        for (index, kind) in buttonTypes.enumerated() {
            guard let button = window.standardWindowButton(kind),
                  let host = button.superview,
                  index < naturalX.count
            else { continue }
            let target = host.convert(NSPoint(x: 0, y: centerY), from: nil)
            var frame = button.frame
            let wantedY = target.y - frame.height / 2
            let wantedX = naturalX[index] + horizontalShift
            guard abs(frame.origin.y - wantedY) > 0.5 || abs(frame.origin.x - wantedX) > 0.5 else { continue }
            frame.origin.y = wantedY
            frame.origin.x = wantedX
            button.frame = frame
        }
    }
}

/// Keeps a window's standard traffic light buttons aligned across all AppKit titlebar re-layouts
/// (window resizing, `.navigationTitle` updates, focus/screen/sheet changes, fullscreen exits).
@MainActor
final class WindowButtonAlignmentController {
    private weak var window: NSWindow?
    private let barHeight: CGFloat
    private let inset: CGFloat
    private let onWindowEvent: ((NSWindow) -> Void)?
    private var windowTokens: [NSObjectProtocol] = []
    private var viewTokens: [NSObjectProtocol] = []
    private var observedViewIDs: [ObjectIdentifier] = []
    private var runLoopObserver: CFRunLoopObserver?
    private var needsAlign = false
    private var isAligning = false
    private var inFullScreenTransition = false

    private(set) var alignPassCount = 0

    init(
        barHeight: CGFloat = AppTheme.topBarHeight,
        inset: CGFloat = MacShell.inset,
        onWindowEvent: ((NSWindow) -> Void)? = nil
    ) {
        self.barHeight = barHeight
        self.inset = inset
        self.onWindowEvent = onWindowEvent
    }

    func attach(to window: NSWindow) {
        detach()
        self.window = window
        let center = NotificationCenter.default

        let layoutAndChromeEvents: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeScreenNotification,
            NSWindow.didChangeBackingPropertiesNotification,
            NSWindow.didEndSheetNotification,
        ]
        for name in layoutAndChromeEvents {
            windowTokens.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                guard let win = note.object as? NSWindow else { return }
                MainActor.assumeIsolated {
                    guard let self, self.window === win else { return }
                    if name == NSWindow.didBecomeKeyNotification, !win.styleMask.contains(.fullScreen) {
                        self.inFullScreenTransition = false
                    }
                    self.refreshObservedViews()
                    self.scheduleAlign()
                    if name == NSWindow.didResizeNotification || name == NSWindow.didBecomeKeyNotification {
                        self.onWindowEvent?(win)
                    }
                }
            })
        }

        windowTokens.append(center.addObserver(
            forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.inFullScreenTransition = true
                self?.cancelScheduledAlign()
            }
        })
        windowTokens.append(center.addObserver(
            forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.inFullScreenTransition = false
            }
        })
        windowTokens.append(center.addObserver(
            forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.inFullScreenTransition = true
                self?.cancelScheduledAlign()
            }
        })
        windowTokens.append(center.addObserver(
            forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main
        ) { [weak self] note in
            guard let win = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard let self, self.window === win else { return }
                self.inFullScreenTransition = false
                self.refreshObservedViews()
                self.alignNow()
                self.scheduleAlign()
                self.onWindowEvent?(win)
            }
        })
        windowTokens.append(center.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.detach()
            }
        })

        alignNow()
        refreshObservedViews()
        scheduleAlign()
    }

    func detach() {
        cancelScheduledAlign()
        let center = NotificationCenter.default
        windowTokens.forEach(center.removeObserver)
        windowTokens.removeAll()
        viewTokens.forEach(center.removeObserver)
        viewTokens.removeAll()
        observedViewIDs.removeAll()
        inFullScreenTransition = false
        window = nil
    }

    private func trackedViews(in window: NSWindow) -> [NSView] {
        var views: [NSView] = []
        var seen = Set<ObjectIdentifier>()
        func appendUnique(_ view: NSView?) {
            guard let view else { return }
            if seen.insert(ObjectIdentifier(view)).inserted {
                views.append(view)
            }
        }
        for kind in WindowButtons.buttonTypes {
            if let button = window.standardWindowButton(kind) {
                appendUnique(button)
                appendUnique(button.superview)
            }
        }
        appendUnique(WindowButtons.titlebarContainer(for: window))
        return views
    }

    private func refreshObservedViews() {
        guard let window else { return }
        let views = trackedViews(in: window)
        let ids = views.map(ObjectIdentifier.init)
        guard ids != observedViewIDs else { return }
        let center = NotificationCenter.default
        viewTokens.forEach(center.removeObserver)
        viewTokens.removeAll()
        observedViewIDs = ids
        for view in views {
            view.postsFrameChangedNotifications = true
            viewTokens.append(center.addObserver(
                forName: NSView.frameDidChangeNotification, object: view, queue: nil
            ) { [weak self] _ in
                guard Thread.isMainThread else { return }
                MainActor.assumeIsolated {
                    self?.handleObservedFrameChange()
                }
            })
        }
    }

    private func handleObservedFrameChange() {
        guard !isAligning, !inFullScreenTransition else { return }
        scheduleAlign()
    }

    private func scheduleAlign() {
        guard !isAligning, !inFullScreenTransition, !needsAlign else { return }
        needsAlign = true
        // Run after AppKit finishes its synchronous titlebar layout pass and before Core Animation
        // commits the frame (`2_000_000`), avoiding re-entrant `setFrame:` drops and flicker.
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            false,
            1_900_000
        ) { [weak self] observer, _ in
            if let observer {
                CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
                CFRunLoopObserverInvalidate(observer)
            }
            MainActor.assumeIsolated {
                self?.runLoopObserver = nil
                self?.flushIfNeeded()
            }
        }
        if let observer {
            runLoopObserver = observer
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.flushIfNeeded()
            }
        }
    }

    private func cancelScheduledAlign() {
        needsAlign = false
        if let observer = runLoopObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopObserverInvalidate(observer)
            runLoopObserver = nil
        }
    }

    private func flushIfNeeded() {
        guard needsAlign, !inFullScreenTransition else { return }
        cancelScheduledAlign()
        alignNow()
    }

    private func alignNow() {
        guard let window, !isAligning, !inFullScreenTransition else { return }
        isAligning = true
        defer { isAligning = false }
        alignPassCount += 1
        WindowButtons.align(in: window, to: barHeight, inset: inset)
    }
}
