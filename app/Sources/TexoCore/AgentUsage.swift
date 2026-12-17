import Foundation
import CoreFoundation

/// Provider-neutral usage, merged per window because replay can arrive after live, sparse updates.
public struct AgentUsage: Equatable, Codable, Sendable {
    public struct Window: Equatable, Identifiable, Codable, Sendable {
        public let id: String
        public let label: String
        public let utilization: Double
        public let resetsAt: Date?
        public init(id: String, label: String, utilization: Double, resetsAt: Date?) {
            self.id = id
            self.label = label
            self.utilization = utilization
            self.resetsAt = resetsAt
        }
        public var fraction: Double { min(1, max(0, utilization)) }
        public var percent: String { "\(Int((fraction * 100).rounded()))%" }
        public var localizedLabel: String {
            // Texo Agent sends Chinese labels, including in cached snapshots.
            // Match only built-in labels so providers can keep custom window names.
            let key: String
            let legacy: String
            switch id {
            case "go/rolling": (key, legacy) = ("Rolling Limit", "滚动额度")
            case "go/weekly", "kimi/weekly": (key, legacy) = ("Weekly Limit", "每周额度")
            case "go/monthly": (key, legacy) = ("Monthly Limit", "每月额度")
            case "kimi/five_hour": (key, legacy) = ("5-Hour Limit", "5 小时额度")
            case "kimi/monthly_total": (key, legacy) = ("Monthly · Shared", "每月 · 共享额度")
            case "kimi/monthly_code": (key, legacy) = ("Monthly · Code", "每月 · Code 额度")
            default: return AgentUsage.canonicalAntigravityLabel(id: id, rawLabel: label) ?? L10n.tr(label)
            }
            let raw = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return L10n.tr(raw.isEmpty || raw == id || raw == legacy ? key : label)
        }
    }

    public struct Context: Equatable, Codable, Sendable {
        public let used: Double
        public let capacity: Double?
        public var fraction: Double? { capacity.map { min(1, max(0, used / $0)) } }
    }

    public private(set) var windows: [Window] = []
    public private(set) var plan: String?
    public private(set) var context: Context?
    public private(set) var supported: Bool?
    public private(set) var loading: Bool?
    public private(set) var message: String?
    public private(set) var checkedAt: Date?
    private var sequences: [String: UInt64] = [:]
    public init(
        windows: [Window] = [],
        plan: String? = nil,
        context: Context? = nil,
        supported: Bool? = nil,
        loading: Bool? = nil,
        message: String? = nil,
        checkedAt: Date? = nil
    ) {
        self.windows = windows
        self.plan = plan
        self.context = context
        self.supported = supported
        self.loading = loading
        self.message = message
        self.checkedAt = checkedAt
    }

    public func with(context: Context?) -> AgentUsage {
        var copy = self
        copy.context = context
        return copy
    }

    public mutating func ingest(_ object: [String: Any], seq: UInt64) {
        switch object["type"] as? String {
        case "rate_limit":
            if object["replace"] as? Bool == true {
                // texo agent publishes a complete snapshot, including errors/staleness. Reject
                // old snapshots as a whole so an old provider cannot reappear after switching.
                guard claim("snapshot", seq) else { return }
                windows = []; plan = nil; checkedAt = nil
                supported = object["supported"] as? Bool
                loading = object["loading"] as? Bool
                message = object["message"] as? String
                if let seconds = Self.number(object["checked_at"]) { checkedAt = Date(timeIntervalSince1970: seconds) }
            } else if let snapshot = sequences["snapshot"], seq <= snapshot { return }
            if let plan = object["plan"] as? String, !plan.isEmpty, claim("plan", seq) {
                self.plan = plan
            }
            var rows = object["windows"] as? [[String: Any]] ?? []
            if object["windows"] == nil {
                for (id, label) in [("five_hour", "5-Hour Limit"), ("seven_day", "Weekly · All Models")] {
                    if var w = object[id] as? [String: Any] {
                        w["id"] = id; w["label"] = label; rows.append(w)
                    }
                }
            }
            for row in rows {
                guard let id = row["id"] as? String, !id.isEmpty,
                      let value = Self.number(row["utilization"]), value >= 0,
                      claim("window/\(id)", seq) else { continue }
                let previous = windows.first { $0.id == id }
                let reset = Self.resetDate(row["resets_at"]) ?? previous?.resetsAt
                let window = Window(id: id, label: row["label"] as? String ?? previous?.label ?? Self.fallbackLabel(id), utilization: value, resetsAt: reset)
                if let index = windows.firstIndex(where: { $0.id == id }) { windows[index] = window }
                else { windows.append(window) }
            }
            windows.sort { Self.order($0.id) < Self.order($1.id) }
        case "context_usage":
            guard let used = Self.number(object["used_tokens"]), used >= 0, claim("context", seq) else { return }
            let capacity = Self.number(object["context_window"]).flatMap { $0 > 0 ? $0 : nil }
            context = Context(used: used, capacity: capacity)
        case "context_compacted":
            if claim("context", seq) { context = nil }
        default: break
        }
    }

    private mutating func claim(_ key: String, _ seq: UInt64) -> Bool {
        if let previous = sequences[key], previous >= seq { return false }
        sequences[key] = seq
        return true
    }
    static func resetDate(_ value: Any?) -> Date? {
        if let n = number(value), n > 0 { return Date(timeIntervalSince1970: n) }
        guard let string = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }
    static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
    public func relevantWindows(forModel model: String?, displayName: String? = nil) -> [Window] {
        guard !windows.isEmpty else { return [] }
        let filtered = windows.filter {
            Self.windowApplies(id: $0.id, label: $0.label, toModel: model, displayName: displayName)
        }
        return filtered.isEmpty ? windows : filtered
    }

