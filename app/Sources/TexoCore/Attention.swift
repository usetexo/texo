import Foundation

///
///
///
///
///
///
public struct Attention: Equatable, Sendable {
    ///
    private var seen: Set<String> = []
    private var since: [String: Date] = [:]

    public init() {}

    ///
    public mutating func acknowledge(_ session: Session) {
        guard session.wantsAttention else { return }
        seen.insert(session.id)
    }

    public func wantsAttention(_ session: Session) -> Bool {
        session.wantsAttention && !seen.contains(session.id)
    }

    public func waitingSince(_ id: String) -> Date? { since[id] }

    public func hasSeen(_ id: String) -> Bool { seen.contains(id) }

    ///
    public mutating func observe(_ session: Session, at now: Date = Date()) {
        if session.wantsAttention {
            if since[session.id] == nil { since[session.id] = now }
        } else {
            since.removeValue(forKey: session.id)
        }
    }

    ///
    public mutating func stateChanged(
        _ id: String, from old: SessionState, to new: SessionState, at now: Date = Date()
    ) {
        guard old != new else { return }
        seen.remove(id)
        if new.wantsAttention {
            since[id] = now
        } else {
            since.removeValue(forKey: id)
        }
    }

    public mutating func forget(_ id: String) {
        seen.remove(id)
        since.removeValue(forKey: id)
    }
}
