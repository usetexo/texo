import Foundation
import Testing
@testable import TexoCore

struct VaultChangePublishTests {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vault-publish-\(UUID())")
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stamps: [VaultChangeStamp] = []
        func record(_ stamp: VaultChangeStamp) {
            lock.lock(); stamps.append(stamp); lock.unlock()
        }
        var values: [VaultChangeStamp] {
            lock.lock(); defer { lock.unlock() }
            return stamps
        }
    }

    @Test func everyMutationPublishesTheStampTheVaultHolds() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        let recorder = Recorder()
        vault.onStampChange = { stamp in recorder.record(stamp) }

        vault.updateRemote(name: "first") { $0.displayName = "First" }
        #expect(!recorder.values.isEmpty)
        #expect(recorder.values.last == vault.changeStamp)

        vault.updateRemote(name: "second") { $0.displayName = "Second" }
        #expect(recorder.values.count > 1)
        #expect(recorder.values.last == vault.changeStamp)

        let prior = try #require(recorder.values.first)
        #expect(vault.changeStamp.changes(since: prior).contains(.remotes))
    }

    @Test func aVaultWithoutSubscribersStillReportsItsStamp() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        let before = vault.changeStamp
        vault.updateRemote(name: "only") { $0.displayName = "Only" }
        #expect(vault.changeStamp.changes(since: before) == .remotes)
    }
}
