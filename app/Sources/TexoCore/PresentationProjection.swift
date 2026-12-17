import Combine
import Foundation

/// A committed, comparable presentation value. Source notifications are invalidations,
/// not presentation updates: read after willSet finishes, coalesce a synchronous burst,
/// and publish only when the resulting value actually changes.
@MainActor
public final class PresentationProjection<Value: Equatable>: ObservableObject {
    @Published public private(set) var value: Value
    private let capture: @MainActor () -> Value
    private var scheduled = false
    private var subscriptions: [AnyCancellable] = []

    public init(capture: @escaping @MainActor () -> Value) {
        self.capture = capture
        value = capture()
    }

    /// Sources are owned by the UI actor. No run-loop timer, polling or frame delay.
    public func observe(_ invalidations: AnyPublisher<Void, Never>) {
        invalidations.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.invalidate() }
        }.store(in: &subscriptions)
    }

    public func invalidate() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            self.refresh()
        }
    }

    /// Explicit actions may commit immediately after updating the source.
    public func refresh() {
        let next = capture()
        if next != value { value = next }
    }
}
