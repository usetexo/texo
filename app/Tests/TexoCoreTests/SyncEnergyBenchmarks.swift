import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TexoCore

/// Opt-in optimized-build comparison. Uses synthetic data only; these are CPU
/// work measurements, not battery watts or compositor frame-rate measurements.
struct SyncEnergyBenchmarks {
    @Test func idleSynchronizationWork() async throws {
        guard ProcessInfo.processInfo.environment["TEXO_ENERGY_BENCHMARK"] == "1" else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("energy-bench-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        let fields = Dictionary(uniqueKeysWithValues: (0..<5000).map {
            (WorkspaceSyncProjection.key(["session", "mac/s\($0)", "note"]), Data("\"repeated workspace history value\"".utf8))
        })
        try vault.collectWorkspaceOperations(local: .init(fields: fields), writer: "mac")
        try vault.configureReplica(scope: "benchmark")
        vault.compactWorkspaceOperations()
        let historyRoot = root.appendingPathComponent("history")
        let history = AgentHistoryReplica(key: SymmetricKey(size: .bits256), directory: historyRoot, account: "a", remote: HistoryPeerRemote())
        let frame = try JSONSerialization.data(withJSONObject: ["version": 1, "type": "panel_snapshot", "epoch": "e", "sequence": 1,
            "before": NSNull(), "events": [["type": "user_message", "seq": 1, "text": "history"]], "state": []])
        for i in 0..<32 { try await history.record(identity: "s\(i)", envelope: frame) }
        let directory = historyRoot.appendingPathComponent(history.scope)
        for i in 0..<23000 { _ = FileManager.default.createFile(atPath: directory.appendingPathComponent("fixture-\(i).map").path, contents: Data()) }
        try await history.flushPending()
        for trial in 0..<3 {
            var cpu = clock(), wall = Date()
            for _ in 0..<30 { vault.compactWorkspaceOperations() }
            print(String(format: "ENERGY compaction trial=%d iterations=30 cpu_ms=%.3f wall_ms=%.3f", trial, Double(clock()-cpu)*1000/Double(CLOCKS_PER_SEC), Date().timeIntervalSince(wall)*1000))
            cpu = clock(); wall = Date()
            for _ in 0..<30 {
                #if ENERGY_BASELINE
                _ = try VaultEntryContainer(data: #require(vault.exportContainer()))
                _ = Set(try VaultEntryContainer(data: #require(vault.exportContainer())).entries.map(\.id))
                #else
                _ = try vault.replicaInventory()
                #endif
            }
            print(String(format: "ENERGY inventory trial=%d iterations=30 cpu_ms=%.3f wall_ms=%.3f", trial, Double(clock()-cpu)*1000/Double(CLOCKS_PER_SEC), Date().timeIntervalSince(wall)*1000))
            cpu = clock(); wall = Date()
            for _ in 0..<30 { try await history.flushPending(); _ = try await history.publishPeerChanges() }
            print(String(format: "ENERGY history trial=%d iterations=30 cpu_ms=%.3f wall_ms=%.3f", trial, Double(clock()-cpu)*1000/Double(CLOCKS_PER_SEC), Date().timeIntervalSince(wall)*1000))
        }
    }
}
