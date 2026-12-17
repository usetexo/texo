import Foundation

/// In-process invalidation only. These counters are never sync cursors or persisted data.
public struct VaultChangeDomains: OptionSet, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    public static let credentials = Self(rawValue: 1 << 0)
    public static let profiles = Self(rawValue: 1 << 1)
    public static let remotes = Self(rawValue: 1 << 2)
    public static let tasks = Self(rawValue: 1 << 3)
    public static let tabs = Self(rawValue: 1 << 4)
    public static let sidebars = Self(rawValue: 1 << 5)
    public static let workspaces = Self(rawValue: 1 << 6)
    public static let historyAccess = Self(rawValue: 1 << 8)
    public static let all: Self = [.credentials, .profiles, .remotes, .tasks, .tabs, .sidebars, .workspaces, .historyAccess]
}

public struct VaultChangeStamp: Equatable, Sendable {
    var credentials: UInt64 = 0
    var profiles: UInt64 = 0
    var remotes: UInt64 = 0
    var tasks: UInt64 = 0
    var tabs: UInt64 = 0
    var sidebars: UInt64 = 0
    var workspaces: UInt64 = 0
    var key: UInt64 = 0
    public init() {}

    public func changes(since prior: Self?) -> VaultChangeDomains {
        guard let prior, key == prior.key else { return .all }
        var result: VaultChangeDomains = []
        if credentials != prior.credentials { result.insert(.credentials) }
        if profiles != prior.profiles { result.insert(.profiles) }
        if remotes != prior.remotes { result.insert(.remotes) }
        if tasks != prior.tasks { result.insert(.tasks) }
        if tabs != prior.tabs { result.insert(.tabs) }
        if sidebars != prior.sidebars { result.insert(.sidebars) }
        if workspaces != prior.workspaces { result.insert(.workspaces) }
        return result
    }
}
