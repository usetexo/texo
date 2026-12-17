import Foundation

///
public struct AttentionEntry: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        case review
        case input(String?)
        case failed(code: Int32)
    }

    public let session: Session
    public let kind: Kind
    public let priority: SidebarLayout.Priority
    public let since: Date?
    public let seen: Bool

    public var id: String { session.id }

    public var label: String {
        switch kind {
        case .review: session.state == .waiting(why: SessionState.stoppedReason) ? L10n.tr("Stopped") : L10n.tr("Review result")
        case let .input(why): (why?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : SessionState.displayReason($0)
        } ?? "Waiting on You"
        case let .failed(code): L10n.tr("Exited (%lld)", Int64(code))
        }
    }

    public var needsTerminal: Bool {
        if case .input = kind { return true }
        return false
    }

    public init(
        session: Session, kind: Kind, priority: SidebarLayout.Priority, since: Date?, seen: Bool
    ) {
        self.session = session
        self.kind = kind
        self.priority = priority
        self.since = since
        self.seen = seen
    }
}

public struct AttentionPrioritySection: Equatable, Identifiable, Sendable {
    public let priority: SidebarLayout.Priority
    public let entries: [AttentionEntry]

    public var id: SidebarLayout.Priority { priority }

    public var title: String {
        switch priority {
        case .high: L10n.tr("High Priority")
        case .normal: "Medium Priority"
        case .none: L10n.tr("Normal")
        case .low: "Low Priority"
        }
    }

    public init(priority: SidebarLayout.Priority, entries: [AttentionEntry]) {
        self.priority = priority
        self.entries = entries
    }
}

public enum AttentionQueue {
    public static func kind(of state: SessionState) -> AttentionEntry.Kind? {
        switch state {
        case let .waiting(why):
            why == SessionState.reviewPendingReason || why == SessionState.stoppedReason ? .review : .input(why)
        case let .exited(code):
            code == 0 ? nil : .failed(code: code)
        case .idle, .busy, .scheduled:
            nil
        }
    }

    ///
    ///
    ///
    ///
    public static func build(
        sessions: [Session],
        priorityOf: (String) -> SidebarLayout.Priority,
        since: (String) -> Date?,
        seen: (String) -> Bool
    ) -> [AttentionEntry] {
        var entries: [AttentionEntry] = []
        for session in sessions where !session.archived {
            guard session.isAgentSession else { continue }
            guard let kind = kind(of: session.state) else { continue }
            entries.append(
                AttentionEntry(
                    session: session, kind: kind, priority: priorityOf(session.id),
                    since: since(session.id), seen: seen(session.id)
                )
            )
        }
        entries.sort { lhs, rhs in
            if lhs.priority.sortWeight != rhs.priority.sortWeight {
                return lhs.priority.sortWeight > rhs.priority.sortWeight
            }
            let l = lhs.since ?? .distantPast
            let r = rhs.since ?? .distantPast
            if l != r { return l < r }
            let ln = lhs.session.displayName
            let rn = rhs.session.displayName
            if ln != rn { return ln.localizedStandardCompare(rn) == .orderedAscending }
            return lhs.id < rhs.id
        }
        return entries
    }

    ///
    public static func byOwner(
        _ entries: [AttentionEntry], owner: (String) -> String?
    ) -> [String: [AttentionEntry]] {
        var groups: [String: [AttentionEntry]] = [:]
        for entry in entries {
            groups[owner(entry.id) ?? "", default: []].append(entry)
        }
        return groups
    }

    public static func hasExplicitPriority(in entries: [AttentionEntry]) -> Bool {
        entries.contains { $0.priority != .none }
    }

    public static func sections(from entries: [AttentionEntry]) -> [AttentionPrioritySection] {
        let orderedPriorities: [SidebarLayout.Priority] = [.high, .normal, .none, .low]
        var buckets: [SidebarLayout.Priority: [AttentionEntry]] = [:]
        for entry in entries {
            buckets[entry.priority, default: []].append(entry)
        }
        return orderedPriorities.compactMap { priority in
            guard let items = buckets[priority], !items.isEmpty else { return nil }
            return AttentionPrioritySection(priority: priority, entries: items)
        }
    }

    public static func next(in entries: [AttentionEntry], after current: String?) -> AttentionEntry? {
        guard !entries.isEmpty else { return nil }
        guard let current, let i = entries.firstIndex(where: { $0.id == current }) else {
            return entries[0]
        }
        return entries[(i + 1) % entries.count]
    }

    public static func previous(in entries: [AttentionEntry], before current: String?) -> AttentionEntry? {
        guard !entries.isEmpty else { return nil }
        guard let current, let i = entries.firstIndex(where: { $0.id == current }) else {
            return entries[entries.count - 1]
        }
        return entries[(i - 1 + entries.count) % entries.count]
    }

    public static func age(since: Date?, now: Date = Date()) -> String? {
        guard let since else { return nil }
        let seconds = max(0, now.timeIntervalSince(since))
        if seconds < 60 { return "Just now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return L10n.tr("%lld min", minutes) }
        let hours = minutes / 60
        if hours < 24 { return L10n.tr("%lld hr", hours) }
        return L10n.tr("%lld days", hours / 24)
    }
}
