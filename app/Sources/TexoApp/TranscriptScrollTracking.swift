import AppKit
import CEFBridge
import TexoCore
import SwiftUI

/// Actual content tail supplied by the native list or a mounted layout marker.
@MainActor
final class TranscriptBottomEdge {
    weak var marker: NSView?
    weak var nativeGeometry: (any TranscriptViewportGeometry)?
    var onGeometryChange: (() -> Void)?

    func endY(in scroll: NSScrollView) -> CGFloat? {
        if let nativeGeometry { return nativeGeometry.endY(in: scroll) }
        guard let marker, marker.enclosingScrollView === scroll, marker.window != nil,
              scroll.documentView != nil else { return nil }
        let end = marker.convert(marker.bounds, to: scroll.contentView).maxY
        let document = scroll.contentView.documentRect
        // Lazy rows can retain a mounted marker after image sizing changes the
        // stack's estimated extent. Its old coordinate is not a realized tail:
        // clamping a native jump to that extent can land in an empty region.
        // Report it as unmeasured so the existing lazy realization path runs.
        guard end.isFinite, end >= document.minY - 2, end <= document.maxY + 2 else { return nil }
        return end
    }

    func isVisible(in scroll: NSScrollView) -> Bool {
        guard let end = endY(in: scroll) else { return false }
        return end <= scroll.contentView.bounds.maxY + 2
    }
}

struct TranscriptBottomMarker: NSViewRepresentable {
    let edge: TranscriptBottomEdge

    typealias Marker = TranscriptLayoutMarker

    func makeNSView(context: NSViewRepresentableContext<Self>) -> Marker {
        let view = Marker()
        if edge.marker?.window == nil { edge.marker = view }
        view.onGeometryChange = { [weak view, weak edge] in
            guard let view, let edge else { return }
            if view.window != nil { edge.marker = view }
            else if edge.marker === view { edge.marker = nil }
            edge.onGeometryChange?()
        }
        return view
    }

    func updateNSView(_ view: Marker, context: NSViewRepresentableContext<Self>) {
        if view.window != nil || edge.marker?.window == nil { edge.marker = view }
    }
}

/// Start with two viewports of lead. For fast flings, look ahead by 400 ms,
/// capped at four viewports. Only consecutive upward wheel events supply speed.
struct TranscriptHistoryPrefetch {
    private var previous: (distance: CGFloat, time: TimeInterval)?

    mutating func reset() { previous = nil }

    mutating func shouldRequest(distance: CGFloat, viewport: CGFloat, timestamp: TimeInterval?) -> Bool {
        var lead = max(240, 2 * viewport)
        if let timestamp {
            if let previous, timestamp > previous.time {
                let speed = (previous.distance - distance) / (timestamp - previous.time)
                lead = max(lead, min(4 * viewport, speed * 0.4))
            }
            previous = (distance, timestamp)
        } else { reset() }
        return distance >= 0 && distance <= lead
    }
}

/// One owner for following, reading, restoration, and native scroll interaction.
/// All renderer geometry is expressed in clip coordinates. A missing lazy
/// measurement is never replaced with an estimated document extent.
@MainActor
final class TranscriptScrollController {
    private enum Position {
        case following
        case requestedEnd
        case reading(TranscriptViewportAnchor?, CGFloat)
    }

    private typealias Interaction = TranscriptScrollStateMachine
    private struct SettlementGeometry: Equatable {
        let bounds: NSRect
        let document: NSRect
        let end: CGFloat?
        let anchor: CGFloat?
    }

    private struct EndRealizationGeometry: Equatable {
        let document: NSRect
        let viewport: NSSize
    }

    private let model: any TranscriptScrollSubject
    private let atBottom: () -> Bool
    private let onUserScroll: () -> Void
    var captureAnchor: () -> TranscriptViewportAnchor? = { nil }
    var canCaptureFallbackAnchor: () -> Bool = { true }
    /// Async row sizing must finish before visible geometry can end reading.
    var canConfirmVisibleTail: () -> Bool = { true }
    var anchorY: (TranscriptViewportAnchor) -> CGFloat? = { _ in nil }
    var anchorExists: (UInt64) -> Bool = { _ in true }
    var revealAnchor: (TranscriptViewportAnchor) -> Void = { _ in }
    var endY: () -> CGFloat? = { nil }
    var revealEnd: () -> Void = {}
    /// Keep an explicit opening request pending until replay has a measured tail.
    var hasMessages: () -> Bool = { true }
    /// Native lists explicitly commit row-layout transactions. Their internal
    /// cell frames are not independent requests to reposition the transcript.
    var usesLayoutTransactions = false

