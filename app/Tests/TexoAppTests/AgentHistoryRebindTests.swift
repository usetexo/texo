import CryptoKit
import Foundation
import Testing
@testable import TexoApp
import TexoCore

@MainActor
struct AgentHistoryRebindTests {
    @Test func freshReplicaSavesFirstSnapshotAndClearsFailedWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = SymmetricKey(size: .bits256)
        let identity = "local/new-agent"
        func replica() -> AgentHistoryReplica {
            AgentHistoryReplica(key: key, directory: root, account: "test")
        }
        let old = replica()
        await old.stop()
        let panel = AgentStreamModel(probeSessionID: "new-agent", agentTool: "codex")
        defer { panel.detach() }
        let snapshot = #"{"version":1,"type":"panel_snapshot","epoch":"e","sequence":1,"events":[],"state":[]}"#
        panel.setHistoryAccess(.init(identity: identity, replica: old))
        panel.ingestForProbe(snapshot)
        for _ in 0..<100 where panel.historySyncStatus == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(panel.historySyncStatus == "Couldn't save the history copy; reopen the session to retry")
        #expect(try replica().cachedLatestSnapshot(identity: identity) == nil)

        let fresh = replica()
        panel.setHistoryAccess(.init(identity: identity, replica: fresh))
        panel.ingestForProbe(snapshot)
        for _ in 0..<100 where panel.historySyncStatus != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(panel.historySyncStatus == nil)
        // Reopen from disk, independent of the writer's in-memory cache.
        let saved = try #require(try replica().cachedLatestSnapshot(identity: identity))
        #expect(saved.sequence == 1)
        #expect(saved.frames == [snapshot])
    }
}
