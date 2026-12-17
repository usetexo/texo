import Foundation

/// Public menu values only. A choice carries its saved endpoint so selecting a
/// model never borrows the task provider's credentials or guesses its route.
public struct CtxAgentReviewModelGroup: Equatable, Sendable, Identifiable {
    public var provider: String
    public var baseURL: String
    public var title: String
    public var models: [String]
    public var preferredModel: String
    public var id: String { provider + "\n" + baseURL }

    public static func make(channels: [CtxAgentProviderSettings], models: [String],
                            currentProvider: String, currentBaseURL: String, currentModel: String, suggestedReview: CtxAgentReviewSettings? = nil) -> [Self] {
        let available = channels.filter { $0.hasKey || $0.provider == "opencode-zen" }
        return available.map { channel in
            let sameEndpoint = channel.provider == currentProvider
                && channel.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    == currentBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let prefix = channel.provider == "opencode-go" ? "opencode-go/"
                : channel.provider == "opencode-zen" ? "opencode/" : nil
            var ids: [String] = []
            func append(_ id: String) {
                let value = prefix.flatMap { id.hasPrefix($0) ? String(id.dropFirst($0.count)) : nil } ?? id
                if !value.isEmpty && !ids.contains(value) { ids.append(value) }
            }
            for id in models {
                if sameEndpoint, let prefix, id.hasPrefix(prefix) { append(id) }
                else if sameEndpoint && !id.hasPrefix("opencode-go/") && !id.hasPrefix("opencode/") { append(id) }
            }
            if sameEndpoint { append(currentModel) }
            append(channel.model)
            if let review = suggestedReview, review.provider == channel.provider,
               review.baseURL?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                == channel.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")), let model = review.model {
                append(model)
            }
            let duplicate = available.filter { $0.provider == channel.provider }.count > 1
            let host = URLComponents(string: channel.baseURL)?.host ?? channel.baseURL
            let sameHost = available.filter { $0.provider == channel.provider
                && URLComponents(string: $0.baseURL)?.host == host }.count > 1
            let suffix = host + (sameHost ? (URLComponents(string: channel.baseURL)?.path ?? "") : "")
            return Self(provider: channel.provider, baseURL: channel.baseURL,
                        title: channel.name + (duplicate ? " · " + suffix : ""), models: ids, preferredModel: channel.model)
        }
    }

    public func select(_ model: String, in settings: inout CtxAgentReviewSettings) {
        settings.provider = provider
        settings.baseURL = baseURL
        settings.model = model
    }
}

public extension CtxAgentReviewSettings {
    func validationMessage(global: Bool) -> String? {
        guard !(global ? validGlobal : valid) else { return nil }
        return global && (provider == nil || model == nil)
            ? "请选择已保存的供应商和审核模型，或恢复自动选择。"
            : "请检查高级参数：过滤 1–8192、复核 64–32768、超时 1–120 秒、温度 0–1。"
    }
    var hasModelOverride: Bool { model != nil || provider != nil || baseURL != nil }
    var hasCustomParameters: Bool {
        var parameters = self
        parameters.model = nil; parameters.provider = nil; parameters.baseURL = nil
        return parameters != Self()
    }
    var isCustomized: Bool { self != Self() }

    func modelLabel(currentProvider: String, groups: [CtxAgentReviewModelGroup] = []) -> String? {
        guard let model else { return nil }
        if let group = groups.first(where: { $0.provider == provider && $0.baseURL == baseURL }) {
            return group.title + " · " + model
        }
        if provider == nil && currentProvider.hasPrefix("opencode-") {
            for (prefix, name) in [("opencode-go/", "OpenCode Go"), ("opencode/", "OpenCode Zen")] where model.hasPrefix(prefix) {
                return name + " · " + String(model.dropFirst(prefix.count))
            }
        }
        return CtxAgentProviderSettings.name(provider ?? currentProvider) + " · " + model
    }

    /// Reset the advanced fields without changing the selected model/channel.
    mutating func resetParameters() {
        let defaults = Self()
        filterTokens = defaults.filterTokens; reviewTokens = defaults.reviewTokens
        filterEffort = defaults.filterEffort; reviewEffort = defaults.reviewEffort
        timeoutSeconds = defaults.timeoutSeconds; temperature = defaults.temperature
    }
}
