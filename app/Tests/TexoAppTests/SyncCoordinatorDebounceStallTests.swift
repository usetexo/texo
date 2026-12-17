import TexoCore
import Foundation
import Testing
@testable import TexoApp
@testable import TexoCore

@MainActor
@Suite(.serialized)
struct SyncCoordinatorDebounceStallTests {
    private func makeConfiguredVault() throws -> (vault: WebCredentialVault, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("debounce-stall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        try vault.configureReplica(scope: "debounce-stall")
        return (vault, root)
    }

    @discardableResult
    private func holdWriterLock(_ vault: WebCredentialVault, held: LockHeldFlag) async -> Task<Void, Never> {
        let expected = vault.browserVersion
        let holder = Task.detached(priority: .userInitiated) {
            _ = vault.browserMutation(expectedVersion: expected) {
                held.mark()
                Thread.sleep(forTimeInterval: 0.7)
            }
        }
        for _ in 0..<600 where !held.isMarked {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return holder
    }

    @Test func synchronousVaultReadStillWaitsOnTheWriterLock() async throws {
        let (vault, root) = try makeConfiguredVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = LockHeldFlag()
        let holder = await holdWriterLock(vault, held: held)
        #expect(held.isMarked, "持锁者未能进入写锁；测试前提不成立")
        let started = Date()
        #expect(!vault.hasPendingReplicaChanges)
        let blocked = Date().timeIntervalSince(started)
        #expect(blocked > 0.4, "同步读未被写锁阻塞（\(blocked)s）；锁车队没搭起来")
        _ = await holder.value
    }

    @Test func debounceVaultReadStaysOffTheMainActor() async throws {
        let (vault, root) = try makeConfiguredVault()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = LockHeldFlag()
        let holder = await holdWriterLock(vault, held: held)
        #expect(held.isMarked, "持锁者未能进入写锁；测试前提不成立")
        let readStarted = Date()
        async let pending = VaultDebounceReads.hasPendingReplicaChanges(vault)
        let pingStarted = Date()
        _ = await Task { @MainActor in Date() }.value
        let mainDelay = Date().timeIntervalSince(pingStarted)
        #expect(mainDelay < 0.4, "锁被持有时主 actor 被拖住 \(mainDelay)s")
        let pendingChanges = await pending
        #expect(!pendingChanges)
        let total = Date().timeIntervalSince(readStarted)
        #expect(total > 0.4, "读没有真正排队等锁（\(total)s）；锁车队没搭起来")
        _ = await holder.value
    }
}

private final class LockHeldFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var marked = false
    func mark() { lock.lock(); marked = true; lock.unlock() }
    var isMarked: Bool {
        lock.lock(); defer { lock.unlock() }
        return marked
    }
}
