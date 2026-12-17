import Foundation
import Testing

@testable import TexoCore

@Suite("偏好设置")
struct SettingsTests {
    private func scratch() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-settings-\(UUID().uuidString)")
            .appendingPathComponent("settings.json")
    }

    @Test("没配默认页面就是没有，新 tab 走空白页那条路")
    func noHomePageMeansBlank() {
        var settings = AppSettings()
        #expect(settings.newTabURL == nil)

        settings.homePage = "   "
        #expect(settings.newTabURL == nil)
    }

    @Test("补 scheme 留到用的时候，存的是用户敲的原文")
    func theSchemeIsCompletedOnUseNotOnSave() {
        var settings = AppSettings()
        settings.homePage = "github.com"
        #expect(settings.homePage == "github.com", "设置框里该显示他写的那串")
        #expect(settings.newTabURL == "https://github.com")

        settings.homePage = "localhost:3000"
        #expect(settings.newTabURL == "http://localhost:3000")
    }

    @Test("存得下、读得回")
    func roundTrips() {
        let url = scratch()
        var settings = AppSettings()
        settings.homePage = "https://ghostty.org"
        AppSettingsStore.save(settings, to: url)

        #expect(AppSettingsStore.load(from: url) == settings)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @Test("旧版内核设置键（webEngine / webKitSites / chromiumSites）读时忽略")
    func legacyWebEngineKeysAreIgnored() throws {
        let custom = try JSONDecoder().decode(
            AppSettings.self,
            from: Data(#"{"homePage": "example.com", "webEngine": "webkit", "webKitSites": ["bilibili.com"], "chromiumSites": ["x.com"]}"#.utf8)
        )
        #expect(custom.homePage == "example.com")
    }

    @Test("撤掉的键读时忽略，不把整份配置判损坏")
    func retiredKeysAreIgnored() throws {
        let legacy = scratch()
        try FileManager.default.createDirectory(
            at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"homePage":"example.com","agentDefaultView":"rich","agentRememberView":false,"newSessionProgram":"claude","syncWebTabs":true}"#.utf8)
            .write(to: legacy)
        #expect(AppSettingsStore.load(from: legacy).homePage == "example.com")
    }

    @Test("画中画那一勾缺键就是开着，写了 false 才关")
    func autoPictureInPictureDefaultsToOn() throws {
        let missing = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(missing.webAutoPictureInPicture, "上一版的 settings.json 没有这个键，升级之后功能该直接在")
        let off = try JSONDecoder().decode(
            AppSettings.self, from: Data(#"{"webAutoPictureInPicture": false}"#.utf8)
        )
        #expect(!off.webAutoPictureInPicture)
    }

    @Test("文件不存在就是一份默认设置，不是错误")
    func aMissingFileIsJustDefaults() {
        #expect(AppSettingsStore.load(from: scratch()) == AppSettings())
    }

    @Test("坏文件留证再退回默认")
    func aCorruptFileIsSetAside() throws {
        let url = scratch()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try "{ 这不是 JSON".write(to: url, atomically: true, encoding: .utf8)

        #expect(AppSettingsStore.load(from: url) == AppSettings())
        #expect(FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @Test("偏好和侧边栏布局各存各的文件")
    func settingsDoNotShareAFileWithTheLayout() {
        #expect(AppSettingsStore.defaultURL() != SidebarLayoutStore.defaultURL())
        #expect(AppSettingsStore.defaultURL().lastPathComponent == "settings.json")
    }

    @Test("旧 Claude 显示和启动方式不再进入新偏好，其他配置正常读取")
    func legacyClaudePreferencesAreIgnored() throws {
        for legacy in [
            #"{"claudeAgentsEnabled":false,"claudeLaunchMode":"tmux","homePage":"https://example.com"}"#,
            #"{"claudeAgentsEnabled":true,"claudeLaunchMode":"panel","homePage":"https://example.com"}"#,
            #"{"claudeAgentsEnabled":"old","claudeLaunchMode":42,"homePage":"https://example.com"}"#,
        ] {
            let settings = try JSONDecoder().decode(AppSettings.self, from: Data(legacy.utf8))
            #expect(settings.homePage == "https://example.com")
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as! [String: Any]
            #expect(encoded["claudeAgentsEnabled"] == nil)
            #expect(encoded["claudeLaunchMode"] == nil)
        }
    }

    @Test("旧 Claude 偏好不会把正常文件判损坏，保存后保留其他设置")
    func legacyClaudePreferencesDoNotCorruptTheSettingsFile() throws {
        let url = scratch()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"claudeAgentsEnabled":false,"claudeLaunchMode":"tmux","homePage":"https://example.com"}"#.utf8).write(to: url)
        let settings = AppSettingsStore.load(from: url)
        #expect(settings.homePage == "https://example.com")
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
        AppSettingsStore.save(settings, to: url)
        #expect(AppSettingsStore.load(from: url).homePage == "https://example.com")
    }

    @Test("旧 Claude 启动偏好和界面版订阅确认均可读入并在下次保存时移除")
    func retiredClaudeBackend() throws {
        for backend in ["legacy_tmux", "tui", "panel", "raw_terminal"] {
            let data = Data(#"{"claudeBackend":"\#(backend)","claudePanelOAuthConfirmed":true}"#.utf8)
            let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
            #expect(decoded == AppSettings())
            let saved = try JSONEncoder().encode(decoded)
            let object = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
            #expect(object["claudeBackend"] == nil)
            #expect(object["claudePanelOAuthConfirmed"] == nil)
        }
    }

    @Test("外观：默认跟随系统，旧文件缺键和认不出的值都读作跟随系统，存盘往返不丢")
    func appearanceDefaultsToSystemAndRoundTrips() throws {
        #expect(AppSettings().appearance == .system)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(legacy.appearance == .system)
        let unknown = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"appearance":"sepia"}"#.utf8))
        #expect(unknown.appearance == .system)
        var dark = AppSettings()
        dark.appearance = .dark
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(dark))
        #expect(decoded.appearance == .dark)
    }

    @Test("运行时不让 Mac 休眠：默认关，旧文件缺键读作关，存盘往返不丢")
    func preventSystemSleepDefaultsOffAndRoundTrips() throws {
        #expect(!AppSettings().preventSystemSleep)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"homePage":"a.example"}"#.utf8))
        #expect(!legacy.preventSystemSleep)
        #expect(legacy.homePage == "a.example")

        let url = scratch()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var on = AppSettingsStore.load(from: url)
        on.preventSystemSleep = true
        #expect(on != AppSettings())
        AppSettingsStore.save(on, to: url)
        #expect(AppSettingsStore.load(from: url).preventSystemSleep)
    }

    @Test("本机 Claude 鉴权检测区分消费级 OAuth 与 API Key / Bedrock / Vertex")
    func claudeAuthDetectionDistinguishesOAuthAndAPI() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("texo-claude-auth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let configDir = root.appendingPathComponent(".claude", isDirectory: true)
        let metadataURL = root.appendingPathComponent(".claude.json")
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)

        #expect(ClaudeAuthMode.detectLocal(environment: [:], configDir: configDir, metadataURL: metadataURL) == .unknown)

        try Data(#"{"oauthAccount":{"accountUuid":"acc-123"}}"#.utf8).write(to: metadataURL)
        #expect(ClaudeAuthMode.detectLocal(environment: [:], configDir: configDir, metadataURL: metadataURL) == .oauth)

        try Data(#"{"env":{"CLAUDE_CODE_USE_VERTEX":"0"}}"#.utf8).write(to: configDir.appendingPathComponent("settings.json"))
        #expect(ClaudeAuthMode.detectLocal(environment: [:], configDir: configDir, metadataURL: metadataURL) == .oauth)

        #expect(ClaudeAuthMode.detectLocal(
            environment: ["ANTHROPIC_API_KEY": "sk-ant-test"],
            configDir: configDir,
            metadataURL: metadataURL
        ) == .apiKey)

        try Data(#"{"env":{"CLAUDE_CODE_USE_BEDROCK":"1"}}"#.utf8).write(to: configDir.appendingPathComponent("settings.json"))
        #expect(ClaudeAuthMode.detectLocal(environment: [:], configDir: configDir, metadataURL: metadataURL) == .bedrock)

        try Data(#"{"apiKeyHelper":"/usr/local/bin/helper"}"#.utf8).write(to: configDir.appendingPathComponent("settings.json"))
        #expect(ClaudeAuthMode.detectLocal(environment: [:], configDir: configDir, metadataURL: metadataURL) == .apiKey)
    }

    @Test("工作区隔离偏好默认 CoW 且不自动开启，支持切换、落盘和未知值回退")
    func isolationSettingsDefaultRoundTripAndFallback() throws {
        let missing = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(missing.isolationMode == .cow)
        #expect(!missing.isolateNewSessionsByDefault)

        let unknown = try JSONDecoder().decode(
            AppSettings.self,
            from: Data(#"{"isolationMode":"future_backend","isolateNewSessionsByDefault":true}"#.utf8)
        )
        #expect(unknown.isolationMode == .cow)
        #expect(unknown.isolateNewSessionsByDefault)

        let url = scratch()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var settings = AppSettings()
        settings.isolationMode = .worktree
        settings.isolateNewSessionsByDefault = true
        AppSettingsStore.save(settings, to: url)

        let loaded = AppSettingsStore.load(from: url)
        #expect(loaded.isolationMode == .worktree)
        #expect(loaded.isolateNewSessionsByDefault)
    }

    @Test("Agent 顺序缺键为空（默认顺序），坏值不让整份设置作废，保存后读得回")
    func agentOrderDefaultRoundTripAndFallback() throws {
        let missing = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"homePage":"a.com"}"#.utf8))
        #expect(missing.agentOrder.isEmpty)
        let broken = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"agentOrder":7,"homePage":"a.com"}"#.utf8))
        #expect(broken.agentOrder.isEmpty && broken.homePage == "a.com")

        let url = scratch()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var settings = AppSettings()
        settings.agentOrder = ["codexPanel", "futureAgent", "claudePanel"]
        AppSettingsStore.save(settings, to: url)
        #expect(AppSettingsStore.load(from: url).agentOrder == ["codexPanel", "futureAgent", "claudePanel"])
    }

    @Test("旧 syncSidebar 键读时忽略，再保存不再写出，其他配置正常读取")
    func legacySyncSidebarIsIgnored() throws {
        for raw in [
            #"{"syncSidebar":false,"homePage":"https://example.com"}"#,
            #"{"syncSidebar":true,"homePage":"https://example.com"}"#,
            #"{"syncSidebar":"legacy","homePage":"https://example.com"}"#,
        ] {
            let settings = try JSONDecoder().decode(AppSettings.self, from: Data(raw.utf8))
            #expect(settings.homePage == "https://example.com")
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as! [String: Any]
            #expect(encoded["syncSidebar"] == nil)
        }
    }

}
