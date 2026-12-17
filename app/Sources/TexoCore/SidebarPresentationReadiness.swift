import Foundation

/// Presentation invalidation only. Neither a layout authority nor runtime birth.
/// A failed/superseded initialization can never manufacture an empty ready view.
public struct SidebarPresentationReadiness: Sendable {
    public enum State: String, Sendable { case uninitialized, loading, ready, failed }
    public private(set) var state: State = .uninitialized
    public private(set) var revision: UInt64 = 0
    private var generation: UInt64 = 0
    public init() {}
    public mutating func invalidate() { revision += 1 }
    public mutating func begin() -> UInt64 {
        generation += 1; state = .loading; invalidate(); return generation
    }
    public mutating func finish(_ ticket: UInt64, succeeded: Bool) {
        guard generation == ticket else { return }
        state = succeeded ? .ready : .failed; invalidate()
    }
    public mutating func unavailable() {
        generation += 1; state = .failed; invalidate()
    }
}
