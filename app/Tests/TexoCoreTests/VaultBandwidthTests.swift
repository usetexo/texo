import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite("保险库带宽与压缩")
struct VaultBandwidthTests {
    @Test("大迁移记录压缩后可无损读取，坏长度和坏压缩流被拒绝")
    func compressedOperationRoundTrip() throws {
        let op = WorkspaceOperation(id: "seed-large", actor: "legacy", counter: 0, intent: "seed",
            changes: (0..<5000).map { .init(["session", "machine/session-\($0)", "note"], Data("\"repeated workspace field\"".utf8)) })
        let original = try #require(op.vaultData(compress: false))
        let compressed = try #require(op.vaultData(compress: true))
        #expect(compressed.count < original.count / 4)
        #expect(WorkspaceOperation.fromVault(compressed) == op)
        var wrapper = try JSONSerialization.jsonObject(with: compressed) as! [String: Any]
        wrapper["size"] = 17 * 1024 * 1024
        #expect(WorkspaceOperation.fromVault(try JSONSerialization.data(withJSONObject: wrapper)) == nil)
        wrapper["size"] = original.count - 1
        #expect(WorkspaceOperation.fromVault(try JSONSerialization.data(withJSONObject: wrapper)) == nil)
        wrapper["size"] = original.count
        wrapper["payload"] = Data("invalid compressed bytes".utf8).base64EncodedString()
        #expect(WorkspaceOperation.fromVault(try JSONSerialization.data(withJSONObject: wrapper)) == nil)
    }

    @Test("所有桌面支持后才压缩旧记录，保持条目身份、投影及空转密文稳定")
    func negotiatedCompactionConverges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey()
        let one = WebCredentialVault(url: root.appendingPathComponent("one.json"), keySource: key)
        let peerURL = root.appendingPathComponent("peer.json")
        let peer = WebCredentialVault(url: peerURL, keySource: key)
        let fields = Dictionary(uniqueKeysWithValues: (0..<1500).map {
            (WorkspaceSyncProjection.key(["session", "machine/session-\($0)", "note"]), Data("\"repeated note\"".utf8))
        })
        try one.collectWorkspaceOperations(local: WorkspaceSyncProjection(fields: fields), writer: "machine")
        one.updateRemote(name: "desktop") { $0.desktop = true; $0.relayName = "machine" }
        let legacy = try #require(one.exportContainer())
        one.compactWorkspaceOperations()
        #expect(one.exportContainer() == legacy)
        one.updateRemote(name: "desktop") { $0.workspaceOperationCompression = true }
        let before = try VaultEntryContainer(data: #require(one.exportContainer()))
        let projection = one.syncedWorkspaces()
        one.compactWorkspaceOperations()
        let compressed = try #require(one.exportContainer())
        #expect(compressed.count < legacy.count / 3)
        #expect(Set(try VaultEntryContainer(data: compressed).entries.map(\.id)) == Set(before.entries.map(\.id)))
        #expect(one.syncedWorkspaces() == projection)
        one.compactWorkspaceOperations()
        #expect(one.exportContainer() == compressed)
        #expect(peer.merge(remoteContainer: compressed))
        #expect(peer.syncedWorkspaces() == projection)
        #expect(!peer.merge(remoteContainer: compressed))
        let reopened = WebCredentialVault(url: peerURL, keySource: key)
        #expect(reopened.syncedWorkspaces() == projection)
        #expect(reopened.exportContainer() == compressed)
        // A desktop without the decoder causes a lossless return to legacy records.
        one.updateRemote(name: "old") { $0.desktop = true; $0.relayName = "old-machine" }
        one.compactWorkspaceOperations()
        #expect(try #require(one.exportContainer()).count > compressed.count * 2)
        #expect(one.syncedWorkspaces() == projection)
    }

    @Test("条目补丁保留未修改大记录并重建规范容器，重复 ID 被拒绝")
    func deltaReconstruction() throws {
        func entry(_ id: UInt8, _ value: UInt8, count: Int = 64) -> [String: String] {
            ["id": Data(repeating: id, count: 32).base64EncodedString(),
             "box": Data(repeating: value, count: count).base64EncodedString()]
        }
        func container(_ entries: [[String: String]]) throws -> VaultEntryContainer {
            try VaultEntryContainer(data: JSONSerialization.data(withJSONObject:
                ["version": 1, "cipher": "AES-256-GCM", "kdf": "HKDF-SHA256", "entries": entries]))
        }
        let large = entry(1, 1, count: 700_000), old = entry(2, 2), new = entry(3, 3)
        let before = try container([old, large])
        let after = try before.applying(container([new]), removed: [old["id"]!])
        #expect(after.fingerprints[large["id"]!] == before.fingerprints[large["id"]!])
        #expect(after.fingerprints[old["id"]!] == nil)
        let patch = after.patch(comparedTo: before.fingerprints, version: 10)
        #expect((patch["entries"] as? [[String: String]]) == [new])
        #expect((patch["removed"] as? [String]) == [old["id"]!])
        #expect(try JSONSerialization.data(withJSONObject: patch).count < 512)
        #expect(try VaultEntryContainer(data: after.encoded()) == after)
        #expect(throws: (any Error).self) { try container([large, large]) }
    }

    @Test("版本差异的完整性摘要与 Rust 共享固定样例")
    func inventoryDigestMatchesServer() {
        let values = Dictionary(uniqueKeysWithValues: [UInt8(1), UInt8(2)].map { id in
            let key = Data(repeating: id, count: 32).base64EncodedString()
            let box = Data(repeating: id == 1 ? 97 : 98, count: 64).base64EncodedString()
            let digest = SHA256.hash(data: Data(box.utf8)).map { String(format: "%02x", $0) }.joined()
            return (key, digest)
        })
        #expect(VaultEntryContainer.inventoryDigest(values) == "8c4973829b09f4d18409d90cf06861578b6ab6e40e892757ed93ec58c54d4079")
        #expect(VaultEntryContainer.inventoryDigest(Dictionary(uniqueKeysWithValues: values.reversed()))
            == VaultEntryContainer.inventoryDigest(values))
    }

}
