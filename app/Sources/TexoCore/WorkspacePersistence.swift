import Foundation

/// Ordered durable work, separate from the in-memory workspace and its UI binding.
/// A failed edit stays at the head: later edits must not overtake its sync journal.
public final class WorkspacePersistence: @unchecked Sendable {
    fileprivate final class RecordedOperations: @unchecked Sendable {
        private let lock = NSLock()
        private var operations: [WorkspaceOperation]?
        private var vaultID: ObjectIdentifier?
        private var path: String?
        func get(vault: WebCredentialVault, path: String) -> [WorkspaceOperation]? {
            lock.lock(); defer { lock.unlock() }
            return vaultID == ObjectIdentifier(vault) && self.path == path ? operations : nil
        }
        func set(_ value: [WorkspaceOperation], vault: WebCredentialVault, path: String) {
            lock.lock(); defer { lock.unlock() }
            operations = value; vaultID = ObjectIdentifier(vault); self.path = path
        }
    }
    private static let activity = DispatchGroup()
    /// Probe cleanup must finish filesystem work before changing TEXO_HOME.
    public static func waitForPendingIO(timeout: TimeInterval) -> Bool {
        activity.wait(timeout: .now() + timeout) == .success && SettingsPersistence.waitForPendingIO(timeout:timeout)
    }
    public struct Edit: Sendable {
        // A failed Core/cache save retries the exact durable native operations;
        // recomputing the diff after the native journal was saved can be empty.
        fileprivate let recordedOperations = RecordedOperations()
        public let before: Workspaces
        public let after: Workspaces
        public let identity: WorkspaceSyncIdentity?
        public let excluded: Set<String>
        public let writer: String
        public let automatic: Bool
        public let moving: Set<[String]>
        public let removedFolders: Set<String>

        public init(before: Workspaces, after: Workspaces, identity: WorkspaceSyncIdentity?,
                    excluded: Set<String>, writer: String, automatic: Bool,
                    moving: Set<[String]>, removedFolders: Set<String>) {
            self.before = before; self.after = after; self.identity = identity
            self.excluded = excluded; self.writer = writer; self.automatic = automatic
            self.moving = moving; self.removedFolders = removedFolders
        }
    }

    public struct Receipt: Sendable {
        public let revision: UInt64
        public let stamp: WorkspacesStore.Stamp?
        public let error: String?
    }

    public typealias Writer = @Sendable (Edit) throws -> WorkspacesStore.Stamp?
    private struct Job: Sendable {
        let revision: UInt64
        let operation: @Sendable () throws -> WorkspacesStore.Stamp?
        let completed: @Sendable (Receipt) -> Void
    }
    private let queue = DispatchQueue(label: "ctx.workspace.persistence", qos: .utility, autoreleaseFrequency: .workItem)
    private let blockedLock = NSLock()
    private var blockedText: String?
    private var pendingSnapshot = 0
    private var retryAttempt = 0
    private var retryScheduled = false
    private final class EngineSaverBox: @unchecked Sendable {
        private let lock = NSLock()
        private var saver: (@Sendable (Workspaces, Set<String>) throws -> WorkspacesStore.Stamp?)?
        func set(_ value: (@Sendable (Workspaces, Set<String>) throws -> WorkspacesStore.Stamp?)?) {
            lock.lock(); defer { lock.unlock() }; saver = value
        }
        func get() -> (@Sendable (Workspaces, Set<String>) throws -> WorkspacesStore.Stamp?)? {
            lock.lock(); defer { lock.unlock() }; return saver
        }
    }
    private let ownerLock=NSLock()
    private var ownerLease:WorkspaceCommandServer.OwnerLease?
    private let engineSaverBox = EngineSaverBox()
    /// Failed jobs can be retried while this object lives, so ownership must not
    /// be released just because the command listener has stopped.
    public func retainOwner(_ lease:WorkspaceCommandServer.OwnerLease) {
        ownerLock.lock();defer {ownerLock.unlock()};ownerLease=lease
    }
    /// M3: Delegate `workspaces.sqlite3` persistence to the single-writer local `texo engine`
    /// over `broker.sock` once connected, eliminating direct SQLite dual-writes from Swift.
    public func setEngineSaver(_ saver: (@Sendable (Workspaces, Set<String>) throws -> WorkspacesStore.Stamp?)?) {
        engineSaverBox.set(saver)
    }
    private let validateRoot:(@Sendable () throws -> Void)?
    private let write: Writer
    private var jobs: [Job] = [] // accessed only on queue
    private let latestLock = NSLock()
    private var latest: [String: @Sendable () -> Void] = [:]
    private var scheduledKeys: Set<String> = []

