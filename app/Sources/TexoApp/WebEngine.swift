import AppKit
import CEFBridge
import TexoCore
import os

enum WebEngine: String {
    case chromium

    private static let logger = Logger(subsystem: "com.usetexo.app", category: "WebEngine")

    @MainActor private(set) static var current: WebEngine = .chromium

    @MainActor private(set) static var isReady: Bool = false

    var usesChromiumAPI: Bool { true }
    var label: String { "Chromium" }

    @MainActor static var automationEngine: WebEngine { .chromium }

    @MainActor static var chromiumAvailable: Bool { isReady && current == .chromium }

    @MainActor static func preferred(settings _: AppSettings) -> WebEngine {
        current
    }

    @MainActor static func listed(url _: String, settings _: AppSettings) -> WebEngine? {
        nil
    }

    @MainActor static func resolve(url _: String, settings _: AppSettings) -> WebEngine {
        current
    }

    @MainActor
    static var agentChromiumBundled: Bool {
        guard let directory = ProcessInfo.processInfo.environment["TEXO_CHROMIUM_FRAMEWORKS"] ?? Bundle.main.privateFrameworksPath else { return false }
        return FileManager.default.fileExists(atPath: directory + "/Chromium Embedded Framework.framework/Chromium Embedded Framework")
    }

    @MainActor
    static func prepareApplication() {
        if agentChromiumBundled { CTXChromium.prepareApplication() }
    }

    @MainActor
    static func ensureAgentChromium() -> Bool {
        if isReady { return true }
        bootstrap(forAutomation: true)
        return isReady
    }

    @MainActor
    static func bootstrap(rootCache: String? = nil, forAutomation: Bool = false) {
        let environment = ProcessInfo.processInfo.environment
        guard let frameworks = environment["TEXO_CHROMIUM_FRAMEWORKS"] ?? Bundle.main.privateFrameworksPath else {
            logger.error("不在 app bundle 里，无法启动 Chromium")
            isReady = false
            return
        }
        let framework = "\(frameworks)/Chromium Embedded Framework.framework/Chromium Embedded Framework"
        guard FileManager.default.fileExists(atPath: framework) else {
            logger.error("bundle 里没带 Chromium：\(framework, privacy: .public)")
            isReady = false
            return
        }
        let helper = "\(frameworks)/Texo Helper.app/Contents/MacOS/Texo Helper"
        let frameworksURL = URL(fileURLWithPath: frameworks)
        let mainBundle: String? = frameworksURL.lastPathComponent == "Frameworks"
            && frameworksURL.deletingLastPathComponent().lastPathComponent == "Contents"
            ? frameworksURL.deletingLastPathComponent().deletingLastPathComponent().path : nil
        do {
            try CTXChromium.bootstrap(
                withFrameworksDirectory: frameworks,
                helperExecutable: helper,
                mainBundle: mainBundle,
                rootCache: rootCache ?? chromiumRoot,
                locale: preferredLocale
            )
            current = .chromium
            isReady = true
            logger.notice("Chromium \(CTXChromium.chromiumVersion(), privacy: .public) 已起来")
        } catch {
            logger.error("Chromium 启动失败：\(error.localizedDescription, privacy: .public)")
            isReady = false
        }
    }

    static var chromiumRoot: String { "\(Paths.root())/chromium" }

    static func chromiumCachePath(profile: String?) -> String? {
        guard let profile, let id = UUID(uuidString: profile) else { return nil }
        return "\(chromiumRoot)/profile-\(id.uuidString.lowercased())"
    }

    private static var preferredLocale: String? {
        guard let first = Locale.preferredLanguages.first else { return nil }
        let locale = Locale(identifier: first)
        guard let language = locale.language.languageCode?.identifier else { return first }
        if let region = locale.region?.identifier { return "\(language)-\(region)" }
        return language
    }
}
