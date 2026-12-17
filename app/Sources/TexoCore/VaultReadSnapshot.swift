import Foundation

///
///
public struct VaultReadSnapshot: Sendable, Equatable {
    public var changeStamp: VaultChangeStamp
    /// Opaque account-key domain, derived by the writer. Never a key or credential.
    var browserAccountIdentity:String?
    // Metadata only: no profile names, raw records, keys or credentials.
    var browserProfiles: [String: Bool] = [:]
    var browserProfilesReady = false
    var browserProfilesRevision: String?
    /// A connection added by the CLI can exist only in the local broker.
    /// Resolve its explicit relay target against the vault without changing its address.
    public func remoteLabels(for connections: [Remote]) -> [String: String] {
        var labels = remoteLabels
        for remote in connections where remote.isRelay {
            let key = remote.name.lowercased()
            let target = String(remote.host.dropFirst("relay:".count)).lowercased()
            labels[key] = remoteLabels[key + "@relay:" + target] ?? remoteLabels["relay:" + target]
        }
        return labels
    }

    public var remotes: [SyncedRemote]
    public var remoteLabels: [String: String]
    public var tasks: [SyncedTask]
    public var tabs: [SyncedTab]
    public var sidebars: [SyncedSidebar]
    public var workspaces: WorkspaceSyncProjection?
    public var ownedSessions: Set<String>
    public var inactiveSessions: Set<String>

    public init(changeStamp: VaultChangeStamp = VaultChangeStamp(),
                remotes: [SyncedRemote] = [],
                remoteLabels: [String: String] = [:],
                tasks: [SyncedTask] = [],
                tabs: [SyncedTab] = [],
                sidebars: [SyncedSidebar] = [],
                workspaces: WorkspaceSyncProjection? = nil,
                ownedSessions: Set<String> = [],
                inactiveSessions: Set<String> = []) {
        self.changeStamp = changeStamp
        self.browserAccountIdentity=nil
        self.remotes = remotes
        self.remoteLabels = remoteLabels
        self.tasks = tasks
        self.tabs = tabs
        self.sidebars = sidebars
        self.workspaces = workspaces
        self.ownedSessions = ownedSessions
        self.inactiveSessions = inactiveSessions
    }
}
