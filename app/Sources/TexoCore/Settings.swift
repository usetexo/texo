import Foundation

///
///
public enum AppAppearance: String, Codable, CaseIterable, Sendable {
    case system, light, dark

    public var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    ///
    public var homePage: String = ""

    ///
    ///
    public var webProfiles: [WebProfile] = []

    ///
    ///
    public var webIdleMinutes: Int = 60

    public var webAutoPictureInPicture: Bool = true

    ///
    ///
    ///
    public var syncServer: String = AppSettings.defaultSyncServer

    /// Distribution defaults are embedded in the signed bundle at build time.
    public static let defaultSyncServer = Bundle.main.object(forInfoDictionaryKey: "TEXO_DEFAULT_SYNC_SERVER") as? String ?? ""

    public static func telemetryEndpoint(in info: [String: Any]?) -> URL? {
        guard let value = info?["TEXO_TELEMETRY_ENDPOINT"] as? String,
              let url = URL(string: value), url.scheme == "https", let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }

    /// nil means the user has not chosen yet. No collection before explicit consent.
    public var telemetryEnabled: Bool? = nil

    /// Whether the user has dismissed the first-launch local onboarding guide.
    public var onboardingCompleted: Bool = false

    ///
    public var preventSystemSleep: Bool = false

    public var appearance: AppAppearance = .system

    public var isolationMode: IsolationMode = .cow

    public var isolateNewSessionsByDefault: Bool = false

    public var agentOrder: [String] = []

    /// Storage identity is not a preference and is never encoded as a business field.
    public var storageVersion: SettingsAuthority? = nil
    private enum CodingKeys: String, CodingKey { case homePage, webProfiles, webIdleMinutes, webAutoPictureInPicture, syncServer, telemetryEnabled, onboardingCompleted, preventSystemSleep, appearance, isolationMode, isolateNewSessionsByDefault, agentOrder }
    public static func == (a:AppSettings,b:AppSettings) -> Bool {
        a.homePage == b.homePage && a.webProfiles == b.webProfiles && a.webIdleMinutes == b.webIdleMinutes && a.webAutoPictureInPicture == b.webAutoPictureInPicture && a.syncServer == b.syncServer && a.telemetryEnabled == b.telemetryEnabled && a.onboardingCompleted == b.onboardingCompleted && a.preventSystemSleep == b.preventSystemSleep && a.appearance == b.appearance && a.isolationMode == b.isolationMode && a.isolateNewSessionsByDefault == b.isolateNewSessionsByDefault && a.agentOrder == b.agentOrder
    }
    public init() {}

    ///
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        homePage = try c.decodeIfPresent(String.self, forKey: .homePage) ?? ""
        webProfiles = try c.decodeIfPresent([WebProfile].self, forKey: .webProfiles) ?? []
        webIdleMinutes = try c.decodeIfPresent(Int.self, forKey: .webIdleMinutes) ?? 60
        webAutoPictureInPicture = try c.decodeIfPresent(Bool.self, forKey: .webAutoPictureInPicture) ?? true
        syncServer = try c.decodeIfPresent(String.self, forKey: .syncServer)
            ?? AppSettings.defaultSyncServer
        telemetryEnabled = try c.decodeIfPresent(Bool.self, forKey: .telemetryEnabled)
        onboardingCompleted = try c.decodeIfPresent(Bool.self, forKey: .onboardingCompleted) ?? false
        preventSystemSleep = try c.decodeIfPresent(Bool.self, forKey: .preventSystemSleep) ?? false
        appearance = try c.decodeIfPresent(String.self, forKey: .appearance)
            .flatMap(AppAppearance.init(rawValue:)) ?? .system
        isolationMode = try c.decodeIfPresent(String.self, forKey: .isolationMode)
            .flatMap(IsolationMode.init(rawValue:)) ?? .cow
        isolateNewSessionsByDefault = try c.decodeIfPresent(Bool.self, forKey: .isolateNewSessionsByDefault) ?? false
        agentOrder = (try? c.decodeIfPresent([String].self, forKey: .agentOrder)) ?? []
    }

    public var syncServerURL: URL? {
        let trimmed = syncServer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let text = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: text), url.host != nil else { return nil }
        return url
    }

    public var webIdleTimeout: TimeInterval? {
        webIdleMinutes > 0 ? TimeInterval(webIdleMinutes) * 60 : nil
    }

    ///
    public var newTabURL: String? {
        let trimmed = homePage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = WebAddress.normalize(trimmed)
        return normalized == WebAddress.blank ? nil : normalized
    }
}


public enum AppSettingsStore {
    ///
    public static func defaultURL() -> URL {
        URL(fileURLWithPath: Paths.root()).appendingPathComponent("settings.json")
    }

    public static func load(from url: URL = defaultURL()) -> AppSettings {
        do {return try SettingsTransactions.read(url).settings}
        catch {
            // Keep the damaged authority in place: renaming it away would reset receipts.
            if let data=try? Data(contentsOf:url),let value=try? JSONDecoder().decode(AppSettings.self,from:data){return value}
            try? FileManager.default.copyItem(at:url,to:url.appendingPathExtension("corrupt"))
            return AppSettings()
        }
    }

    ///
    public static func stamp(for url: URL = defaultURL()) -> WorkspacesStore.Stamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? Int
        else { return nil }
        return WorkspacesStore.Stamp(modified: modified, size: size)
    }

    public static func save(_ settings: AppSettings, to url: URL = defaultURL()) {
        do {
            let existed=FileManager.default.fileExists(atPath:url.path)
            guard settings.storageVersion != nil || !existed else{throw SettingsTransactions.Failure(message:"缺少原设置代次；不能覆盖现有偏好")}
            let current=try SettingsTransactions.read(url)
            let base=settings.storageVersion ?? current.authority
            let intent=try SettingsTransactions.intent(patch:SettingsTransactions.fields(settings),base:base)
            _ = try SettingsTransactions.execute(intent,url:url)
        } catch {NSLog("保存偏好设置失败：\(error)")}
    }
}
