import Foundation
import Testing

@testable import TexoCore

@Suite("Onboarding 与恢复卡及脱敏诊断")
struct OnboardingSupportTests {
    @Test("AppSettings.onboardingCompleted 缺省为 false，且向后兼容旧设置")
    func onboardingSettingDefaultsAndRoundTrip() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(legacy.onboardingCompleted == false)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-onboarding-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")

        var settings = AppSettingsStore.load(from: url)
        #expect(settings.onboardingCompleted == false)
        settings.onboardingCompleted = true
        AppSettingsStore.save(settings, to: url)
        #expect(AppSettingsStore.load(from: url).onboardingCompleted == true)
    }

    @Test("Onboarding CLI 扫描按优先级推荐已安装工具，未装时回退 nil")
    func cliRecommendation() {
        let none: [String: AgentToolStatus] = [
            "claude": AgentToolStatus(id: "claude", name: "Claude Code", installed: false),
            "codex": AgentToolStatus(id: "codex", name: "Codex", installed: false),
        ]
        #expect(OnboardingCLIRecommendation.detectedCLIs(from: none).isEmpty)
        #expect(OnboardingCLIRecommendation.recommendedToolID(from: none) == nil)

        let mixed: [String: AgentToolStatus] = [
            "codex": AgentToolStatus(id: "codex", name: "Codex", installed: true, version: "0.156.1"),
            "claude": AgentToolStatus(id: "claude", name: "Claude Code", installed: false),
            "opencode": AgentToolStatus(id: "opencode", name: "OpenCode", installed: true, onPath: false, version: "0.9.0"),
        ]
        let detected = OnboardingCLIRecommendation.detectedCLIs(from: mixed)
        #expect(detected.map(\.id) == ["codex", "opencode"])
        #expect(detected[0].version == "0.156.1")
        #expect(detected[1].onPath == false)
        #expect(OnboardingCLIRecommendation.recommendedToolID(from: mixed) == "codex")
    }

    @Test("Recovery Card 不可静默跳过状态机与 0600 安全卡片文件导出")
    func recoveryCardBackupFlowAndSafeFile() throws {
        var state = RecoveryBackupState()
        #expect(!state.hasSavedCard)
        #expect(!state.canRequestFinalConfirmation)
        #expect(!state.canComplete)

        state.understoodLossWarning = true
        #expect(!state.canRequestFinalConfirmation)

        state.hasDownloaded = true
        #expect(state.hasSavedCard)
        #expect(state.canRequestFinalConfirmation)
        #expect(!state.canComplete)

        state.secondaryConfirmed = true
        #expect(state.canComplete)

        let key = RecoveryKey.generate()
        let content = RecoveryCardDocument.formatText(key: key, account: "alice@example.com")
        #expect(content.contains(key.formatted))
        #expect(content.contains("alice@example.com"))
        #expect(content.contains("does not contain your master password"))

        let filename = RecoveryCardDocument.suggestedFilename(account: "alice+dev@example.com")
        #expect(filename.hasPrefix("texo-recovery-card-alice-dev-"))
        #expect(filename.hasSuffix(".txt"))

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-recovery-card-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(filename)
        try RecoveryCardDocument.writeSafeCardFile(text: content, to: file)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posix == 0o600)
        #expect(try String(contentsOf: file, encoding: .utf8) == content)
        try RecoveryCardDocument.writeSafeCardFile(text: "replacement", to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "replacement")
        let replacement = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((replacement[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("texo doctor 诊断摘要自动脱敏密钥、令牌、Recovery Key、敏感路径和会话标题")
    func diagnosticRedactionRemovesSecretsAndPaths() {
        let key = RecoveryKey.generate()
        let rawDoctor = """
        TEXO_HOME  /Users/alice/secret-workspace/.texo-home
        texo      092754f3
        hook      /Users/alice/.texo/bin/texo → /Applications/Texo.app/Contents/MacOS/texo
          Claude  4 hooks present
          OpenCode ✗ /Volumes/Private Projects/API Environment.json
        broker    092754f3  pid 12345
                  /Users/alice/projects/texo/.build-app/Texo.app/Contents/MacOS/texo-broker
        Sessions  3 active, 1 still running an older Core
                    ab12cd  0123abcd  Private Banking Prod Incident
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.secret.token
        url=https://admin:superpass123@sync.example.com/vault
        api_key=sk-proj-1234567890abcdef
        recovery=\(key.formatted)
        multiline session title and private-host.example.com
        broker    092754f3  pid 12345 /tmp/private-suffix
        """

        let summary = DiagnosticSummary.format(
            appBuild: "092754f3",
            coreBuild: "092754f3",
            osVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 5, patchVersion: 0),
            arch: "arm64",
            syncSignedIn: false,
            installedCLIs: [
                OnboardingCLIRecommendation.DetectedCLI(id: "claude", name: "Claude Code", version: "2.1.330", onPath: true),
            ],
            doctorOutput: rawDoctor
        )

        #expect(summary.contains("092754f3"))
        #expect(summary.contains("claude@2.1.330"))
        #expect(summary.contains("broker    092754f3  pid 12345"))
        #expect(summary.contains("Claude     ready"))
        #expect(summary.contains("OpenCode     needs check"))
        #expect(summary.contains("Sessions  3 active, 1 still running an older Core"))
        #expect(!summary.contains("ab12cd"))
        #expect(!summary.contains("Private Projects"))
        #expect(!summary.contains("private-host.example.com"))
        #expect(!summary.contains("private-suffix"))
        #expect(!summary.contains("/Users/alice"))
        #expect(!summary.contains("secret-workspace"))
        #expect(!summary.contains("Private Banking Prod Incident"))
        #expect(!summary.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(!summary.contains("superpass123"))
        #expect(!summary.contains("sk-proj-1234567890abcdef"))
        #expect(!summary.contains(key.formatted))
    }

    @Test("DiagnosticSummary.collectDoctorOutput 复用 texo doctor 二进制输出")
    func collectDoctorOutputRunsFixtureBinary() async throws {
        let missing = await DiagnosticSummary.collectDoctorOutput(ctxURL: nil)
        #expect(missing.contains("not found"))

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-doctor-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeCtx = dir.appendingPathComponent("texo")
        try """
        #!/bin/sh
        if [ "$1" = "doctor" ]; then
          echo "texo      deadbeef"
          echo "broker    deadbeef  pid 999"
          exit 0
        fi
        exit 1
        """.write(to: fakeCtx, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCtx.path)

        let out = await DiagnosticSummary.collectDoctorOutput(ctxURL: fakeCtx)
        #expect(out.contains("texo      deadbeef"))
        #expect(out.contains("broker    deadbeef  pid 999"))
    }
}
