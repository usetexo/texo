import Foundation

/// The runtime snapshot is also cached with the conversation. Keep wire fields and
/// cache keys stable; compact labels are derived without changing the original prompt.
public struct AgentBackgroundTask: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let state: String
    public let title: String?
    public let readOnly: Bool?
    public let canStop: Bool?
    public let prompt: String
    public let lastMessage: String
    public let outcome: String?
    public let errorMessage: String?
    public let requestID: String?
    public let requestKind: String?
    public let requestSummary: String?
    public let requestSequence: UInt64?
    public let controlInstance: String?
    public let controlVersion: Int?
    public let generation: UInt64?

    public init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, let state = object["state"] as? String else { return nil }
        self.id = id
        self.state = state
        title = object["title"] as? String
        readOnly = object["read_only"] as? Bool
        canStop = object["can_stop"] as? Bool
        prompt = object["prompt"] as? String ?? ""
        lastMessage = object["last_message"] as? String ?? ""
        outcome = object["outcome"] as? String
        errorMessage = object["error"] as? String
        let pending = object["pending"] as? [String: Any]
        requestID = pending?["approval_id"] as? String ?? pending?["request_id"] as? String
        requestKind = pending?["type"] as? String
        requestSequence=(pending?["seq"] as? NSNumber)?.uint64Value
        controlInstance=object["control_instance"] as? String
        controlVersion=object["control_version"] as? Int
        generation=(object["generation"] as? NSNumber)?.uint64Value
        let questions = pending?["questions"] as? [[String: Any]]
        requestSummary = pending?["summary"] as? String ?? questions?.first?["question"] as? String
    }

    public var isLive: Bool { ["starting", "running", "waiting", "idle"].contains(state) }
    public var supportsControl: Bool { readOnly != true && controlVersion==3 && !(controlInstance ?? "").isEmpty && (generation ?? 0)>0 }
    public var supportsStopOnly: Bool { !supportsControl && canStop == true && isLive }
    public var needsReply: Bool { isLive && requestID != nil }
    public var isInterrupted: Bool { state == "interrupted" }
    public var isFailed: Bool { state == "failed" || state == "idle" && outcome == "turn_failed" }
    public var isPartial: Bool {
        guard state == "idle", let outcome else { return false }
        return !["turn_completed", "turn_failed", "turn_cancelled"].contains(outcome)
    }
    public var detailMessage: String {
        if let errorMessage, !errorMessage.isEmpty { return errorMessage }
        return lastMessage
    }

    public var displayState: DesignTokens.State? {
        if needsReply || isPartial { return .waiting }
        if isFailed { return .blocked }
        switch state {
        case "running", "starting": return .running
        case "waiting": return .waiting
        case "completed": return .passed
        case "interrupted", "stopped": return .paused
        default: return nil
        }
    }

    public var statusLabel: String {
        if needsReply {
            return requestKind == "approval_required" ? "Awaiting Approval" : L10n.tr("Awaiting answer")
        }
        switch state {
        case "starting": return L10n.tr("Starting")
        case "running": return L10n.tr("Running")
        case "waiting": return "Waiting"
        case "idle":
            if isFailed { return L10n.tr("Failed") }
            if isPartial { return L10n.tr("To be continued") }
            return outcome == "turn_cancelled" ? "Stopped" : L10n.tr("On standby")
        case "interrupted": return "Interrupted"
        case "stopped": return "Stopped"
        case "completed": return "Completed"
        case "failed": return L10n.tr("Failed")
        case "unknown": return L10n.tr("Unconfirmed")
        default: return "Unknown status"
        }
    }

    public var sortPriority: Int {
        if needsReply || state == "waiting" { return 0 }
        if isInterrupted || isFailed || isPartial { return 1 }
        if state == "running" || state == "starting" { return 2 }
        if state == "idle" { return 3 }
        return 4
    }

    public static func ordered(_ tasks: [Self]) -> [Self] {
        // Preserve the runtime's order within a state group, so streaming text does
        // not reshuffle the list or move the row under the pointer.
        tasks.enumerated().sorted {
            if $0.element.sortPriority != $1.element.sortPriority {
                return $0.element.sortPriority < $1.element.sortPriority
            }
            return $0.offset < $1.offset
        }.map(\.element)
    }

    public static func attentionSummary(_ tasks: [Self]) -> String? {
        let waiting = tasks.filter { $0.needsReply || $0.state == "waiting" }.count
        let interrupted = tasks.filter(\.isInterrupted).count
        let failed = tasks.filter(\.isFailed).count
        let partial = tasks.filter(\.isPartial).count
        let parts = [waiting > 0 ? L10n.tr("%lld pending", waiting) : nil,
                     interrupted > 0 ? L10n.tr("%lld interrupted", interrupted) : nil,
                     failed > 0 ? L10n.tr("%lld failed", failed) : nil,
                     partial > 0 ? L10n.tr("%lld to be continued", partial) : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Only extract an explicitly assigned role. An arbitrary bracket in a project
    /// brief (a game title, filename, etc.) must not become every worker's title.
    public var displayTitle: String {
        if let title, !Self.singleLine(title).isEmpty { return Self.singleLine(title) }
        if let role = prompt.range(of: #"(?:你只负责|你负责|只负责|负责)\s*[:：]?\s*【([^】]+)】"#,
                                   options: .regularExpression) {
            let assignment = prompt[role]
            if let start = assignment.firstIndex(of: "【"), let end = assignment.lastIndex(of: "】") {
                let title = Self.singleLine(String(assignment[assignment.index(after: start)..<end]))
                if !title.isEmpty { return title }
            }
        }
        let firstLine = prompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let title = Self.singleLine(firstLine).trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        return title.isEmpty ? L10n.tr("Untitled subsession") : title
    }

    public var displayRequestSummary: String? {
        guard let requestSummary, !Self.singleLine(requestSummary).isEmpty else { return nil }
        return ToolDisplayName.summary(requestSummary, name: "")
    }

    public var activitySummary: String {
        if needsReply, let displayRequestSummary {
            return Self.singleLine(displayRequestSummary)
        }
        let message = Self.singleLine(detailMessage)
        return message.isEmpty ? "No activity yet" : ToolDisplayName.summary(message, name: "")
    }

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
