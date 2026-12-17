import Foundation

/// The packaged edition comes from tool/edition.py, never from launch environment,
/// bundle names, data roots, or a remote runtime's advertised capabilities.
public enum BuildEdition: String, Sendable {
    case external, `internal`

    public init(packagedValue: String?) {
        self = Self(rawValue: packagedValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? .external
    }

    public static let current = BuildEdition(packagedValue: Bundle.main.object(forInfoDictionaryKey: "TexoEdition") as? String)
    public var showsTasksAndApprovals: Bool { self == .internal }
    public var agentDiagnosticsEnabled: Bool { self == .internal }
}

/// Optional build-time distribution switches written by tool/configure-mac-endpoints.py.
/// Community source builds leave both keys unset: sync stays local-first with custom URL
/// support, and background auto-update stays disabled instead of contacting official feeds.
public struct BuildDistribution: Equatable, Sendable {
    public let edition: BuildEdition
    public let syncComingSoon: Bool
    public let autoUpdateEnabled: Bool

    public init(edition: BuildEdition, syncComingSoon: Bool?, autoUpdateEnabled: Bool?) {
        self.edition = edition
        self.syncComingSoon = syncComingSoon ?? false
        self.autoUpdateEnabled = autoUpdateEnabled ?? (edition == .internal)
    }

    public static let current = BuildDistribution(
        edition: .current,
        syncComingSoon: Bundle.main.object(forInfoDictionaryKey: "TEXO_SYNC_COMING_SOON") as? Bool,
        autoUpdateEnabled: Bundle.main.object(forInfoDictionaryKey: "TEXO_AUTO_UPDATE_ENABLED") as? Bool
    )
}
