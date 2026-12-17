import Foundation

/// A task delivery has its own display state, independent of the foreground turn.
public struct AgentTaskNotification: Codable, Equatable, Sendable {
    public let status: String
    public let summary: String

    public init?(event: [String: Any]) {
        guard let status = event["status"] as? String,
              let summary = event["summary"] as? String,
              Self.validStatus(status), !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.status = status
        self.summary = summary
    }

    /// Previous bridges/caches only retained this plain notice text.
    public init?(legacyNotice text: String) {
        guard let separator = text.firstIndex(where: { $0 == "：" || $0 == ":" }) else { return nil }
        let label = text[..<separator]
        let body = text[text.index(after: separator)...]
        if text[separator] == ":" {
            guard body.first == " " else { return nil }
            summary = String(body.dropFirst())
        } else {
            summary = String(body)
        }
        switch label {
        case "后台任务已完成", "Background task completed": status = "completed"
        case "后台任务失败", "Background task failed": status = "failed"
        case "后台任务已停止", "Background task stopped": status = "stopped"
        case "后台任务已取消", "Background task cancelled": status = "cancelled"
        default:
            if label.hasPrefix("后台任务更新（"), label.hasSuffix("）") {
                status = String(label.dropFirst("后台任务更新（".count).dropLast())
            } else if label.hasPrefix("Background task update ("), label.hasSuffix(")") {
                status = String(label.dropFirst("Background task update (".count).dropLast())
            } else { return nil }
        }
        guard Self.validStatus(status), !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    }

    private static func validStatus(_ status: String) -> Bool {
        !status.isEmpty && status.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    public var title: String {
        switch status {
        case "completed": "Background task completed"
        case "failed": "Background task failed"
        case "killed", "stopped": "Background task stopped"
        case "cancelled": "Background task cancelled"
        default: "Background task update (\(status))"
        }
    }

    public var isFailure: Bool { status == "failed" }
    public var symbol: String {
        switch status {
        case "completed": "checkmark.circle"
        case "failed": "exclamationmark.circle.fill"
        case "killed", "stopped", "cancelled": "stop.circle"
        default: "bell"
        }
    }

}
