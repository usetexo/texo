import Foundation

/// Native scroll ownership. Position intent and renderer measurements belong
/// to the caller; this value only reduces inputs into ordered effects.
public struct TranscriptScrollStateMachine: Sendable {
    public enum State: CaseIterable, Equatable, Sendable { case idle, scrolling, bouncing }
    public enum Event: Equatable, Sendable {
        case gestureBegan, gestureChanged, gestureEnded, gestureCancelled
        case momentumBegan, momentumChanged, momentumEnded
        case wheel
        // AppKit live notifications also cover scrollbar dragging and old mice.
        case liveBegan, liveMoved, liveEnded
        case viewportChanged, geometryChanged
        case sample(unchanged: Bool)
        case detached
        case historyReset(hasEarlier: Bool)
        case historyRequested(UUID)
        /// Scroll-triggered pagination never retries failures or interrupts alignment.
        case historyRequestedAutomatically(UUID)
        case historyPageReceived(UUID, sequenceReady: Bool)
        /// The main panel stream may replay a page independently of a request socket.
        case historyPageOffered(UUID, sequenceReady: Bool)
        case historySequenceReady(UUID)
        case historyFailed(UUID), historyTimedOut(UUID)
        case historyAnchorCaptured(UUID, found: Bool)
        case historyApplied(UUID, hasEarlier: Bool, revision: UInt64)
        case historyLayoutReady(UUID, revision: UInt64)
        case historyRestored(UUID), historyAlignment(UUID, aligned: Bool), navigationMoved
        case jumpRequested
    }
    public enum Action: Equatable, Sendable {
        case acquire, release, cancelPositioning, beginNavigation
        case recordNavigation, recordEnd, commitPosition
        case resetSampling, startSampling, stopSampling, reconcile, detach
        case requestHistory(UUID), cancelHistoryRequest, cancelHistoryTimeout
        case captureHistoryAnchor(UUID), applyHistory(UUID), awaitHistoryLayout(UUID), restoreHistoryAnchor(UUID), cancelHistoryAnchor
    }
    public enum HistoryState: CaseIterable, Equatable, Sendable {
        case ready, requesting, waitingForSequence, waitingForIdle
        case capturingAnchor, applying, waitingForLayout, restoring, failed, exhausted
    }
    private struct History: Sendable {
        var state: HistoryState = .exhausted
        var request: UUID?
        var hasEarlier = false
        var hasAnchor = false
        var restorePending = false
        var revision: UInt64 = 0
        var aligned = false
        var stableSamples = 0
    }
    private var history = History()
    public var historyState: HistoryState { history.state }
    public var historyRequestID: UUID? { history.request }
    public var historyRevision: UInt64 { history.revision }
    public var historyLoading: Bool {
        switch history.state {
        case .requesting, .waitingForSequence, .waitingForIdle, .capturingAnchor, .applying, .waitingForLayout, .restoring: true
        case .ready, .failed, .exhausted: false
        }
    }
    /// Once a page is installed, a new explicit request may supersede its
    /// remaining viewport alignment. Geometry must not lock out pagination.
    public var historyCanRequest: Bool {
        history.hasEarlier && [.ready, .failed, .restoring].contains(history.state)
    }
    public var historyBlocksPositioning: Bool {
        history.state == .capturingAnchor || history.state == .applying || history.state == .waitingForLayout
    }
    public var historyCanFail: Bool {
        history.state == .requesting || history.state == .waitingForSequence
    }
    public func acceptsHistoryPage(_ request: UUID) -> Bool {
        history.request == request && history.state == .requesting
    }
    public var acceptsOfferedHistory: Bool { !historyLoading }

    public struct Transition: Equatable, Sendable {
        public let from: State
        public let to: State
        public let actions: [Action]
        public let historyFrom: HistoryState
        public let historyTo: HistoryState
    }

    public private(set) var state: State = .idle
    public private(set) var gestureActive = false
    public private(set) var momentumActive = false
    public private(set) var liveTracking = false
    private var sampling = false
    private var stableSamples = 0
    private var navigationPending = false
    public var active: Bool { state != .idle }
    public var tracking: Bool { gestureActive || liveTracking }
    public var hasNavigationInput: Bool { navigationPending }

    public init() {}

