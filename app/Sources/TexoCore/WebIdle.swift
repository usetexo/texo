import Foundation

///
public struct WebIdleCandidate: Equatable, Sendable {
    public let id: String
    public let lastActive: Date
    public let discarded: Bool
    public let restorable: Bool

    public init(id: String, lastActive: Date, discarded: Bool, restorable: Bool) {
        self.id = id
        self.lastActive = lastActive
        self.discarded = discarded
        self.restorable = restorable
    }
}

public enum WebMemoryPressure: Sendable, Equatable {
    case normal
    case warning
    case critical
}

public enum WebIdle {
    ///
    ///
    public static func timeout(
        base: TimeInterval?, pressure: WebMemoryPressure
    ) -> TimeInterval? {
        guard let base else { return nil }
        switch pressure {
        case .normal: return base
        case .warning: return min(base, 5 * 60)
        case .critical: return min(base, 60)
        }
    }

    ///
    /// - Parameters:
    ///
    public static func expired(
        _ candidates: [WebIdleCandidate],
        visible: Set<String>,
        now: Date,
        timeout: TimeInterval?
    ) -> [String] {
        guard let timeout, timeout > 0 else { return [] }
        return candidates
            .filter { candidate in
                guard !candidate.discarded, candidate.restorable else { return false }
                guard !visible.contains(candidate.id) else { return false }
                return now.timeIntervalSince(candidate.lastActive) >= timeout
            }
            .map(\.id)
    }
}
