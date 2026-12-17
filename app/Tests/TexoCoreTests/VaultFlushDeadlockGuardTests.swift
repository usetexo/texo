import Foundation
import Testing
@testable import TexoCore

///
@Suite(.timeLimit(.minutes(1)))
struct VaultFlushDeadlockGuardTests {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vault-flush-guard-\(UUID())")
    }

    @Test func configuringReplicaFinishesWithoutCrossThreadWait() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey()
        let vault = WebCredentialVault(
            url: root.appendingPathComponent("vault.json"), keySource: key
        )
        try vault.configureReplica(scope: "flush-guard")
        vault.updateRemote(name: "r") { $0.displayName = "R" }
        #expect(vault.flushNow())
        #expect(vault.changeStamp != VaultChangeStamp())
        let reopened = WebCredentialVault(
            url: root.appendingPathComponent("vault.json"), keySource: key
        )
        #expect(reopened.remoteLabels()["r"] == "R")
    }
}
