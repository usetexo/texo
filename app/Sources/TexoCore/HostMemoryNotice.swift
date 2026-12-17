import Foundation

/// Structured user-facing notice when the broker pauses session starts due to host memory limits.
public struct HostMemoryNotice: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case low
        case unknown
    }

    public let kind: Kind
    public let machineLabel: String?
    public let title: String
    public let message: String
    public let pendingStatus: String
    public let detail: String
    public let availablePercent: Int?
    public let minFreePercent: Int?

    public init(
        kind: Kind,
        machineLabel: String? = nil,
        title: String,
        message: String,
        pendingStatus: String,
        detail: String,
        availablePercent: Int? = nil,
        minFreePercent: Int? = nil
    ) {
        self.kind = kind
        self.machineLabel = machineLabel
        self.title = title
        self.message = message
        self.pendingStatus = pendingStatus
        self.detail = detail
        self.availablePercent = availablePercent
        self.minFreePercent = minFreePercent
    }

    public var pillLabel: String {
        let prefix = machineLabel ?? "内存"
        if let availablePercent {
            return "\(prefix) \(availablePercent)%"
        }
        return kind == .unknown ? "\(prefix)未知" : "\(prefix)受限"
    }

    /// Used memory ratio (0...1) for progress bar rendering when available percentage is known.
    public var usedRatio: Double? {
        guard let availablePercent else { return nil }
        return max(0.0, min(1.0, Double(100 - availablePercent) / 100.0))
    }

    /// Tabular numeric summary shown next to the progress bar.
    public var thresholdSummary: String? {
        switch (availablePercent, minFreePercent) {
        case let (available?, minimum?):
            return "剩余 \(available)% / 门槛 \(minimum)%"
        case let (available?, nil):
            return "剩余 \(available)%"
        default:
            return nil
        }
    }

    /// Auto-dismissal hint shown in the floating overlay footer.
    public var autoClearHint: String {
        if let minFreePercent {
            return "恢复 ≥\(minFreePercent)% 自动消失"
        }
        return "恢复后自动消失"
    }

    public static func parse(_ raw: String, machineLabel: String? = nil) -> HostMemoryNotice? {
        let host = machineLabel.map { "远端 \($0) " } ?? "本机"
        if let range = raw.range(of: "HOST_MEMORY_LOW:") {
            let tail = raw[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            let detail: String
            if let split = tail.range(of: "已暂缓启动：") {
                detail = tail[split.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                detail = tail
            }
            let (availablePercent, minFreePercent) = extractPercentages(from: detail)
            let title = "\(host)内存已达上限，已暂缓启动"
            let message = detail.isEmpty
                ? "可用内存低于启动门槛。请关闭部分占用内存的进程或切换其他执行机器后重试。"
                : "\(detail)。请关闭部分占用内存的进程或切换其他执行机器后重试。"
            let pendingStatus = detail.isEmpty
                ? "内存已达上限，已暂缓启动；草稿已保留"
                : "内存已达上限，已暂缓启动（\(detail)）；草稿已保留"
            return HostMemoryNotice(
                kind: .low,
                machineLabel: machineLabel,
                title: title,
                message: message,
                pendingStatus: pendingStatus,
                detail: detail,
                availablePercent: availablePercent,
                minFreePercent: minFreePercent
            )
        }
        if let range = raw.range(of: "HOST_MEMORY_UNKNOWN:") {
            let detail = raw[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            return HostMemoryNotice(
                kind: .unknown,
                machineLabel: machineLabel,
                title: "无法读取\(host)内存状态，已暂缓启动",
                message: detail.isEmpty
                    ? "暂时无法读取\(host)内存状态，已暂缓启动新会话。请稍后重试。"
                    : "\(detail)。请稍后重试。",
                pendingStatus: "暂时无法读取内存状态，已暂缓启动；草稿已保留",
                detail: detail
            )
        }
        return nil
    }

    public static func parseFromFeedback(
        source: String,
        title: String,
        message: String,
        diagnostics: String
    ) -> HostMemoryNotice? {
        guard source.hasPrefix("host-memory:") else { return nil }
        let suffix = String(source.dropFirst("host-memory:".count))
        let remoteName = (suffix.isEmpty || suffix == "local") ? nil : suffix
        if let parsed = parse(diagnostics, machineLabel: remoteName) {
            return parsed
        }
        let (availablePercent, minFreePercent) = extractPercentages(from: message)
        return HostMemoryNotice(
            kind: title.contains("无法读取") ? .unknown : .low,
            machineLabel: remoteName,
            title: title,
            message: message,
            pendingStatus: "\(title)；草稿已保留",
            detail: message,
            availablePercent: availablePercent,
            minFreePercent: minFreePercent
        )
    }

    private static func extractPercentages(from text: String) -> (available: Int?, minimum: Int?) {
        let available = firstInt(matching: #"可用内存\s*(\d{1,3})%"#, in: text)
        let minimum = firstInt(matching: #"至少\s*(\d{1,3})%"#, in: text)
        return (available.flatMap { (0...100).contains($0) ? $0 : nil },
                minimum.flatMap { (0...100).contains($0) ? $0 : nil })
    }

    private static func firstInt(matching pattern: String, in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let capture = Range(match.range(at: 1), in: text)
        else { return nil }
        return Int(text[capture])
    }
}

/// Cooldown tracker so repeated memory-limit rejections do not spam macOS notifications.
public struct HostMemoryNotificationThrottle: Sendable {
    public let interval: TimeInterval
    private var lastSent: [String: Date] = [:]

    public init(interval: TimeInterval = 60) {
        self.interval = interval
    }

    public mutating func shouldNotify(key: String, now: Date = Date()) -> Bool {
        if let previous = lastSent[key], now.timeIntervalSince(previous) < interval {
            return false
        }
        lastSent[key] = now
        return true
    }

    public mutating func clear(key: String) {
        lastSent.removeValue(forKey: key)
    }
}
