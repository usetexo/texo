import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite("整批同步发布")
struct VaultPublicationTests {
    private final class Writes: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test func tabsPersistOnceAndKeepDeletionAndPeerSemantics() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey(), url = root.appendingPathComponent("vault.json")
        let vault = WebCredentialVault(url: url, keySource: key)
        let tabs = (0..<64).map {
            SyncedTab(machine: "mac", machineName: "Mac", session: "s\($0)",
                      url: "https://fixture.example/\($0)", title: "Tab \($0)")
        }
        vault.publishTabs([.init(machine: "peer", machineName: "Peer", session: "keep",
                                 url: "https://peer.example", title: "Peer")], from: "peer")
        try vault.configureReplica(scope: "publication-test")
        let journal = try #require(vault.replica)
        try journal.acknowledge(journal.pending.map(\.id))
        let writes = Writes()
        vault.onChange = { writes.increment() }
        vault.publishTabs(tabs, from: "mac")
        #expect(writes.count == 1)
        #expect(journal.pending.count == tabs.count)
        let unchanged = try #require(vault.exportContainer())
        vault.publishTabs(tabs, from: "mac")
        #expect(writes.count == 1)
        #expect(vault.exportContainer() == unchanged)
        try journal.acknowledge(journal.pending.map(\.id))
        var changed = Array(tabs.dropFirst())
        changed[0].title = "Renamed"
        vault.publishTabs(changed, from: "mac")
        #expect(writes.count == 2)
        #expect(journal.pending.count == 2)
        let reopened = WebCredentialVault(url: url, keySource: key)
        #expect(reopened.syncedTabs(excluding: "peer").sorted { $0.session < $1.session }
                == changed.sorted { $0.session < $1.session })
        #expect(reopened.syncedTabs(excluding: "mac").map(\.session) == ["keep"])
        let stale = try #require(reopened.withTabs { $0["mac/s0"] })
        #expect(stale.isTombstone && stale.url.isEmpty && stale.title.isEmpty)
        vault.publishTabs([], from: "mac")
        #expect(writes.count == 3)
        #expect(vault.syncedTabs(excluding: "peer").isEmpty)
    }

    @Test func tasksAndSidebarsPersistEachBatchOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        let writes = Writes()
        vault.onChange = { writes.increment() }
        let tasks = (0..<20).map {
            SyncedTask(machine: "mac", machineName: "Mac", session: "s\($0)", task: "Task", cwd: "/tmp")
        }
        let trees = (0..<8).map {
            SyncedSidebar(machine: "mac", machineName: "Mac", workspace: "w\($0)",
                          workspaceName: "Workspace", current: $0 == 0, nodes: [])
        }
        vault.publishTasks(tasks, from: "mac")
        vault.publishSidebars(trees, from: "mac")
        #expect(writes.count == 2)
        vault.publishTasks(tasks, from: "mac")
        vault.publishSidebars(trees, from: "mac")
        #expect(writes.count == 2)
        vault.publishTasks([], from: "mac")
        vault.publishSidebars([], from: "mac")
        #expect(writes.count == 4)
        #expect(vault.syncedTasks(excluding: "peer").isEmpty)
        #expect(vault.syncedSidebars(excluding: "peer").isEmpty)
    }

    /// Opt-in measurement on a private temporary copy; never opens a production journal.
    @Test func startupPublicationBenchmark() throws {
        guard let source = ProcessInfo.processInfo.environment["TEXO_STARTUP_BENCHMARK_ROOT"] else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let input = URL(fileURLWithPath: source), url = root.appendingPathComponent("vault.json")
        try FileManager.default.copyItem(at: input.appendingPathComponent("web-credentials.json"), to: url)
        let key = FixedVaultKey(SymmetricKey(data: try Data(contentsOf: input.appendingPathComponent("web-vault.key"))))
        let vault = WebCredentialVault(url: url, keySource: key)
        let all = vault.syncedTabs(excluding: "")
        let grouped = Dictionary(grouping: all, by: \.machine)
        let machine = try #require(grouped.max { $0.value.count < $1.value.count }?.key)
        var tabs = grouped[machine]!
        let configured = Date()
        try vault.configureReplica(scope: "isolated-startup-benchmark")
        let setup = Date().timeIntervalSince(configured)
        for index in tabs.indices { tabs[index].title = "Performance fixture \(index)" }
        let writes = Writes()
        vault.onChange = { writes.increment() }
        let start = Date()
        vault.publishTabs(tabs, from: machine)
        let publish = Date().timeIntervalSince(start)
        let again = Date()
        vault.publishTabs(tabs, from: machine)
        print(String(format: "startup-publication tabs=%d setup=%.3fs publish=%.3fs unchanged=%.3fs writes=%d",
                     tabs.count, setup, publish, Date().timeIntervalSince(again), writes.count))
    }
}
