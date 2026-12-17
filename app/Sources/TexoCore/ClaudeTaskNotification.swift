import Foundation

/// Display compatibility for notifications persisted by older Claude bridges.
/// These envelopes are flat Claude records, not arbitrary XML documents: command
/// summaries may contain literal ampersands and comparison operators.
public enum ClaudeTaskNotification {
    public static func notice(_ text: String) -> String? {
        func field(_ body: String, _ tag: String) -> String? {
            let open = "<\(tag)>", close = "</\(tag)>"
            guard let start = body.range(of: open),
                  let end = body.range(of: close, range: start.upperBound..<body.endIndex) else { return nil }
            let value = String(body[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, !value.contains(open), !body[end.upperBound...].contains(open) else { return nil }
            return value
        }
        func token(_ value: String) -> Bool {
            value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
        }
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var notices: [String] = []
        let open = "<task-notification>", close = "</task-notification>"
        while !rest.isEmpty {
            guard rest.hasPrefix(open), let end = rest.range(of: close) else { return nil }
            let body = String(rest[rest.index(rest.startIndex, offsetBy: open.count)..<end.lowerBound])
            guard let id = field(body, "task-id"), token(id),
                  let status = field(body, "status"), token(status),
                  let summary = field(body, "summary"), !body.contains(open) else { return nil }
            // This legacy replay text is a stored format, also consumed by older clients.
            let label: String
            switch status {
            case "completed": label = "后台任务已完成"
            case "failed": label = "后台任务失败"
            case "killed", "stopped": label = "后台任务已停止"
            case "cancelled": label = "后台任务已取消"
            default: label = "后台任务更新（\(status)）"
            }
            notices.append("\(label)：\(summary)")
            rest = String(rest[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return notices.isEmpty ? nil : notices.joined(separator: "\n")
    }
}
