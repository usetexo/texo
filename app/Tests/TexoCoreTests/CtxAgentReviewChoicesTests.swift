import Foundation
import Testing
@testable import TexoCore

@Suite("Auto 审核简化选择")
struct CtxAgentReviewChoicesTests {
    private func channel(_ provider: String, _ base: String, _ model: String) throws -> CtxAgentProviderSettings {
        let raw: [String: Any] = ["provider":provider, "base_url":base, "model":model, "has_key":true]
        return try JSONDecoder().decode(CtxAgentProviderSettings.self, from: JSONSerialization.data(withJSONObject: raw))
    }

    @Test("选择跨供应商模型时携带完整渠道并保留高级参数")
    func selectionPreservesParametersAndRoute() throws {
        let go = try channel("opencode-go", "https://opencode.ai/zen/go/v1", "deepseek-v4.1-flash")
        let groups = CtxAgentReviewModelGroup.make(channels: [go], models: ["k3.1-pro"],
            currentProvider: "kimi-code", currentBaseURL: "https://api.kimi.com/coding/v1", currentModel: "k3.1-pro")
        var review = CtxAgentReviewSettings()
        review.filterTokens = 4096; review.timeoutSeconds = 35; review.reviewEffort = "low"
        groups[0].select("deepseek-v4.1-flash", in: &review)
        #expect(review.provider == "opencode-go" && review.baseURL == go.baseURL)
        #expect(review.model == "deepseek-v4.1-flash")
        #expect(review.filterTokens == 4096 && review.timeoutSeconds == 35 && review.reviewEffort == "low")
        #expect(review.validGlobal)
        review.resetParameters()
        #expect(!review.hasCustomParameters && review.hasModelOverride)
        #expect(review.filterTokens == 2048 && review.reviewTokens == 8192 && review.timeoutSeconds == 120)
        #expect(review.provider == "opencode-go" && review.model == "deepseek-v4.1-flash")
        #expect(try JSONDecoder().decode(CtxAgentReviewSettings.self, from: JSONEncoder().encode(review)) == review)
    }

    @Test("显式旧预算保留，恢复默认只替换参数不改变审核渠道")
    func legacyBudgetsStayExplicitUntilReset() throws {
        let raw = #"{"provider":"openai","base_url":"https://gateway.example/v1","model":"audit","filter_tokens":2048,"review_tokens":2048,"timeout_seconds":20}"#
        var review = try JSONDecoder().decode(CtxAgentReviewSettings.self, from: Data(raw.utf8))
        #expect(review.validGlobal && review.hasCustomParameters)
        #expect(review.reviewTokens == 2048 && review.timeoutSeconds == 20)
        let saved = try JSONDecoder().decode(CtxAgentReviewSettings.self, from: JSONEncoder().encode(review))
        #expect(saved == review)
        review.resetParameters()
        #expect(review.reviewTokens == 8192 && review.timeoutSeconds == 120)
        #expect(review.provider == saved.provider && review.baseURL == saved.baseURL && review.model == saved.model)
        #expect(!review.hasCustomParameters && review.validGlobal)
    }

    @Test("主模型目录不混进其他供应商或同供应商的其他地址")
    func catalogsStayOnTheirEndpoint() throws {
        let channels = try [channel("kimi-code", "https://api.kimi.com/coding/v1", "k3.1-pro"),
                            channel("kimi-code", "https://api.kimi.ai/coding/v1", "kimi-for-coding"),
                            channel("opencode-go", "https://opencode.ai/zen/go/v1", "deepseek-v4.1-flash")]
        let groups = CtxAgentReviewModelGroup.make(channels: channels, models: ["k3", "k3", "k3.1-pro"],
            currentProvider: "kimi-code", currentBaseURL: "https://api.kimi.com/coding/v1/", currentModel: "k3.1-pro")
        #expect(groups[0].models == ["k3", "k3.1-pro"])
        #expect(groups[1].models == ["kimi-for-coding"])
        #expect(groups[2].models == ["deepseek-v4.1-flash"])
        #expect(groups[0].title != groups[1].title)
    }

