import TexoCore
import Foundation

/// Only public configuration metadata enters panel snapshots. The key lives in form state
/// until it is sent over the existing private session connection, then is discarded.
struct CtxAgentConfigurationInfo: Codable, Sendable, Equatable {
    var provider: String
    var baseURL: String
    var model: String
    var hasKey: Bool
    var path: String?
    var permissionReview: CtxAgentReviewSettings? = nil
    var globalPermissionReview: CtxAgentReviewSettings? = nil
    var defaultPermissionReview: CtxAgentReviewSettings? = nil
    var supportsGlobalPermissionReview: Bool? = nil
    var providers: [CtxAgentProviderSettings]? = nil

    init(event: [String: Any]) {
        supportsGlobalPermissionReview = event.keys.contains("default_permission_review")
        provider = event["provider"] as? String ?? "openai"
        baseURL = event["base_url"] as? String ?? Self.defaultURL(provider)
        model = event["model"] as? String ?? ""
        hasKey = event["has_key"] as? Bool ?? false
        path = event["config_path"] as? String
        providers = Self.decode(event["providers"])
        globalPermissionReview = Self.decode(event["global_permission_review"])
        defaultPermissionReview = Self.decode(event["default_permission_review"])
        permissionReview = Self.decode(event["permission_review"])
    }

    private static func decode<Value: Decodable>(_ value: Any?) -> Value? {
        // Optional Rust settings are emitted as JSON null. JSONSerialization's
        // default writer raises an Objective-C exception for top-level scalars,
        // which Swift's try? cannot catch. Validate before calling the writer.
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    static func defaultModel(_ provider: String) -> String {
        switch provider {
        case "opencode-go": "kimi-k2.6"
        case "opencode-zen": "big-pickle"
        case "qianfan-token-plan": "qianfan-code-latest"
        case "kimi-code": "kimi-for-coding"
        default: ""
        }
    }

    static func defaultURL(_ provider: String) -> String {
        switch provider {
        case "opencode-go": "https://opencode.ai/zen/go/v1"
        case "opencode-zen": "https://opencode.ai/zen/v1"
        case "qianfan-token-plan": "https://qianfan.baidubce.com/v2/tokenplan/personal"
        case "kimi-code": "https://api.kimi.com/coding/v1"
        case "anthropic": "https://api.anthropic.com/v1"
        default: "https://api.openai.com/v1"
        }
    }
}

