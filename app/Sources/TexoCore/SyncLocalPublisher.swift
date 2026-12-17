import Foundation

/// Runs the existing local publication rules before the network sync starts.
/// Queue ownership keeps successive snapshots ordered; invalidation drops only
/// work that has not started. A durable commit already in progress finishes.
public final class SyncLocalPublisher: @unchecked Sendable {
    public struct Snapshot: Sendable {
        let machine: String
        let tasks: [SyncedTask]?
        let tabs: [SyncedTab]?
        let sidebars: [SyncedSidebar]?

        public init(machine: String, tasks: [SyncedTask]?, tabs: [SyncedTab]?, sidebars: [SyncedSidebar]?) {
            self.machine = machine
            self.tasks = tasks
            self.tabs = tabs
            self.sidebars = sidebars
        }
    }

    private let vault: WebCredentialVault
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var generation: UInt64 = 0

    public convenience init(vault: WebCredentialVault) {
        self.init(vault: vault, queue: DispatchQueue(label: "ctx.sync.local-publication", qos: .utility, autoreleaseFrequency: .workItem))
    }

    init(vault: WebCredentialVault, queue: DispatchQueue) {
        self.vault = vault
        self.queue = queue
    }

    public func invalidate() {
        lock.withLock { generation &+= 1 }
    }

    /// Capture the generation synchronously with the caller's snapshot, before
    /// yielding the UI executor. Every enqueued request completes, even if stale.
    /// The completion flag reports currency, not a new persistence/error policy.
    public func publish(_ snapshot: Snapshot, completion: @escaping @Sendable (Bool) -> Void) {
        let requested = lock.withLock { generation }
        queue.async { [self] in
            let applied = vault.publishLocalSnapshot(snapshot) { lock.withLock { generation == requested } }
            completion(applied && lock.withLock { generation == requested })
        }
    }
}