    @Test("Go 前缀正确去除，Zen 模型不进入 Go 请求")
    func opencodePrefixes() throws {
        let go = try channel("opencode-go", "https://opencode.ai/zen/go/v1", "kimi-k3")
        let groups = CtxAgentReviewModelGroup.make(channels: [go],
            models: ["opencode-go/deepseek-v4.1-flash", "opencode/big-pickle", "kimi-k3"],
            currentProvider: "opencode-go", currentBaseURL: go.baseURL, currentModel: "kimi-k3")
        #expect(groups[0].models == ["deepseek-v4.1-flash", "kimi-k3"])
        var legacy = CtxAgentReviewSettings(); legacy.model = "opencode-go/deepseek-v4.1-flash"
        #expect(legacy.modelLabel(currentProvider: "opencode-zen") == "OpenCode Go · deepseek-v4.1-flash")
        #expect(legacy.model == "opencode-go/deepseek-v4.1-flash")
    }

    @Test("后端声明的默认模型补入其精确渠道，不从主模型猜测")
    func suggestedDefault() throws {
        let go = try channel("opencode-go", "https://opencode.ai/zen/go/v1", "kimi-k3")
        var suggested = CtxAgentReviewSettings()
        suggested.provider = "opencode-go"; suggested.baseURL = go.baseURL; suggested.model = "deepseek-v4.1-flash"
        let groups = CtxAgentReviewModelGroup.make(channels: [go], models: [], currentProvider: "kimi-code",
            currentBaseURL: "https://api.kimi.com/coding/v1", currentModel: "k3.1-pro", suggestedReview: suggested)
        #expect(groups[0].models == ["kimi-k3", "deepseek-v4.1-flash"])
        #expect(groups[0].preferredModel == "kimi-k3")
        #expect(CtxAgentReviewModelGroup.make(channels: [], models: ["k3.1-pro"], currentProvider: "kimi-code",
            currentBaseURL: "https://api.kimi.com/coding/v1", currentModel: "k3.1-pro").isEmpty)
    }

    @Test("同域名不同地址可区分；只改参数仍显示跟随默认")
    func endpointNamesAndParameterOnlyOverride() throws {
        let channels = try [channel("openai", "https://gateway.example/v1", "audit"),
                            channel("openai", "https://gateway.example/v2", "audit")]
        let groups = CtxAgentReviewModelGroup.make(channels: channels, models: [], currentProvider: "openai",
            currentBaseURL: channels[0].baseURL, currentModel: "task")
        #expect(groups[0].title != groups[1].title && groups[0].id != groups[1].id)
        var review = CtxAgentReviewSettings(); review.timeoutSeconds = 35
        #expect(review.isCustomized && review.hasCustomParameters && !review.hasModelOverride)
        #expect(review.modelLabel(currentProvider: "openai", groups: groups) == nil)
        groups[1].select("audit", in: &review)
        #expect(review.modelLabel(currentProvider: "openai", groups: groups)?.contains("/v2") == true)
    }

    @Test("没有凭据的渠道不冒充可选模型，Zen 保留公开使用入口")
    func missingCredentials() throws {
        let channels = try JSONDecoder().decode([CtxAgentProviderSettings].self, from: Data(#"[{"provider":"opencode-go","base_url":"https://opencode.ai/zen/go/v1","model":"kimi-k3","has_key":false},{"provider":"opencode-zen","base_url":"https://opencode.ai/zen/v1","model":"big-pickle","has_key":false}]"#.utf8))
        let groups = CtxAgentReviewModelGroup.make(channels: channels, models: [], currentProvider: "opencode-zen",
            currentBaseURL: "https://opencode.ai/zen/v1", currentModel: "big-pickle")
        #expect(groups.map(\.provider) == ["opencode-zen"])
    }
}
