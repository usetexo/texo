import Foundation

/// One reducer and run-to-completion queue for motion and history. Effects are
/// bound by MVVM owners; this type knows neither native views nor transports.
@MainActor
public final class TranscriptScrollSession {
    public typealias Machine = TranscriptScrollStateMachine
    private enum Input {
        case event(Machine.Event, UUID?)
        case bind(UUID, () -> Bool, (Machine.Action) -> Void)
        case unbind(UUID)
    }
    public private(set) var machine = Machine()
    public var modelEffect: ((Machine.Action) -> Void)?
    public var ownershipChanged: ((Bool) -> Void)?
    public var historyChanged: (() -> Void)?
    private var owner: UUID?
    private var viewEffect: ((Machine.Action) -> Void)?
    private var elastic: (() -> Bool)?
    private var queue: [Input] = []
    private var handling = false

    public init() {}

    public func bindView(elastic: @escaping () -> Bool, effect: @escaping (Machine.Action) -> Void) -> UUID {
        let token = UUID()
        enqueue(.bind(token, elastic, effect))
        return token
    }

    public func unbindView(_ token: UUID) { enqueue(.unbind(token)) }

    public func send(_ event: Machine.Event, owner: UUID? = nil) { enqueue(.event(event, owner)) }

    private func enqueue(_ input: Input) {
        queue.append(input)
        guard !handling else { return }
        handling = true
        var index = 0
        while index < queue.count {
            let input = queue[index]
            index += 1
            switch input {
            case .bind(let token, let measurement, let effect):
                if owner != nil { reduce(.detached) }
                owner = token
                elastic = measurement
                viewEffect = effect
            case .event(let event, let token):
                if let token, token != owner { continue }
                reduce(event)
            case .unbind(let token):
                guard token == owner else { continue }
                reduce(.detached)
                if owner == token { owner = nil; elastic = nil; viewEffect = nil }
            }
        }
        queue.removeAll(keepingCapacity: true)
        handling = false
    }

    private func reduce(_ event: Machine.Event) {
        let transition = machine.send(event, elastic: elastic?() ?? false)
        let effect = viewEffect
        if transition.historyFrom != transition.historyTo { historyChanged?() }
        for action in transition.actions {
            switch action {
            case .acquire: ownershipChanged?(true)
            case .release: ownershipChanged?(false)
            case .requestHistory, .cancelHistoryRequest, .cancelHistoryTimeout, .applyHistory:
                modelEffect?(action)
            case .captureHistoryAnchor(let request) where effect == nil:
                send(.historyAnchorCaptured(request, found: false))
            case .awaitHistoryLayout(let request) where effect == nil:
                send(.historyLayoutReady(request, revision: .max))
            case .restoreHistoryAnchor(let request) where effect == nil:
                send(.historyRestored(request))
            default:
                effect?(action)
            }
        }
    }
}