    private weak var scroll: NSScrollView?
    private var tokens: [NSObjectProtocol] = []
    private var pending: DispatchWorkItem?
    private var position: Position
    private var lastY: CGFloat = 0
    private var movement: CGFloat = 0
    private var historyPrefetch = TranscriptHistoryPrefetch()
    private var inputBottom: CGFloat?
    private var interaction: Interaction { model.scrollSession.machine }
    private var scrollBinding: UUID?
    private var preparedHistoryAnchor: TranscriptViewportAnchor?
    private var renderedRevision: UInt64?
    var interactionState: TranscriptScrollStateMachine.State { interaction.state }
    private var interactionActive: Bool { interaction.active }
    private var inputToken: UUID?
    private var settlementTimer: Timer?
    private var settledGeometry: SettlementGeometry?
    private var reachedEnd = false
    private var revealRequested = true
    private var lastJump: Int
    private var recordedOffset: CGFloat?
    private var awaitingEndMeasurement: EndRealizationGeometry?
    private var reconciling = false
    private var layoutTransaction = false
    var isRestoring: Bool { interaction.historyState == .restoring }

    init(model: any TranscriptScrollSubject, atBottom: @escaping () -> Bool,
         onUserScroll: @escaping () -> Void = {}) {
        self.model = model
        let publishOwnership = model.scrollSession.ownershipChanged ?? { [weak model] in model?.setScrollInteraction(active: $0) }
        model.scrollSession.ownershipChanged = { active in
            CTXChromium.setTranscriptScrollActive(active)
            AgentProseTextView.isActivelyScrolling = active
            publishOwnership(active)
        }
        self.atBottom = atBottom
        self.onUserScroll = onUserScroll
        lastJump = model.jumpTicket
        recordedOffset = model.scrollOffset
        position = model.scrollOffset.map { .reading(model.viewportAnchor, $0) } ?? .requestedEnd
    }

