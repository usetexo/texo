import Foundation
import Testing
@testable import TexoCore

@Suite("texo agent 设置桥接")
struct CtxAgentSettingsTests {
    @Test("真实 CLI 保存、读取、私有权限与密钥隔离", .enabled(if: ProcessInfo.processInfo.environment["TEXO_TEST_BINARY"] != nil))
    func realSettingsBridge() async throws {
        guard let binary = ProcessInfo.processInfo.environment["TEXO_TEST_BINARY"] else {
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-settings-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        try Data("{}".utf8).write(to: config)
        let executable = URL(fileURLWithPath: binary)
        let shown = try await CtxAgentSettingsClient.call(binary: executable, command: .show, configurationURL: config)
        #expect(shown.configuration?.hasKey == false)
        let key = "literal-$(`not-a-command`)-secret"
        var review = CtxAgentReviewSettings(); review.model = "review-model"; review.filterTokens = 17
        review.filterEffort = "none"; review.reviewEffort = "low"
        let draft = CtxAgentSettingsDraft(provider: "openai-responses", baseURL: "https://example.invalid/v1", model: "selected-model", apiKey: key, permissionReview: review)
        let saved = try await CtxAgentSettingsClient.call(binary: executable, command: .save, draft: draft, configurationURL: config)
        #expect(saved.configuration?.model == "selected-model")
        #expect(saved.configuration?.permissionReview == review)
        #expect(saved.configuration?.hasKey == true)
        #expect(saved.configuration?.path == config.path)
        let encoded = try JSONEncoder().encode(saved.configuration)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(key))
        let permissions = try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        let changed = CtxAgentSettingsDraft(provider: "openai-responses", baseURL: "https://example.invalid/v1", model: "next-model", apiKey: "")
        _ = try await CtxAgentSettingsClient.call(binary: executable, command: .save, draft: changed, configurationURL: config)
        let reloaded = try await CtxAgentSettingsClient.call(binary: executable, command: .show, configurationURL: config)
        #expect(reloaded.configuration?.model == "next-model")
        #expect(reloaded.configuration?.permissionReview == review)
        #expect(reloaded.configuration?.hasKey == true)
    }

    @Test("全局审核通过真实 CLI 保存，供应商覆盖保持独立", .enabled(if: ProcessInfo.processInfo.environment["TEXO_TEST_BINARY"] != nil))
    func globalSettingsBridge() async throws {
        guard let binary = ProcessInfo.processInfo.environment["TEXO_TEST_BINARY"] else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-global-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.json")
        try Data(#"{"provider_profiles":[{"provider":"openai","base_url":"https://review.invalid/v1","model":"audit","api_key":"review-key"}]}"#.utf8).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        var global = CtxAgentReviewSettings()
        global.provider = "openai"; global.baseURL = "https://review.invalid/v1"; global.model = "audit"
        #expect(global.validGlobal)
        var incomplete = global; incomplete.provider = nil; incomplete.baseURL = nil
        #expect(!incomplete.validGlobal)
        let draft = CtxAgentSettingsDraft(provider: "openai", baseURL: "https://task.invalid/v1", model: "task", apiKey: "task-key",
                                          permissionReview: .init(), globalPermissionReview: global)
        let saved = try await CtxAgentSettingsClient.call(binary: URL(fileURLWithPath: binary), command: .save, draft: draft, configurationURL: config)
        #expect(saved.configuration?.globalPermissionReview == global)
        #expect(saved.configuration?.defaultPermissionReview == global)
        #expect(saved.configuration?.permissionReview == .init())
        let encoded = String(decoding: try JSONEncoder().encode(saved.configuration), as: UTF8.self)
        #expect(!encoded.contains("review-key") && !encoded.contains("task-key"))
        let legacy = CtxAgentSettingsDraft(provider: "openai", baseURL: "https://task.invalid/v1", model: "next", apiKey: "")
        let retained = try await CtxAgentSettingsClient.call(binary: URL(fileURLWithPath: binary), command: .save, draft: legacy, configurationURL: config)
        #expect(retained.configuration?.globalPermissionReview == global)
    }

    @Test("独立审核渠道的字段完整编解码并校验")
    func independentReviewChannelRoundtrip() throws {
        let data = Data(#"{"provider":"kimi-code","base_url":"https://api.kimi.com/coding/v1","model":"k3.1-pro","filter_tokens":8192,"review_tokens":2048,"timeout_seconds":20}"#.utf8)
        let review = try JSONDecoder().decode(CtxAgentReviewSettings.self, from: data)
        #expect(review.provider == "kimi-code")
        #expect(review.baseURL == "https://api.kimi.com/coding/v1")
        #expect(review.valid)
        #expect(try JSONDecoder().decode(CtxAgentReviewSettings.self, from: JSONEncoder().encode(review)) == review)
        var missingModel = review; missingModel.model = nil
        #expect(!missingModel.valid)
        var incomplete = review; incomplete.baseURL = nil
        #expect(!incomplete.valid)
        var unknown = review; unknown.baseURL = "https://other.invalid/v1"
        #expect(unknown.valid) // The agent owns the authoritative saved-channel check.
    }

    @Test("多供应商元数据解码及私有字段隔离")
    func providerMetadata() throws {
        let data = Data(#"{"provider":"qianfan-token-plan","base_url":"https://qianfan.baidubce.com/v2/tokenplan/personal","model":"glm-5.3","has_key":true,"providers":[{"provider":"opencode-go","base_url":"https://opencode.ai/zen/go/v1","model":"kimi-k2.6","has_key":true},{"provider":"qianfan-token-plan","base_url":"https://qianfan.baidubce.com/v2/tokenplan/personal","model":"glm-5.3","has_key":true}]}"#.utf8)
        let snapshot = try JSONDecoder().decode(CtxAgentSettingsSnapshot.self, from: data)
        #expect(snapshot.providers?.map(\.name) == ["OpenCode Go", "Baidu Qianfan Token Plan"])
        #expect(snapshot.providers?.map(\.id).count == 2)
        #expect(try JSONDecoder().decode(CtxAgentSettingsSnapshot.self, from: JSONEncoder().encode(snapshot)) == snapshot)
    }

    @Test("Kimi Coding Plan 元数据保留独立供应商名称与地址")
    func kimiCodeMetadata() throws {
        let data = Data(#"{"provider":"kimi-code","base_url":"https://api.kimi.com/coding/v1","model":"kimi-for-coding","has_key":true,"providers":[{"provider":"kimi-code","base_url":"https://api.kimi.com/coding/v1","model":"kimi-for-coding","has_key":true}]}"#.utf8)
        let snapshot = try JSONDecoder().decode(CtxAgentSettingsSnapshot.self, from: data)
        #expect(snapshot.providers?.first?.name == "Kimi Coding Plan")
        #expect(snapshot.providers?.first?.id == "kimi-code:https://api.kimi.com/coding/v1")
        #expect(try JSONDecoder().decode(CtxAgentSettingsSnapshot.self, from: JSONEncoder().encode(snapshot)) == snapshot)
    }

    @Test("启动失败只显示可读错误")
    func launchFailure() async {
        do {
            _ = try await CtxAgentSettingsClient.call(binary: URL(fileURLWithPath: "/nonexistent/texo-agent"), command: .show)
            Issue.record("不应启动成功")
        } catch { #expect(error.localizedDescription.contains("Could not start")) }
    }
}
