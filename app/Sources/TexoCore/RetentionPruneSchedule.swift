import Foundation

///
///
///   `WorkspaceModel.publishWorkspaceLayout` → `vault.collectWorkspaceOperations`
///
///
public struct RetentionPruneSchedule: Sendable {
    public static let defaultInterval: TimeInterval = 600
    public let interval: TimeInterval
    private(set) public var prunedStamp: VaultChangeStamp?
    private(set) public var prunedAt: Date

    public init(interval: TimeInterval = RetentionPruneSchedule.defaultInterval) {
        self.interval = interval
        prunedStamp = nil
        prunedAt = .distantPast
    }

    public func due(stamp: VaultChangeStamp, now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(prunedAt) >= interval else { return false }
        return !stamp.changes(since: prunedStamp).intersection([.workspaces, .remotes]).isEmpty
    }

    public mutating func record(stamp: VaultChangeStamp, now: Date = Date()) {
        prunedStamp = stamp
        prunedAt = now
    }

    public mutating func reset() {
        prunedStamp = nil
        prunedAt = .distantPast
    }
}
