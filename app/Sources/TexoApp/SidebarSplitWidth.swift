import AppKit
import Foundation

/// Sidebar width bounds and sanitization shared between the main window split view
/// and its persistence store.
enum SidebarSplitWidthMetrics {
    static let minimum: CGFloat = 240 + MacShell.sidebarExtraWidth
    static let initial: CGFloat = 264 + MacShell.sidebarExtraWidth
    static let maximum: CGFloat = 640 + MacShell.sidebarExtraWidth
    static let minimumSplitWidth: CGFloat = minimum * 2

    /// Sanitizes a persisted value from `UserDefaults`: rejects non-finite or
    /// non-positive garbage, then rounds to whole points so the Metal terminal
    /// beside `HSplitView` stays pixel-aligned and clamps to `[minimum, maximum]`.
    static func normalizePersisted(_ width: CGFloat) -> CGFloat? {
        guard width.isFinite, width > 0 else { return nil }
        return min(max(width.rounded(), minimum), maximum)
    }

    /// Sanitizes a live divider width observed from `NSSplitView`: rejects
    /// transient collapse/teardown/full-window values outside `[minimum - 1, maximum + 1]`.
    static func normalizeLive(_ width: CGFloat) -> CGFloat? {
        guard width.isFinite, width >= minimum - 1, width <= maximum + 1 else { return nil }
        return min(max(width.rounded(), minimum), maximum)
    }
}

/// Persists the user's preferred sidebar width in `UserDefaults` (per app bundle
/// domain, disabled during `TEXO_PROBE` / `TEXO_SMOKE` runs).
@MainActor
final class SidebarWidthStore {
    static let defaultKey = "sidebarWidth"
    static let defaultDebounce: TimeInterval = 0.15
    static let shared = makeShared()

    static func makeShared(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        standard: () -> UserDefaults = { UserDefaults.standard }
    ) -> SidebarWidthStore {
        if environment["TEXO_PROBE"] != nil || environment["TEXO_SMOKE"] != nil {
            return SidebarWidthStore(defaults: nil)
        }
        return SidebarWidthStore(defaults: standard())
    }

    private let defaults: UserDefaults?
    private let key: String
    private let debounce: TimeInterval
    private var pendingWidth: CGFloat?
    private var pendingWork: DispatchWorkItem?
    private var lastWrittenWidth: CGFloat?

    init(
        defaults: UserDefaults?,
        key: String = SidebarWidthStore.defaultKey,
        debounce: TimeInterval = SidebarWidthStore.defaultDebounce
    ) {
        self.defaults = defaults
        self.key = key
        self.debounce = debounce
    }

    var preferredWidth: CGFloat {
        guard let defaults else { return SidebarSplitWidthMetrics.initial }
        if let pendingWidth { return pendingWidth }
        guard let raw = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(raw) != CFBooleanGetTypeID()
        else {
            return SidebarSplitWidthMetrics.initial
        }
        return SidebarSplitWidthMetrics.normalizePersisted(CGFloat(raw.doubleValue))
            ?? SidebarSplitWidthMetrics.initial
    }

    func recordLiveWidth(_ rawWidth: CGFloat) {
        guard defaults != nil,
              let width = SidebarSplitWidthMetrics.normalizeLive(rawWidth)
        else { return }
        if pendingWidth == width { return }
        if pendingWidth == nil && lastWrittenWidth == width { return }

        pendingWidth = width
        pendingWork?.cancel()
        pendingWork = nil

        if debounce <= 0 {
            flush()
            return
        }

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flush()
            }
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: work)
    }

    func flush() {
        pendingWork?.cancel()
        pendingWork = nil
        guard let defaults, let width = pendingWidth else { return }
        pendingWidth = nil
        guard lastWrittenWidth != width else { return }
        defaults.set(Double(width), forKey: key)
        lastWrittenWidth = width
    }
}

