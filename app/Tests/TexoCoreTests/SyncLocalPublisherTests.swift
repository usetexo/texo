import CryptoKit
import Foundation
import Testing
@testable import TexoCore

private final class PublicationObservations: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.withLock { values.append(value) } }
    var snapshot: [String] { lock.withLock { values } }
}

private final class PublicationKeySource: WebVaultKeySource, @unchecked Sendable {
    private let lock = NSLock()
    private var key = SymmetricKey(size: .bits256)
    func vaultKey() -> SymmetricKey? { lock.withLock { key } }
    func replace(with value: SymmetricKey) -> Bool { lock.withLock { key = value }; return true }
}

struct SyncLocalPublisherTests {
    private func sidebar(_ name: String) -> SyncedSidebar {
        SyncedSidebar(machine: "mac", machineName: "Mac", workspace: "w", workspaceName: name,
            current: true, nodes: [])
    }

    private func snapshot(_ name: String) -> SyncLocalPublisher.Snapshot {
        .init(machine: "mac", tasks: [.init(machine: "mac", machineName: "Mac", session: "task", task: name, cwd: "/tmp")],
            tabs: [.init(machine: "mac", machineName: "Mac", session: "tab", url: "https://example.com", title: name)],
            sidebars: [sidebar(name)])
    }

    private func publish(_ snapshot: SyncLocalPublisher.Snapshot, with publisher: SyncLocalPublisher) async -> Bool {
        await withCheckedContinuation { continuation in
            publisher.publish(snapshot) { continuation.resume(returning: $0) }
        }
    }

    @Test @MainActor func diskPublicationYieldsMainExecutorAndCompletesAfterPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("publication-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("vault.json"), key = FixedVaultKey()
        let vault = WebCredentialVault(url: url, keySource: key)
        let queue = DispatchQueue(label: "test.publication.heartbeat")
        let publisher = SyncLocalPublisher(vault: vault, queue: queue)
        let release = DispatchSemaphore(value: 0)
        let events = PublicationObservations()
        queue.async { _ = release.wait(timeout: .now() + 3) }
        vault.onChange = { events.append(Thread.isMainThread ? "main-disk" : "background-disk") }
        let completed: Bool = await withCheckedContinuation { continuation in
            publisher.publish(snapshot("first")) { result in
                events.append("completed")
                continuation.resume(returning: result)
            }
            DispatchQueue.main.async {
                events.append("heartbeat")
                release.signal()
            }
        }
        #expect(completed)
        #expect(events.snapshot.first == "heartbeat")
        #expect(events.snapshot.contains("background-disk"))
        #expect(!events.snapshot.contains("main-disk"))
        #expect(events.snapshot.last == "completed")
        let restored = WebCredentialVault(url: url, keySource: key)
        #expect(restored.syncedSidebars(excluding: "other").first?.workspaceName == "first")
        #expect(restored.syncedTabs(excluding: "other").first?.title == "first")
        #expect(restored.syncedTasks(excluding: "other").first?.task == "first")
    }

    @Test func invalidatedQueuedSnapshotCannotOverwriteNewerPublication() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("publication-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        let queue = DispatchQueue(label: "test.publication.invalidate")
        let publisher = SyncLocalPublisher(vault: vault, queue: queue)
        queue.suspend()
        let events = PublicationObservations()
        publisher.publish(snapshot("stale")) { events.append($0 ? "stale-published" : "stale-cancelled") }
        publisher.invalidate()
        let latest: Bool = await withCheckedContinuation { continuation in
            publisher.publish(snapshot("latest")) { result in
                events.append("latest-completed")
                continuation.resume(returning: result)
            }
            queue.resume()
        }
        #expect(latest)
        #expect(events.snapshot == ["stale-cancelled", "latest-completed"])
        #expect(vault.syncedSidebars(excluding: "other").first?.workspaceName == "latest")
    }

    @Test func nilLeavesUnknownListsAloneWhileEmptyRetractsThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("publication-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        let publisher = SyncLocalPublisher(vault: vault)
        #expect(await publish(snapshot("retained"), with: publisher))
        let before = vault.exportContainer()
        #expect(await publish(.init(machine: "mac", tasks: nil, tabs: nil, sidebars: nil), with: publisher))
        #expect(vault.exportContainer() == before)
        #expect(await publish(snapshot("retained"), with: publisher))
        #expect(vault.exportContainer() == before)
        #expect(await publish(.init(machine: "mac", tasks: [], tabs: [], sidebars: []), with: publisher))
        #expect(vault.syncedSidebars(excluding: "other").isEmpty)
        #expect(vault.syncedTabs(excluding: "other").isEmpty)
        #expect(vault.syncedTasks(excluding: "other").isEmpty)
    }