    public func ringFraction(forModel model: String?, displayName: String? = nil) -> Double? {
        relevantWindows(forModel: model, displayName: displayName).map(\.fraction).max()
    }

    private enum WindowScope {
        case shared
        case antigravityGemini
        case antigravityThirdParty
        case claudeOpus
        case claudeSonnet
    }

    public static func windowApplies(
        id: String,
        label: String,
        toModel model: String?,
        displayName: String? = nil
    ) -> Bool {
        let signals = [model, displayName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !signals.isEmpty else { return true }

        let scope = windowScope(id: id, label: label)
        if scope == .shared { return true }

        let hasGemini = signals.contains { $0.contains("gemini") }
        let hasOrchestrator = signals.contains { $0.contains("orchestrator") }
        let thirdPartyTokens = ["claude", "opus", "sonnet", "haiku", "gpt", "openai"]
        let hasThirdParty = signals.contains { signal in
            thirdPartyTokens.contains { signal.contains($0) }
        }
        let isGeminiModel = hasGemini || (hasOrchestrator && !hasThirdParty)
        let isThirdPartyModel = hasThirdParty && !hasGemini

        let hasOpus = signals.contains { $0.contains("opus") }
        let hasSonnet = signals.contains { $0.contains("sonnet") }
        let hasHaiku = signals.contains { $0.contains("haiku") }
        let knownClaudeFamily = hasOpus || hasSonnet || hasHaiku

        switch scope {
        case .shared:
            return true
        case .antigravityGemini:
            return !isThirdPartyModel
        case .antigravityThirdParty:
            return !isGeminiModel
        case .claudeOpus:
            return !knownClaudeFamily || hasOpus
        case .claudeSonnet:
            return !knownClaudeFamily || hasSonnet
        }
    }

    private static func windowScope(id: String, label: String) -> WindowScope {
        let loweredID = id.lowercased()
        if let slash = loweredID.firstIndex(of: "/") {
            let prefix = loweredID[..<slash]
            if prefix == "antigravity" || prefix == "agy" {
                let bucket = loweredID[loweredID.index(after: slash)...]
                if bucket == "gemini" || bucket.hasPrefix("gemini-") || bucket.hasPrefix("gemini_") {
                    return .antigravityGemini
                }
                if bucket == "3p" || bucket.hasPrefix("3p-") || bucket.hasPrefix("3p_") {
                    return .antigravityThirdParty
                }
                let loweredLabel = label.lowercased()
                if loweredLabel.contains("gemini") {
                    return .antigravityGemini
                }
                if loweredLabel.contains("claude") || loweredLabel.contains("gpt") {
                    return .antigravityThirdParty
                }
                return .shared
            }
        }
        if loweredID == "seven_day_opus" { return .claudeOpus }
        if loweredID == "seven_day_sonnet" { return .claudeSonnet }
        return .shared
    }

    static func canonicalAntigravityLabel(id: String, rawLabel: String?) -> String? {
        let loweredID = id.lowercased()
        let canonical: String
        let aliases: [String]
        switch loweredID {
        case "antigravity/gemini-5h", "agy/gemini-5h":
            canonical = "Gemini · 5-Hour"
            aliases = ["", loweredID, "gemini-5h", "Gemini · 5-Hour", "Gemini · 5 小时"]
        case "antigravity/gemini-weekly", "agy/gemini-weekly":
            canonical = "Gemini · Weekly"
            aliases = ["", loweredID, "gemini-weekly", "Gemini · Weekly", "Gemini · 本周"]
        case "antigravity/3p-5h", "agy/3p-5h":
            canonical = "Claude/GPT · 5-Hour"
            aliases = ["", loweredID, "3p-5h", "Claude/GPT · 5-Hour", "Claude/GPT · 5 小时"]
        case "antigravity/3p-weekly", "agy/3p-weekly":
            canonical = "Claude/GPT · Weekly"
            aliases = ["", loweredID, "3p-weekly", "Claude/GPT · Weekly", "Claude/GPT · 本周"]
        default:
            return nil
        }
        guard let rawLabel else { return L10n.tr(canonical) }
        let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if aliases.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return L10n.tr(canonical)
        }
        return nil
    }

    static func fallbackLabel(_ id: String) -> String {
        if let antigravity = canonicalAntigravityLabel(id: id, rawLabel: nil) {
            return antigravity
        }
        if id.hasSuffix("/primary") { return L10n.tr("Primary window") }
        if id.hasSuffix("/secondary") { return L10n.tr("Secondary window") }
        return id
    }
    static func order(_ id: String) -> String {
        switch id {
        case "five_hour", "codex/primary", "go/rolling", "kimi/five_hour",
            "antigravity/gemini-5h", "agy/gemini-5h": "0"
        case "antigravity/gemini-weekly", "agy/gemini-weekly": "0b"
        case "seven_day", "codex/secondary", "go/weekly", "kimi/weekly",
            "antigravity/3p-5h", "agy/3p-5h", "grok/weekly": "1"
        case "antigravity/3p-weekly", "agy/3p-weekly": "1b"
        case "go/monthly", "kimi/monthly_total", "grok/monthly": "2"
        case "kimi/monthly_code", "grok/credits": "3"
        default: "4/\(id)"
        }
    }
}
