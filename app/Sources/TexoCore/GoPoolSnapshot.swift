import Foundation

public struct GoPoolSnapshot: Equatable, Sendable {
    public struct Member: Equatable, Sendable, Identifiable {
        public let id: String
        public let enabled: Bool
        public let available: Bool
        public let seconds: Int
        public let limitStatus: Int?

        public func status(elapsed: Int) -> String {
            if !enabled { return L10n.tr("Disabled") }
            if seconds > 0 {
                let left = max(0, seconds - max(0, elapsed))
                return left > 0 ? L10n.tr("Cooling down · %lld sec", left) : L10n.tr("Waiting for update")
            }
            return available ? L10n.tr("Available") : L10n.tr("Unavailable")
        }
    }
    public let received: Date
    public let fixed: String?
    public let machine: String
    public let last: String?
    public let members: [Member]

    public init?(event: [String: Any], now: Date = Date()) {
        guard let rows = event["members"] as? [[String: Any]] else { return nil }
        func alias(_ value: Any?) -> String? {
            guard let name = value as? String, name.utf8.count == 23,
                  name.hasPrefix("套餐#"), name.dropFirst(3).allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
            return name
        }
        let milliseconds = (event["timestamp_ms"] as? NSNumber)?.doubleValue
        received = milliseconds.flatMap { $0 > 0 ? min(now, Date(timeIntervalSince1970: $0 / 1000)) : nil } ?? now
        fixed = alias(event["fixed"])
        let account = alias(event["default_account"])
        machine = event["default_fixed"] as? Bool == true ? account ?? L10n.tr("Unknown account") : "Automatic Pool" + (account.map { " · " + $0 } ?? "")
        last = alias(event["last_attempted"])
        members = rows.compactMap { row in
            guard let id = alias(row["alias"]), let enabled = row["enabled"] as? Bool,
                  let available = row["available"] as? Bool, let seconds = row["cooldown_seconds"] as? Int, seconds >= 0 else { return nil }
            return Member(id: id, enabled: enabled, available: available, seconds: seconds, limitStatus: row["limit_status"] as? Int)
        }
    }

    public static func failure(_ raw: String) -> String {
        switch raw {
        case "找不到指定的 Go 套餐", "指定的 Go 套餐已停用", "账号不属于所选通道", "找不到所选 Go 通道", "请等待当前任务结束后再配置模型。": raw
        case "Original configuration runtime identity does not match": L10n.tr("The runtime changed. Reopen the configuration.")
        case "Original configuration request could not be reserved": L10n.tr("The execution machine could not register the request.")
        default: L10n.tr("Could not confirm account configuration. Refresh the account pool.")
        }
    }

    public func accepts(_ selector: String) -> Bool {
        selector.isEmpty || members.contains { $0.id == selector && $0.enabled }
    }
}