/// Restores the saved sidebar width on first layout of a main window split view
/// and records subsequent user divider drags without overwriting on window resizes.
@MainActor
final class SidebarSplitWidthController {
    private let store: SidebarWidthStore
    private weak var split: NSSplitView?
    private var tokens: [NSObjectProtocol] = []
    private var scheduled = false
    private var isApplying = false
    private var isObserving = false
    private var lastSplitWidth: CGFloat?
    private var lastSidebarWidth: CGFloat?

    init(store: SidebarWidthStore = .shared) {
        self.store = store
    }

    func attachIfReady(to split: NSSplitView) {
        guard split.window != nil else { return }
        if self.split === split && (scheduled || isObserving) { return }
        guard split.arrangedSubviews.count >= 2,
              split.bounds.width >= SidebarSplitWidthMetrics.minimumSplitWidth
        else { return }

        if self.split != nil && self.split !== split {
            detach()
        }

        self.split = split
        scheduled = true
        let expectedSplitID = ObjectIdentifier(split)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      let split = self.split,
                      ObjectIdentifier(split) == expectedSplitID
                else { return }
                self.applyInitialPosition(to: split)
            }
        }
    }

    func detach() {
        store.flush()
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens.removeAll()
        split = nil
        scheduled = false
        isApplying = false
        isObserving = false
        lastSplitWidth = nil
        lastSidebarWidth = nil
    }

    private func applyInitialPosition(to split: NSSplitView) {
        guard scheduled,
              self.split === split,
              let window = split.window,
              split.arrangedSubviews.count >= 2,
              split.bounds.width >= SidebarSplitWidthMetrics.minimumSplitWidth
        else {
            scheduled = false
            return
        }
        scheduled = false
        let target = store.preferredWidth
        // Never set holdingPriority here: SwiftUI's HSplitView NSSplitView asserts on it.
        // Force layout before attaching resize observers so narrow-window clamping does
        // not overwrite the persisted preferred width.
        isApplying = true
        split.setPosition(target, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        isApplying = false

        lastSplitWidth = split.bounds.width
        lastSidebarWidth = split.arrangedSubviews[0].frame.width
        startObserving(split: split, window: window)
    }

    private func startObserving(split: NSSplitView, window: NSWindow) {
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens.removeAll()
        isObserving = true

        tokens.append(NotificationCenter.default.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification,
            object: split,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let current = self.split else { return }
                self.handleSplitResize(current)
            }
        })

        tokens.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.detach()
            }
        })

        tokens.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.store.flush()
            }
        })
    }

    private func handleSplitResize(_ split: NSSplitView) {
        guard isObserving,
              !isApplying,
              self.split === split,
              let window = split.window,
              split.arrangedSubviews.count >= 2
        else { return }

        let pane = split.arrangedSubviews[0]
        let detail = split.arrangedSubviews[1]
        guard !pane.isHidden, !split.isSubviewCollapsed(pane),
              !detail.isHidden, !split.isSubviewCollapsed(detail)
        else { return }

        let splitWidth = split.bounds.width
        let sidebarWidth = pane.frame.width
        // Ignore intermediate notifications emitted while split bounds have updated
        // before arranged subviews finish resizing (otherwise the next settled pass
        // looks like a user divider drag at the new split width).
        let settledWidth = sidebarWidth + split.dividerThickness + detail.frame.width
        guard abs(settledWidth - splitWidth) < 2.0 else { return }

        guard let previousSplitWidth = lastSplitWidth,
              let previousSidebarWidth = lastSidebarWidth
        else {
            lastSplitWidth = splitWidth
            lastSidebarWidth = sidebarWidth
            return
        }

        if window.inLiveResize || abs(splitWidth - previousSplitWidth) >= 0.5 {
            lastSplitWidth = splitWidth
            lastSidebarWidth = sidebarWidth
            return
        }

        // Preserve previousSidebarWidth until delta >= 0.5pt so sub-point Retina
        // drags accumulate instead of silently drifting unsaved.
        guard abs(sidebarWidth - previousSidebarWidth) >= 0.5 else { return }

        lastSplitWidth = splitWidth
        lastSidebarWidth = sidebarWidth
        store.recordLiveWidth(sidebarWidth)
    }
}