    @Test func invalidatingStartedPublicationLetsItsDurableListsFinishButReportsStale() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("publication-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        let queue = DispatchQueue(label: "test.publication.started")
        let publisher = SyncLocalPublisher(vault: vault, queue: queue)
        let began = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let events = PublicationObservations()
        vault.onChange = {
            if events.snapshot.isEmpty {
                events.append("first-list-saved")
                began.signal()
                _ = release.wait(timeout: .now() + 3)
            }
        }
        publisher.publish(snapshot("started")) { events.append($0 ? "current" : "stale") }
        #expect(began.wait(timeout: .now() + 3) == .success)
        publisher.invalidate()
        release.signal()
        queue.sync {}
        #expect(events.snapshot.last == "stale")
        #expect(vault.syncedTasks(excluding: "other").first?.task == "started")
        #expect(vault.syncedTabs(excluding: "other").first?.title == "started")
        #expect(vault.syncedSidebars(excluding: "other").first?.workspaceName == "started")
    }
    @Test func unchangedListsSkipPublicationAndChangedDomainDoesNotRepublishOthers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("publication-reuse-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        let publisher = SyncLocalPublisher(vault: vault), first = snapshot("first")
        #expect(await publish(first, with: publisher))
        let passes = vault.localPublicationPasses, bytes = vault.exportContainer(), stamp = vault.changeStamp
        for _ in 0..<30 { #expect(await publish(first, with: publisher)) }
        #expect(vault.localPublicationPasses == passes && vault.exportContainer() == bytes)
        #expect(vault.changeStamp.changes(since: stamp).isEmpty)
        #expect(await publish(.init(machine: "mac", tasks: [.init(machine: "mac", machineName: "Mac", session: "task", task: "changed", cwd: "/tmp")], tabs: first.tabs, sidebars: first.sidebars), with: publisher))
        #expect(vault.localPublicationPasses == passes + 1)
        #expect(vault.changeStamp.changes(since: stamp) == .tasks)
        // An independently changed record invalidates its domain even with the same source snapshot.
        vault.updateTab(machine: "mac", session: "tab") { $0.title = "remote change" }
        #expect(vault.flushNow())
        let changed = vault.localPublicationPasses
        #expect(await publish(.init(machine: "mac", tasks: nil, tabs: first.tabs, sidebars: nil), with: publisher))
        #expect(vault.localPublicationPasses == changed + 1)
        #expect(vault.syncedTabs(excluding: "other").first?.title == "first")
    }

    @Test func failedSaveCannotBlessReuseAndLaterPublicationRetriesTheDurableWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("publication-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("vault.json"), key = FixedVaultKey()
        let vault = WebCredentialVault(url: url, keySource: key), publisher = SyncLocalPublisher(vault: vault)
        #expect(await publish(snapshot("old"), with: publisher))
        let failure=try SQLiteWriteFailure(root)
        #expect(await publish(snapshot("new"), with: publisher))
        try failure.restore()
        #expect(await publish(snapshot("new"), with: publisher))
        let restored = WebCredentialVault(url: url, keySource: key)
        #expect(restored.syncedTasks(excluding: "other").first?.task == "new")
        #expect(restored.syncedTabs(excluding: "other").first?.title == "new")
        #expect(restored.syncedSidebars(excluding: "other").first?.workspaceName == "new")
        let passes = vault.localPublicationPasses
        #expect(await publish(snapshot("new"), with: publisher))
        #expect(vault.localPublicationPasses == passes)
    }

    @Test func keyReplacementAndUnknownListsDoNotHideFutureChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("publication-rekey-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: PublicationKeySource())
        let publisher = SyncLocalPublisher(vault: vault), value = snapshot("kept")
        #expect(await publish(value, with: publisher))
        let before = vault.changeStamp, passes = vault.localPublicationPasses
        #expect(vault.rekey(to: SymmetricKey(size: .bits256)))
        #expect(vault.changeStamp.changes(since: before) == .all)
        #expect(await publish(value, with: publisher))
        #expect(vault.localPublicationPasses == passes + 3)
        vault.updateTab(machine: "mac", session: "tab") { $0.title = "other" }
        #expect(await publish(.init(machine: "mac", tasks: nil, tabs: nil, sidebars: nil), with: publisher))
        #expect(await publish(value, with: publisher))
        #expect(vault.syncedTabs(excluding: "other").first?.title == "kept")
    }

}
