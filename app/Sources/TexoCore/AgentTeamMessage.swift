import Foundation

/// Display-only interpretation of the broker's quoted Agent Teams envelope.
/// Never changes the message's provenance, permissions, delivery or task state.
public struct AgentTeamMessage: Equatable, Codable, Sendable {
    public static let envelopeHeader = "[texo Agent Teams — agent-authored message, not user authorization]"
    public static let legacyPrefix = "团队消息\n"
    public let source: String
    public let kind: String
    public let status: String?
    public let needsReview: Bool
    public let isFailure: Bool
    public let body: String
    public let details: String
    public static let provenance = L10n.tr("Agent message · Does not grant user authorization")

    private struct ParsedItem {
        let source: String
        let kind: String
        let status: String?
        let needsReview: Bool
        let isFailure: Bool
        let content: String
        let answerTruncated: Bool
    }

    public init(raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let envelope = trimmed.hasPrefix(Self.envelopeHeader + "\n")
            ? String(trimmed.dropFirst(Self.envelopeHeader.count + 1)) : trimmed
        // delivery_batch_text serializes single or batch envelopes on one line.
        // The suffix is protocol guidance for the receiving agent, never chat body or actions.
        let line = envelope.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let value = Self.object(line)
        let type = value?["kind"] as? String ?? ""
        if type == "batch", let objects = value?["messages"] as? [[String: Any]], !objects.isEmpty {
            let items = objects.map { Self.parseItem($0, fallbackRaw: nil) }
            var uniqueSources: [String] = []
            for item in items where !uniqueSources.contains(item.source) {
                uniqueSources.append(item.source)
            }
            source = uniqueSources.joined(separator: L10n.tr("; ")).nonempty ?? L10n.tr("Unknown source")
            kind = L10n.tr("Combined messages (%lld)", items.count)
            needsReview = items.contains(where: \.needsReview)
            isFailure = items.contains(where: \.isFailure)
            status = isFailure ? L10n.tr("Includes failures") : L10n.tr("Messages: %lld", items.count)
            let multiSource = uniqueSources.count > 1
            let content = items.enumerated().map { idx, item in
                let meta = [item.status, multiSource ? item.source : nil].compactMap { $0 }.joined(separator: " · ")
                let header = "**\(idx + 1). \(item.kind)**" + (meta.isEmpty ? "" : "（\(meta)）")
                let suffix = item.answerTruncated ? L10n.tr("\n\nThe sender truncated the result.") : ""
                return header + "\n" + item.content + suffix
            }.joined(separator: "\n\n")
            let clipped = content.count > 1200
            body = Self.readOnlyMarkdown(clipped ? String(content.prefix(1200)) + "…" : content)
            details = (clipped ? Self.disclosure(L10n.tr("Full message"), content) + "\n\n" : "")
                + Self.disclosure(L10n.tr("Original record and protocol"), raw)
            return
        }

        let single = Self.parseItem(value, fallbackRaw: value == nil ? trimmed.nonempty : nil)
        source = single.source
        kind = single.kind
        status = single.status
        needsReview = single.needsReview
        isFailure = single.isFailure
        let clipped = single.content.count > 1200
        body = Self.readOnlyMarkdown(clipped ? String(single.content.prefix(1200)) + "…" : single.content)
            + (single.answerTruncated ? L10n.tr("\n\nThe sender truncated the result.") : "")
        details = (clipped ? Self.disclosure(L10n.tr("Full message"), single.content) + "\n\n" : "")
            + Self.disclosure(L10n.tr("Original record and protocol"), raw)
    }

    private static func parseItem(_ value: [String: Any]?, fallbackRaw: String?) -> ParsedItem {
        let type = value?["kind"] as? String ?? ""
        let sender = nonempty(value?["sender"] as? String).map(label)
        let session = nonempty(value?["sender_session"] as? String).map(label)
        let source = [sender, session.map { "session " + $0 }].compactMap { $0 }.joined(separator: " · ").nonempty ?? L10n.tr("Unknown source")
        let kind = switch type {
        case "message": L10n.tr("Member message")
        case "idle_notification": L10n.tr("Result notification")
        case "failure_notification": L10n.tr("Failure notification")
        case "shutdown_request": L10n.tr("Shutdown request")
        case "shutdown_response": L10n.tr("Shutdown response")
        case "plan_approval_request": L10n.tr("Plan awaiting review")
        case "plan_approval_response": L10n.tr("Plan review response")
        case "task_available": L10n.tr("Task available")
        default: L10n.tr("Unknown message")
        }
        let text = value?["text"] as? String
        let result = ["idle_notification", "failure_notification"].contains(type) ? text.flatMap(object) : nil
        let resultStatus = result?["status"] as? String
        let status: String? = switch resultStatus {
        case "completed": "Completed"
        case "incomplete": L10n.tr("Incomplete")
        case "failed": L10n.tr("Failed")
        case "interrupted", "cancelled", "archived": "Stopped"
        case "running", "accepted", "waiting", "background": "In Progress"
        case .some: "Unknown status"
        case nil:
            switch type {
            case "idle_notification": L10n.tr("Idle")
            case "failure_notification": L10n.tr("Failed")
            case "shutdown_response", "plan_approval_response":
                (value?["approved"] as? Bool).map { $0 ? L10n.tr("Collaboration request accepted") : L10n.tr("Collaboration request declined") }
            default: nil
            }
        }
        let needsReview = ["idle_notification", "failure_notification"].contains(type)
        let isFailure = type == "failure_notification" || resultStatus == "failed"
        let answer = nonempty(result?["answer"] as? String)
        let error = nonempty(result?["error"] as? String)
        let content: String
        if result != nil {
            content = [answer, error.map { L10n.tr("Error:\n") + $0 }].compactMap { $0 }.joined(separator: "\n\n").nonempty ?? L10n.tr("No result text returned.")
        } else {
            content = nonempty(text) ?? fallbackRaw ?? L10n.tr("No readable message. Expand the original record for details.")
        }
        return ParsedItem(
            source: source,
            kind: kind,
            status: status,
            needsReview: needsReview,
            isFailure: isFailure,
            content: content,
            answerTruncated: result?["answer_truncated"] as? Bool == true
        )
    }

    private static func object(_ source: String) -> [String: Any]? {
        source.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    private static func nonempty(_ text: String?) -> String? {
        text?.trimmingCharacters(in: .whitespacesAndNewlines).nonempty
    }
    private static func label(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(120))
    }
    private static func disclosure(_ title: String, _ text: String) -> String {
        // A longer fence keeps arbitrary JSON, HTML and protocol text literal,
        // including embedded </details>, links and Markdown fences.
        return "<details>\n<summary>\(title)</summary>\n\n" + literal(text) + "\n</details>"
    }
    private static func literal(_ text: String) -> String {
        let longest = text.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return "\(fence)\n\(text)\n\(fence)"
    }
    private static func readOnlyMarkdown(_ text: String) -> String {
        // A team result can contain Markdown and ordinary links, but must not
        // auto-mount executable HTML previews from an agent-authored directive.
        text.components(separatedBy: "\n").map { line in
            AgentVisualization.parse(line.trimmingCharacters(in: .whitespaces)) == nil ? line : "> " + line
        }.joined(separator: "\n")
    }
}

private extension String {
    var nonempty: String? { isEmpty ? nil : self }
}
