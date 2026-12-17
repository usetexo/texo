import Foundation

/// Highest actionable tier and the number of descendants in that tier.
public struct CollapsedAttention: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case review, failed, approval, question, decision

        fileprivate var priority: Int {
            switch self {
            case .review: 1
            case .failed: 2
            case .approval, .question, .decision: 3
            }
        }

        public static func forSession(_ session: Session) -> Self? {
            guard !session.archived, session.isAgentSession else { return nil }
            switch AttentionQueue.kind(of: session.state) {
            case .review: return .review
            case .failed: return .failed
            case .input("需要批准"), .input("Approval Required"), .input("批准权限"): return .approval
            case .input("在问你"): return .question
            case .input: return .decision
            case nil: return nil
            }
        }
    }

    public private(set) var kind: Kind?
    public private(set) var count = 0
    public init() {}

    public mutating func include(_ next: Kind?) {
        guard let next else { return }
        let priority = kind?.priority ?? 0
        if next.priority > priority {
            kind = next
            count = 1
        } else if next.priority == priority {
            count += 1
            if kind != next { kind = .decision }
        }
    }

    public var label: String? {
        switch kind {
        case .approval: L10n.tr("Approvals needed: %lld", count)
        case .question: L10n.tr("Questions: %lld", count)
        case .decision: L10n.tr("Decisions needed: %lld", count)
        case .failed: L10n.tr("%lld failed", count)
        case .review: L10n.tr("Pending reviews: %lld", count)
        case nil: nil
        }
    }

    static func descendants(_ nodes: [TreeNode], documents: [String: [Session]],
                            subagents: [String: [AgentBackgroundTask]], hidden: Set<String>,
                            onSession: ((String, Kind?) -> Void)? = nil) -> Self {
        var result = Self()
        var visited = Set<String>()
        func visit(_ session: Session) {
            guard visited.insert(session.id).inserted else { return }
            if !hidden.contains(session.id), !session.archived {
                let kind = Kind.forSession(session)
                onSession?(session.id, kind)
                result.include(kind)
                for task in subagents[session.id] ?? [] {
                    if task.needsReply {
                        result.include(task.requestKind == "approval_required" ? .approval : .question)
                    } else if task.isFailed { result.include(.failed) }
                }
            }
            for child in documents[session.id] ?? [] { visit(child) }
        }
        func walk(_ nodes: [TreeNode]) {
            for node in nodes {
                switch node {
                case let .folder(_, children): walk(children)
                case let .session(session): visit(session)
                default: continue
                }
            }
        }
        walk(nodes)
        return result
    }
}
