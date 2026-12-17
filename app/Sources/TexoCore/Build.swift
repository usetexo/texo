import Foundation

///
///
///
///
public enum Build {
    /// The packaged display name is shared by Finder, menus and settings.
    public static let productName: String = {
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let s = Bundle.main.object(forInfoDictionaryKey: key) as? String, !s.isEmpty { return s }
        }
        return "Texo"
    }()

    public static let sha: String = {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        guard let raw, !raw.isEmpty else { return "unknown" }
        return raw
    }()

    public static let displayVersion = displayVersion(info: Bundle.main.infoDictionary ?? [:])

    static func displayVersion(info: [String: Any]) -> String {
        let build = info["CFBundleVersion"] as? String
        guard let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty else {
            return build ?? "unknown"
        }
        guard let build, !build.isEmpty else { return "v\(version)" }
        return "v\(version) (\(build))"
    }

    public static let coreSHA: String = coreSHA(info: Bundle.main.infoDictionary ?? [:])

    ///
    public static func onDiskCoreSHA(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        let sha = coreSHA(info: plist)
        return sha == "unknown" ? nil : sha
    }

    static func coreSHA(info: [String: Any]) -> String {
        if let core = info["TexoCoreBuildSHA"] as? String, !core.isEmpty { return core }
        if let release = info["CFBundleVersion"] as? String, !release.isEmpty { return release }
        return "unknown"
    }

    ///
    public static func compatible(_ a: String, _ b: String) -> Bool {
        a == b || a == "unknown" || b == "unknown"
    }
}

public extension Session {
    ///
    ///
    func hostIsStale(current: String = Build.coreSHA) -> Bool {
        guard case .hosted = liveness else { return false }
        guard let hostBuild else { return current != "unknown" }
        return !Build.compatible(hostBuild, current)
    }
}
