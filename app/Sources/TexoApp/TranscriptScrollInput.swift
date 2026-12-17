import AppKit
import TexoCore

/// One process-local observer; it never consumes or synthesizes an event.
/// Momentum stays attached to the scroll view that received the last direct
/// input, even when the pointer moves (for example with a Magic Mouse).
@MainActor
final class TranscriptScrollInput {
    static let shared = TranscriptScrollInput()
    typealias Event = TranscriptScrollStateMachine.Event
    private struct Observer {
        weak var scroll: NSScrollView?
        let receive: (Event) -> Void
    }
    private var observers: [UUID: Observer] = [:]
    private var monitor: Any?
    private weak var momentumOwner: NSScrollView?
    private var momentumStarted = false
    private static let repeatsHitTests = ProcessInfo.processInfo.environment["TEXO_SCROLL_REHIT"] == "1"

    func add(_ scroll: NSScrollView, receive: @escaping (Event) -> Void) -> UUID {
        let id = UUID()
        observers[id] = Observer(scroll: scroll, receive: receive)
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                MainActor.assumeIsolated { self?.observe(event) }
                return event
            }
        }
        return id
    }

    func remove(_ id: UUID) {
        let removed = observers.removeValue(forKey: id)
        if let removed, removed.scroll === momentumOwner,
           !observers.values.contains(where: { $0.scroll === momentumOwner }) {
            momentumOwner = nil
            momentumStarted = false
        }
        if observers.isEmpty, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    static func input(phase: NSEvent.Phase, momentum: NSEvent.Phase) -> Event? {
        if momentum.contains(.ended) || momentum.contains(.cancelled) { return .momentumEnded }
        if momentum.contains(.began) { return .momentumBegan }
        if momentum.contains(.changed) { return .momentumChanged }
        if phase.contains(.cancelled) { return .gestureCancelled }
        if phase.contains(.ended) { return .gestureEnded }
        if phase.contains(.began) { return .gestureBegan }
        if phase.contains(.changed) || phase.contains(.stationary) { return .gestureChanged }
        return phase.isEmpty && momentum.isEmpty ? .wheel : nil
    }

    /// Shared delivery path for the local monitor and deterministic offscreen
    /// probes. Callbacks may remove observers, so iterate a snapshot.
    func deliver(_ event: Event, to scroll: NSScrollView) {
        for observer in Array(observers.values) where observer.scroll === scroll { observer.receive(event) }
    }

    private func observe(_ event: NSEvent) {
        guard let input = Self.input(phase: event.phase, momentum: event.momentumPhase) else { return }
        forward(input, in: event.window, at: event.locationInWindow, momentum: !event.momentumPhase.isEmpty)
    }

    func forward(_ input: Event, in window: NSWindow?, at point: NSPoint, momentum: Bool) {
        if !momentum {
            // This monitor sees scrolling in the sidebar and every other pane.
            // Only descend into SwiftUI's hit-test graph when an observed scroll
            // view can contain the point. Gesture start and unphased wheels need
            // exact overlay/nested-scroll routing; an established gesture keeps
            // its owner just as momentum does.
            func contains(_ scroll: NSScrollView) -> Bool {
                scroll.window === window && window != nil && !scroll.isHiddenOrHasHiddenAncestor
                    && scroll.bounds.intersection(scroll.visibleRect).contains(scroll.convert(point, from: nil))
            }
            let intersects = observers.values.contains { $0.scroll.map(contains) == true }
            let continuesOwner = switch input {
            case .gestureChanged, .gestureEnded, .gestureCancelled: true
            default: false
            }
            let continuing = !Self.repeatsHitTests && continuesOwner
            let target: NSScrollView?
            if !intersects { target = nil }
            else if continuing, let owner = momentumOwner, contains(owner) { target = owner }
            else { target = Self.target(in: window, at: point) }
            if let owner = momentumOwner, owner !== target {
                deliver(.gestureCancelled, to: owner)
                deliver(.momentumEnded, to: owner)
            }
            momentumOwner = target
            momentumStarted = false
        } else {
            if input == .momentumBegan { momentumStarted = true }
            // A new direct gesture supersedes the old momentum sequence.
            // Late changed/ended events cannot terminate that new gesture.
            guard momentumStarted else { return }
        }
        guard let owner = momentumOwner, owner.window === window else { return }
        deliver(input, to: owner)
        if input == .momentumEnded {
            momentumOwner = nil
            momentumStarted = false
        }
    }

    static func target(in window: NSWindow?, at point: NSPoint) -> NSScrollView? {
        guard let root = window?.contentView else { return nil }
        var hit = root.hitTest(root.superview?.convert(point, from: nil) ?? point)
        while let view = hit {
            if let scroll = view as? NSScrollView { return scroll }
            hit = view.superview
        }
        return nil
    }
}