    func watch(_ scroll: NSScrollView) {
        stop()
        self.scroll = scroll
        scrollBinding = model.scrollSession.bindView(elastic: { [weak self] in self?.location.elastic ?? false },
            effect: { [weak self] in self?.execute($0) })
        position = model.scrollOffset.map { .reading(model.viewportAnchor, $0) } ?? .requestedEnd
        revealRequested = true
        // Bounce policy belongs to the hosting View; only coordinate motion here.
        lastY = location.y
        inputToken = TranscriptScrollInput.shared.add(scroll) { [weak self] in self?.send($0) }
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        scroll.documentView?.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ object: AnyObject?, _ action: @escaping @MainActor (TranscriptScrollController) -> Void) {
            tokens.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            })
        }
        observe(NSView.boundsDidChangeNotification, scroll.contentView) { controller in
            let y = controller.location.y
            if controller.layoutTransaction {
                controller.lastY = y
                controller.movement = 0
                return
            }
            if abs(y - controller.lastY) > 0.5 {
                controller.movement = y - controller.lastY
                controller.lastY = y
            }
            // This event already observes geometry and resets settlement.
            controller.send(.viewportChanged)
        }
        observe(NSView.frameDidChangeNotification, scroll.contentView) { $0.geometryChanged() }
        // Row hosts can move while the total document height stays unchanged.
        if !usesLayoutTransactions { tokens.append(center.addObserver(forName: NSView.frameDidChangeNotification,
            object: nil, queue: .main) { [weak self] notification in
            guard let view = notification.object as? NSView else { return }
            MainActor.assumeIsolated {
                guard let self, let document = self.scroll?.documentView,
                      view === document || view.isDescendant(of: document) else { return }
                self.geometryChanged()
            }
        }) }
        observe(NSScrollView.willStartLiveScrollNotification, scroll) { controller in
            controller.send(.liveBegan)
        }
        observe(NSScrollView.didLiveScrollNotification, scroll) { $0.userMoved() }
        observe(NSScrollView.didEndLiveScrollNotification, scroll) { controller in
            // A tracking loop may bypass the application-local monitor.
            if let event = NSApp.currentEvent, event.type == .scrollWheel,
               event.window === controller.scroll?.window,
               let input = TranscriptScrollInput.input(phase: event.phase, momentum: event.momentumPhase),
               [.gestureEnded, .gestureCancelled, .momentumEnded].contains(input) { controller.send(input) }
            controller.send(.liveEnded)
        }
        geometryChanged()
    }

    private var location: (y: CGFloat, elastic: Bool, bottom: CGFloat) {
        guard let scroll else { return (0, false, 0) }
        let bounds = scroll.contentView.bounds
        let document = scroll.contentView.documentRect
        let bottom = max(document.minY, document.maxY - bounds.height)
        let y = min(max(bounds.minY, document.minY), bottom)
        return (y, abs(bounds.minY - y) > 0.5, bottom)
    }

    /// Native and model events share one reducer and run-to-completion queue.
    private func send(_ event: Interaction.Event) {
        guard let scrollBinding, scroll?.window != nil else { return }
        if usesLayoutTransactions {
            switch event {
            case .gestureBegan, .gestureChanged, .momentumBegan, .momentumChanged, .wheel:
                // Realizing native rows may change the extent synchronously
                // inside AppKit's input handling, before didLiveScroll arrives.
                inputBottom = location.bottom
            case .liveBegan:
                if inputBottom == nil { inputBottom = location.bottom }
            case .gestureEnded, .gestureCancelled, .momentumEnded, .liveEnded:
                inputBottom = nil
            default: break
            }
        }
        model.scrollSession.send(event, owner: scrollBinding)
    }

    private func execute(_ action: Interaction.Action) {
        switch action {
        case .captureHistoryAnchor(let request):
            let anchor = model.scrollOffset != nil && scroll?.window != nil ? captureAnchor() : nil
            preparedHistoryAnchor = anchor.flatMap { anchorExists($0.id) ? $0 : nil }
            if let preparedHistoryAnchor { model.viewportAnchor = preparedHistoryAnchor }
            model.scrollSession.send(.historyAnchorCaptured(request, found: preparedHistoryAnchor != nil))
        case .awaitHistoryLayout(let request):
            if let renderedRevision {
                model.scrollSession.send(.historyLayoutReady(request, revision: renderedRevision))
            }
        case .restoreHistoryAnchor(let request):
            if let anchor = preparedHistoryAnchor ?? model.viewportAnchor { restore(anchor) }
            else { model.scrollSession.send(.historyRestored(request)) }
        case .cancelHistoryAnchor:
            preparedHistoryAnchor = nil
        case .requestHistory, .cancelHistoryRequest, .cancelHistoryTimeout, .applyHistory:
            break // The ViewModel executes transport/data effects.
        case .acquire, .release: break // The session publishes ownership to the ViewModel.
        case .cancelPositioning:
            pending?.cancel()
            pending = nil
        case .beginNavigation:
            historyPrefetch.reset()
            lastJump = model.jumpTicket
            reachedEnd = false
            movement = 0
            onUserScroll()
        case .recordNavigation: recordNavigation()
        case .recordEnd:
            movement = 0
            recordUserPosition(preservingReadingAnchor: true)
        case .commitPosition:
            // Commit intent before releasing buffered streaming/history.
            if reachedEnd {
                if case .reading = position { position = .following }
                revealRequested = true
                reachedEnd = false
            }
        case .resetSampling: settledGeometry = nil
        case .startSampling: startSettlementProbe()
        case .stopSampling: cancelSettlementProbe()
        case .reconcile: scheduleReconciliation()
        case .detach:
            historyPrefetch.reset()
            pending?.cancel()
            pending = nil
            awaitingEndMeasurement = nil
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens.removeAll()
            if let inputToken { TranscriptScrollInput.shared.remove(inputToken) }
            inputToken = nil
            scroll = nil
            reachedEnd = false
            inputBottom = nil
        }
    }

    private func cancelSettlementProbe() {
        settlementTimer?.invalidate()
        settlementTimer = nil
        settledGeometry = nil
    }

    private var settlementGeometry: SettlementGeometry? {
        guard let scroll, scroll.window != nil else { return nil }
        let anchor: CGFloat?
        if isRestoring, case .reading(let current?, _) = position { anchor = anchorY(current) }
        else { anchor = nil }
        return SettlementGeometry(bounds: scroll.contentView.bounds,
                                  document: scroll.contentView.documentRect, end: endY(), anchor: anchor)
    }

    private func startSettlementProbe() {
        settledGeometry = settlementGeometry
        // Observe quiescence only after native geometry is back in range.
        // There is no timeout forcing a still-moving spring to relinquish it.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.checkSettlement() }
        }
        settlementTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func checkSettlement() {
        guard let geometry = settlementGeometry else { stop(); return }
        let unchanged: Bool
        if isRestoring, !interactionActive {
            // Live output below the reader must not keep history loading forever.
            // Stability concerns this viewport and its anchor, not the distant tail.
            unchanged = geometry.anchor != nil && geometry.anchor == settledGeometry?.anchor
                && geometry.bounds == settledGeometry?.bounds
        } else { unchanged = geometry == settledGeometry }
        settledGeometry = geometry
        send(.sample(unchanged: unchanged))
    }

    private func userMoved() {
        guard !layoutTransaction, let scroll, scroll.window != nil else { return }
        let nativeInput = NSApp.currentEvent?.type == .scrollWheel && NSApp.currentEvent?.window === scroll.window
        if usesLayoutTransactions, !interaction.hasNavigationInput, !interaction.tracking, !nativeInput {
            // NSTableView can emit live-scroll notifications while correcting
            // row metrics. Only actual input may replace a reading/follow intent.
            movement = 0
            geometryChanged()
            return
        }
        if isRestoring, !interaction.tracking, !interaction.hasNavigationInput,
           NSApp.currentEvent?.type != .scrollWheel {
            movement = 0
            geometryChanged()
            return
        }
        // Only native navigation toward earlier messages may prefetch. Layout,
        // anchor restoration and initial mounting must never drain history.
        let navigating = nativeInput || interaction.hasNavigationInput || interaction.tracking
        let upward = nativeInput ? (NSApp.currentEvent?.scrollingDeltaY ?? 0) > 0 : movement < -0.5
        let point = location
        send(.liveMoved)
        movement = 0
        guard navigating, upward, !point.elastic, interaction.historyState == .ready else {
            historyPrefetch.reset()
            return
        }
        let clip = scroll.contentView
        if historyPrefetch.shouldRequest(distance: point.y - clip.documentRect.minY,
                                         viewport: clip.bounds.height,
                                         timestamp: nativeInput ? NSApp.currentEvent?.timestamp : nil) {
            send(.historyRequestedAutomatically(UUID()))
        }
    }

    private func recordNavigation() {
        guard let scroll else { return }
        let point = location
        let event = NSApp.currentEvent
        let movingAway = event?.type == .scrollWheel && event?.window === scroll.window
            ? (event?.scrollingDeltaY ?? 0) > 0
            : movement < -0.5 && !point.elastic
        let moved = abs(movement) > 0.5
        if movingAway { reachedEnd = false }
        let arrivalBottom = min(point.bottom, inputBottom ?? point.bottom)
        if !movingAway, point.y >= arrivalBottom - 2 { reachedEnd = true }
        inputBottom = nil
        movement = 0
        if moved || movingAway, case .requestedEnd = position {
            position = .following
            revealRequested = false
        }
        if moved {
            model.scrollSession.send(.navigationMoved)
            lastJump = model.jumpTicket
            revealRequested = false
            onUserScroll()
        }
        recordUserPosition()
    }

    private func recordUserPosition(preservingReadingAnchor: Bool = false) {
        guard scroll?.window != nil else { return }
        // Only a subsequent navigation input can cancel an explicit request;
        // gesture-end bookkeeping must not turn it back into reading intent.
        if case .requestedEnd = position { return }
        // End notifications are bookkeeping, not navigation. A delayed row
        // resize may have moved a different message under the unchanged clip.
        // Retain the input's anchor so reconciliation restores that content.
        if preservingReadingAnchor, case .reading(.some, _) = position { return }
        if atBottom() {
            position = .following
            park(at: nil)
            model.markSeen()
        } else {
            let anchor = captureAnchor()
            position = .reading(anchor, location.y)
            park(at: location.y)
            model.viewportAnchor = anchor
        }
    }

    /// Model updates and native geometry notifications join the same layout pass.
    func contentChanged(revision: UInt64? = nil) {
        if let revision {
            renderedRevision = revision
            if interaction.historyState == .waitingForLayout, let request = interaction.historyRequestID {
                model.scrollSession.send(.historyLayoutReady(request, revision: revision))
            }
        }
        awaitingEndMeasurement = nil
        synchronizeIntent()
        geometryChanged()
    }

    private func synchronizeIntent() {
        if model.jumpTicket != lastJump {
            lastJump = model.jumpTicket
            recordedOffset = model.scrollOffset
            followEnd()
        } else if model.scrollOffset != recordedOffset {
            recordedOffset = model.scrollOffset
            if let y = model.scrollOffset {
                position = .reading(model.viewportAnchor ?? captureAnchor(), y)
            } else {
                followEnd()
            }
        }
        if case .reading(let anchor?, _) = position, !anchorExists(anchor.id) {
            let replacement = captureAnchor().flatMap { anchorExists($0.id) ? $0 : nil }
            position = .reading(replacement, location.y)
            model.viewportAnchor = replacement
            finishRestoration()
        }
    }

    func followEnd() {
        position = .requestedEnd
        finishRestoration()
        revealRequested = true
        geometryChanged()
    }

    private func restore(_ anchor: TranscriptViewportAnchor) {
        position = .reading(anchor, model.scrollOffset ?? location.y)
        model.viewportAnchor = anchor
        revealRequested = true
        geometryChanged()
    }

    private func finishRestoration() {
        if isRestoring, let request = interaction.historyRequestID {
            model.scrollSession.send(.historyRestored(request))
        }
    }

    func preserveReadingPosition() {
        guard let anchor = captureAnchor() else { return }
        park(at: location.y)
        model.viewportAnchor = anchor
        position = .reading(anchor, location.y)
    }

    func geometryChanged() {
        guard !layoutTransaction else { return }
        send(.geometryChanged)
    }

    var pinnedAnchorID: UInt64? {
        if case .reading(let anchor?, _) = position { return anchor.id }
        return nil
    }

    var isInteractionActive: Bool { interactionActive }

    var allowsInlineAnchorCompensation: Bool {
        guard !isRestoring else { return false }
        switch position {
        case .reading(let anchor, _): return anchor != nil || interactionActive
        case .following, .requestedEnd: return interactionActive && !atBottom()
        }
    }

    func didCompensateLayoutTransaction(deltaY: CGFloat) {
        guard abs(deltaY) > 0.01 else { return }
        lastY = location.y
        if case .reading(let current, let fallback) = position {
            position = .reading(current, fallback + deltaY)
            park(at: location.y)
        }
    }

    /// Commit data, native row metrics and the saved position as one operation,
    /// before publishing the renderer revision. No SwiftUI scroll proxy runs in
    /// parallel with this transaction. Native input still owns an active gesture.
    func performLayoutTransaction(_ mutation: () -> Void, revision: UInt64? = nil) {
        if layoutTransaction, revision == nil {
            // The enclosing layout commit already owns positioning for this resize.
            mutation()
            return
        }
        pending?.cancel()
        pending = nil
        layoutTransaction = true
        synchronizeIntent()
        mutation()
        layoutTransaction = false
        if !interactionActive { reconcile() }
        contentChanged(revision: revision)
    }

    private func scheduleReconciliation() {
        guard scroll?.window != nil, pending == nil, !interactionActive, !interaction.historyBlocksPositioning, !reconciling, !layoutTransaction else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.reconcile()
        }
        pending = work
        DispatchQueue.main.async(execute: work)
    }

    private func reconcile() {
        guard let scroll, scroll.window != nil, !interactionActive, !interaction.historyBlocksPositioning, !reconciling, !layoutTransaction else { return }
        reconciling = true
        defer { reconciling = false }
        synchronizeIntent()
        scroll.documentView?.layoutSubtreeIfNeeded()
        switch position {
        case .following, .requestedEnd:
            var measuredEnd = endY()
            let geometry = EndRealizationGeometry(document: scroll.contentView.documentRect,
                                                  viewport: scroll.contentView.bounds.size)
            // SwiftUI only realizes an unmeasured tail. Reissuing scrollTo
            // after a manual arrival can use a stale lazy target and briefly
            // pull the viewport away before the native owner corrects it.
            // The keeper may mount before SwiftUI registers its lazy target.
            // Retry after actual layout changes even without new messages;
            // repeated notifications for identical geometry must not spin.
            let needsRealization = measuredEnd == nil && (revealRequested || awaitingEndMeasurement != geometry)
            revealRequested = false
            if needsRealization {
                awaitingEndMeasurement = geometry
                revealEnd()
                scroll.documentView?.layoutSubtreeIfNeeded()
                measuredEnd = endY()
            }
            guard let end = measuredEnd else { return }
            awaitingEndMeasurement = nil
            let y = end - scroll.contentView.bounds.height
            // Keep the same tolerance as tail visibility. Correcting an already
            // visible edge can turn native one-point layout differences into a
            // reverse step at every gesture handoff.
            if abs(end - scroll.contentView.bounds.maxY) >= 2 { apply(y) }
            if atBottom() {
                if case .requestedEnd = position, hasMessages(), canConfirmVisibleTail() {
                    position = .following
                }
                park(at: nil)
                model.markSeen()
            }
        case .reading(let anchor, let fallback):
            if let anchor {
                // A measured row already has a native destination. SwiftUI's
                // asynchronous scrollTo(.top) would overwrite the restored
                // within-row offset after we reported completion.
                if anchorY(anchor) == nil {
                    revealRequested = false
                    revealAnchor(anchor)
                    scroll.documentView?.layoutSubtreeIfNeeded()
                }
                revealRequested = false
                if let y = anchorY(anchor) {
                    apply(y - anchor.offset)
                    park(at: location.y)
                    model.viewportAnchor = anchor
                    if isRestoring, let request = interaction.historyRequestID {
                        model.scrollSession.send(.historyAlignment(request,
                            aligned: abs(y - scroll.contentView.bounds.minY - anchor.offset) < 1))
                    }
                }
            } else {
                if revealRequested {
                    revealRequested = false
                    revealEnd()
                    scroll.documentView?.layoutSubtreeIfNeeded()
                }
                let target = apply(fallback)
                // Never turn an initially unmeasured/clamped origin into the
                // saved reading anchor. Wait for native layout to reach it.
                if abs(target - fallback) < 1 {
                    park(at: location.y)
                    if canCaptureFallbackAnchor(), let measured = captureAnchor(), anchorExists(measured.id),
                       measured.offset < scroll.contentView.bounds.height {
                        model.viewportAnchor = measured
                        position = .reading(measured, location.y)
                    }
                }
            }
            // Collapsing activity, resizing the viewport, or restoring a short
            // transcript can expose the actual tail without a scroll gesture.
            // Recheck after restoring the anchor so estimated/clamped geometry
            // cannot clear unread content before the saved position is applied.
            if !isRestoring, canConfirmVisibleTail(), atBottom() {
                position = .following
                park(at: nil)
                model.markSeen()
            }
        }
    }

    @discardableResult
    private func apply(_ y: CGFloat) -> CGFloat {
        guard let scroll else { return 0 }
        let document = scroll.contentView.documentRect
        let target = min(max(y, document.minY), max(document.minY, document.maxY - scroll.contentView.bounds.height))
        guard abs(scroll.contentView.bounds.minY - target) > 0.5 else { return target }
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: target))
        scroll.reflectScrolledClipView(scroll.contentView)
        movement = 0
        lastY = location.y
        return target
    }

    private func park(at y: CGFloat?) {
        model.park(at: y)
        recordedOffset = y
    }

    func stop() {
        AgentProseTextView.isActivelyScrolling = false
        guard let scrollBinding else { return }
        self.scrollBinding = nil
        model.scrollSession.unbindView(scrollBinding)
    }
}

final class TranscriptNativeScrollView: NSScrollView {
    var onWindowChanged: (() -> Void)?
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); onWindowChanged?() }
}

struct TranscriptViewportAnchor: Equatable {
    let id: UInt64
    var character: Int = 0
    let offset: CGFloat
}

/// Emits actual layout changes, including delayed row/image sizing.
final class TranscriptLayoutMarker: NSView {
    var onGeometryChange: (() -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); onGeometryChange?() }
    override func setFrameOrigin(_ origin: NSPoint) {
        let changed = frame.origin != origin
        super.setFrameOrigin(origin)
        if changed { onGeometryChange?() }
    }
    override func setFrameSize(_ size: NSSize) {
        let changed = frame.size != size
        super.setFrameSize(size)
        if changed { onGeometryChange?() }
    }
    private func observeRowHosts() {
        var view: NSView? = self
        while let current = view, !(current is NSClipView) {
            current.postsFrameChangedNotifications = true
            view = current.superview
        }
        onGeometryChange?()
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); observeRowHosts() }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); observeRowHosts() }
}