    public init(url: URL = WorkspacesStore.defaultURL(), vault: WebCredentialVault = .shared,
                localPresentation:Bool = false, validateRoot: (@Sendable () throws -> Void)? = nil) {
        self.validateRoot=validateRoot
        let box = engineSaverBox
        self.write = { edit in
            try validateRoot?()
            let payload = localPresentation ? edit.after.businessCache : edit.after
            // The ordered view-state save already owns presentation-only edits.
            // Keep their receipt behind earlier jobs without echoing an Engine save.
            if localPresentation, payload == edit.before.businessCache {
                return WorkspacesStore.stamp(for: url)
            }
            if let identity = edit.identity {
                let coreRoot = url.deletingLastPathComponent().path
                let operations: [WorkspaceOperation]
                if let recorded = edit.recordedOperations.get(vault: vault, path: url.path) { operations = recorded }
                else {
                    operations = try vault.recordWorkspaceEdit(
                        from: WorkspaceSyncProjection(edit.before, identity: identity, excludingSessions: edit.excluded),
                        to: WorkspaceSyncProjection(edit.after, identity: identity, excludingSessions: edit.excluded),
                        writer: edit.writer, automatic: edit.automatic, moving: edit.moving,
                        forwardingToCore: true, coreRoot: coreRoot)
                    edit.recordedOperations.set(operations, vault: vault, path: url.path)
                }
                // Merge immutable intent operations before acknowledging the
                // SQLite cache. Never infer an edit from an older Core snapshot.
                try CoreLayoutBridge.mergeOperations(root: coreRoot, operations: operations)
            }
            if let saver = box.get() {
                let stamp = try saver(payload, edit.removedFolders)
                try validateRoot?()
                return stamp ?? WorkspacesStore.stamp(for: url)
            }
            guard WorkspacesStore.save(payload, to: url, intentionallyRemovedFolders: edit.removedFolders,
                                       archivedSessions: edit.excluded) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try validateRoot?()
            return WorkspacesStore.stamp(for: url)
        }
    }

    public init(write: @escaping Writer) { self.write = write;self.validateRoot=nil }

    public func enqueue(_ edit: Edit, revision: UInt64, completed: @escaping @Sendable (Receipt) -> Void) {
        let write = self.write
        Self.activity.enter()
        queue.async {
            defer { Self.activity.leave() }
            self.jobs.append(Job(revision: revision, operation: { try write(edit) }, completed: completed))
            self.syncPending()
            self.drain()
        }
    }

    /// Lifecycle/sync edits share the journal's order with local layout edits.
    public func enqueueOperation(_ operation: @escaping @Sendable () throws -> Void,
                                 completed: @escaping @Sendable (String?) -> Void) {
        let validate=validateRoot
        Self.activity.enter()
        queue.async {
            defer { Self.activity.leave() }
            self.jobs.append(Job(revision: 0, operation: { try validate?();try operation();try validate?();return nil },
                                 completed: { completed($0.error) }))
            self.syncPending()
            self.drain()
        }
    }

    public func retry() {
        Self.activity.enter()
        queue.async {
            defer { Self.activity.leave() }
            self.retryAttempt = 0
            self.drain()
        }
    }

    /// Settings/search snapshots may coalesce; ordered workspace edits may not.
    public func submitLatest(key: String, work: @escaping @Sendable () -> Void) {
        let validate=validateRoot
        latestLock.lock()
        latest[key] = {do {try validate?();work();try validate?()} catch {}}
        let schedule = scheduledKeys.insert(key).inserted
        latestLock.unlock()
        guard schedule else { return }
        Self.activity.enter()
        queue.async {
            defer { Self.activity.leave() }
            while true {
                self.latestLock.lock()
                let work = self.latest.removeValue(forKey: key)
                if work == nil { self.scheduledKeys.remove(key) }
                self.latestLock.unlock()
                guard let work else { return }
                autoreleasepool { work() }
            }
        }
    }

    /// Wait without occupying the UI executor. False means an unsaved edit remains.
    public func flush() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.jobs.isEmpty) }
        }
    }

    private func drain() {
        while let job = jobs.first {
            let stop: Bool = autoreleasepool {
                do {
                    let stamp = try job.operation()
                    jobs.removeFirst()
                    syncPending()
                    retryAttempt = 0
                    setBlocked(nil)
                    job.completed(Receipt(revision: job.revision, stamp: stamp, error: nil))
                    return false
                } catch {
                    NSLog("[workspace-save] 队首写入失败 rev=\(job.revision) error=\(error.localizedDescription)")
                    job.completed(Receipt(revision: job.revision, stamp: nil, error: error.localizedDescription))
                    setBlocked(error.localizedDescription)
                    scheduleRetry()
                    return true
                }
            }
            if stop { return }
        }
        setBlocked(nil)
    }

    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        let delay = min(Self.maxRetryDelay, pow(2, Double(retryAttempt)))
        retryAttempt += 1
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            self.drain()
        }
    }

    private func setBlocked(_ text: String?) {
        blockedLock.lock(); defer { blockedLock.unlock() }
        blockedText = text
    }

    public var pendingJobCount: Int {
        blockedLock.lock(); defer { blockedLock.unlock() }
        return pendingSnapshot
    }

    private func syncPending() {
        blockedLock.lock(); defer { blockedLock.unlock() }
        pendingSnapshot = jobs.count
    }

    ///
    public var blockedFailure: String? {
        blockedLock.lock(); defer { blockedLock.unlock() }
        return blockedText
    }

    static let maxRetryDelay: TimeInterval = 30
}