    public mutating func send(_ event: Event, elastic: Bool) -> Transition {
        let from = state
        let historyFrom = history.state
        var actions: [Action] = []
        var reset = false
        var commit = false
        var shouldReconcile = true

        if event == .detached {
            let wasSampling = sampling
            let savedHistory = history
            self = Self()
            history = savedHistory
            if wasSampling { actions.append(.stopSampling) }
            actions.append(.detach)
            if from != .idle { actions.append(.release) }
            if history.state == .restoring { finishHistory(&actions) }
            advanceHistory(&actions)
            return Transition(from: from, to: state, actions: actions, historyFrom: historyFrom, historyTo: history.state)
        }

        switch event {
        case .gestureBegan, .gestureChanged, .wheel:
            if event != .wheel { gestureActive = true }
            momentumActive = false
            navigationPending = true
            state = .scrolling
            actions.append(.cancelPositioning)
            if event == .gestureBegan { actions.append(.beginNavigation) }
            reset = true
        case .liveBegan:
            let alreadyTracking = tracking
            if !momentumActive {
                liveTracking = true
                navigationPending = true
                state = .scrolling
            }
            actions.append(.cancelPositioning)
            if !alreadyTracking, !momentumActive { actions.append(.beginNavigation) }
            reset = true
        case .momentumBegan, .momentumChanged:
            gestureActive = false
            liveTracking = false
            momentumActive = true
            navigationPending = from != .bouncing
            state = from == .bouncing || elastic ? .bouncing : .scrolling
            actions.append(.cancelPositioning)
            reset = true
        case .gestureEnded, .gestureCancelled:
            gestureActive = false
            liveTracking = false
            navigationPending = false
            if from != .idle {
                if elastic { state = .bouncing }
                reset = true
            }
        case .momentumEnded:
            momentumActive = false
            navigationPending = false
            if from != .idle {
                if elastic { state = .bouncing }
                reset = true
            }
        case .liveEnded:
            liveTracking = false
            gestureActive = false
            if from != .idle {
                if elastic { state = .bouncing }
                actions.append(.recordEnd)
                reset = true
            }
        case .liveMoved:
            // Geometry and spring frames cannot manufacture navigation intent.
            // A real new wheel/gesture input explicitly takes over bouncing.
            if navigationPending || tracking || from != .bouncing {
                state = !tracking && (from == .bouncing || elastic) ? .bouncing : .scrolling
                actions += [.cancelPositioning, .recordNavigation]
            }
            navigationPending = false
            reset = true
        case .viewportChanged, .geometryChanged, .sample:
            if !tracking, elastic { state = .bouncing }
            if event == .viewportChanged { reset = true }
            if case .sample(let unchanged) = event,
               active, !tracking, !momentumActive, !elastic {
                stableSamples = unchanged ? stableSamples + 1 : 0
                if stableSamples >= 2 {
                    state = .idle
                    navigationPending = false
                    commit = true
                }
            }
        case .historyReset(let hasEarlier):
            history = History(state: hasEarlier ? .ready : .exhausted, hasEarlier: hasEarlier)
            actions += [.cancelHistoryRequest, .cancelHistoryAnchor]
        case .historyRequested(let request), .historyRequestedAutomatically(let request):
            let automatic = event == .historyRequestedAutomatically(request)
            if historyCanRequest && (!automatic || (history.state == .ready && !elastic)) {
                if history.state == .restoring { finishHistory(&actions) }
                history.request = request
                history.state = .requesting
                history.hasAnchor = false
                actions.append(.requestHistory(request))
            }
        case .historyPageReceived(let request, let ready):
            if acceptsHistoryPage(request) { receiveHistory(ready: ready, actions: &actions) }
        case .historyPageOffered(let request, let ready):
            if acceptsOfferedHistory {
                history.request = request
                history.hasAnchor = false
                receiveHistory(ready: ready, actions: &actions)
            }
        case .historySequenceReady(let request):
            if history.request == request, history.state == .waitingForSequence {
                history.state = .waitingForIdle
                actions.append(.cancelHistoryTimeout)
            }
        case .historyFailed(let request), .historyTimedOut(let request):
            if history.request == request, historyCanFail {
                history.state = .failed
                history.request = nil
                actions += [.cancelHistoryRequest, .cancelHistoryAnchor]
            }
        case .historyAnchorCaptured(let request, let found):
            if history.request == request, history.state == .capturingAnchor {
                history.hasAnchor = found
                // Capture can synchronously expose native input. Never prepend
                // until that queued input has run and motion is idle again.
                history.state = .waitingForIdle
                if !active, !elastic {
                    history.state = .applying
                    actions.append(.applyHistory(request))
                }
            }
        case .historyApplied(let request, let hasEarlier, let revision):
            if history.request == request, history.state == .applying {
                history.hasEarlier = hasEarlier
                history.revision = revision
                history.state = .waitingForLayout
                actions.append(.awaitHistoryLayout(request))
            }
        case .historyLayoutReady(let request, let revision):
            if history.request == request, history.state == .waitingForLayout, revision >= history.revision {
                if history.hasAnchor {
                    history.state = .restoring
                    history.restorePending = true
                } else { finishHistory(&actions) }
            }
        case .historyAlignment(let request, let aligned):
            shouldReconcile = false
            if history.request == request, history.state == .restoring {
                history.aligned = aligned
                if !aligned { history.stableSamples = 0 }
            }
        case .historyRestored(let request):
            if history.request == request, history.state == .restoring { finishHistory(&actions) }
        case .navigationMoved, .jumpRequested:
            if history.state == .restoring { finishHistory(&actions) }
            else if history.state == .capturingAnchor || history.state == .applying || history.state == .waitingForLayout {
                history.hasAnchor = false
                actions.append(.cancelHistoryAnchor)
            }
        case .detached:
            break
        }

        // A page arrival also observes native elasticity, even if AppKit has
        // not delivered its bounds notification yet.
        if state == .idle, history.state == .waitingForIdle, elastic { state = .bouncing }

        if history.state == .restoring {
            if event == .viewportChanged {
                history.aligned = false
                history.stableSamples = 0
            }
            if case .sample(let unchanged) = event, state == .idle {
                history.stableSamples = unchanged && history.aligned ? history.stableSamples + 1 : 0
                if history.stableSamples >= 2 { finishHistory(&actions) }
            }
        }

        // Acquire once across scrolling <-> bouncing, commit before release.
        if from == .idle, active { actions.insert(.acquire, at: 0) }
        if reset {
            stableSamples = 0
            actions.append(.resetSampling)
        }
        let needsSampling = (active || history.state == .restoring) && !tracking && !momentumActive && !elastic
        if sampling != needsSampling {
            sampling = needsSampling
            if !needsSampling { stableSamples = 0 }
            actions.append(needsSampling ? .startSampling : .stopSampling)
        }
        if commit { actions.append(.commitPosition) }
        if from != .idle, state == .idle { actions.append(.release) }
        if actions.contains(.beginNavigation) {
            if history.state == .restoring { finishHistory(&actions) }
            else if history.state == .capturingAnchor || history.state == .applying || history.state == .waitingForLayout {
                history.hasAnchor = false
                actions.append(.cancelHistoryAnchor)
            }
        }
        advanceHistory(&actions)
        if shouldReconcile, state == .idle, !historyBlocksPositioning { actions.append(.reconcile) }
        return Transition(from: from, to: state, actions: actions, historyFrom: historyFrom, historyTo: history.state)
    }

    private mutating func receiveHistory(ready: Bool, actions: inout [Action]) {
        history.state = ready ? .waitingForIdle : .waitingForSequence
        if ready { actions.append(.cancelHistoryTimeout) }
    }

    private mutating func advanceHistory(_ actions: inout [Action]) {
        guard !active, let request = history.request else { return }
        if history.state == .waitingForIdle {
            history.state = .capturingAnchor
            actions.append(.captureHistoryAnchor(request))
        } else if history.state == .restoring, history.restorePending {
            history.restorePending = false
            actions.append(.restoreHistoryAnchor(request))
        }
    }

    private mutating func finishHistory(_ actions: inout [Action]) {
        history.state = history.hasEarlier ? .ready : .exhausted
        history.request = nil
        history.hasAnchor = false
        history.restorePending = false
        history.aligned = false
        history.stableSamples = 0
        actions += [.cancelHistoryRequest, .cancelHistoryAnchor]
    }
}
