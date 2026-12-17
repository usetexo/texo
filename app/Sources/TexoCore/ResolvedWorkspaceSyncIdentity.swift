import Foundation

/// A publication from the normal identity lifecycle, never an initializer.
/// Snapshot cannot read/generate machine-id or consult a key/account service.
public struct ResolvedWorkspaceSyncIdentity: Sendable {
    private var machine: String?
    public init() {}
    public mutating func remember(_ identity: WorkspaceSyncIdentity) { machine=identity.machine }
    public func snapshot(remoteMachines: [String:String]) -> WorkspaceSyncIdentity? {
        machine.map { WorkspaceSyncIdentity(machine:$0,remoteMachines:remoteMachines) }
    }
}
