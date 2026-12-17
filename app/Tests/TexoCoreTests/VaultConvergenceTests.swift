import CryptoKit
import Foundation
import Testing
@testable import TexoCore

@Suite("保险库密文收敛")
struct VaultConvergenceTests {
    @Test("接收记录保留原密文，旧版留下的同内容不同密文也能收敛",
          arguments: ["credential", "form", "profile", "remote", "task", "tab", "sidebar"])
    func preservesWinningCiphertext(kind: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey()
        let source = WebCredentialVault(url: root.appendingPathComponent("source.json"), keySource: key, clock: { 1000 })
        let peerURL = root.appendingPathComponent("peer.json")
        let peer = WebCredentialVault(url: peerURL, keySource: key, clock: { 1000 })
        seed(source, kind: kind)
        seed(peer, kind: kind)
        let wire = try #require(source.exportContainer())
        #expect(peer.exportContainer() != wire, "独立加密有不同 nonce，模拟旧客户端留下的分歧")
        #expect(peer.merge(remoteContainer: wire))
        #expect(peer.exportContainer() == wire)
        #expect(!peer.merge(remoteContainer: wire), "重复接收不触发新的落盘或同步")
        let reopened = WebCredentialVault(url: peerURL, keySource: key, clock: { 1000 })
        #expect(reopened.exportContainer() == wire)

        let fresh = WebCredentialVault(url: root.appendingPathComponent("fresh.json"), keySource: key, clock: { 1000 })
        #expect(fresh.merge(remoteContainer: wire))
        #expect(fresh.exportContainer() == wire, "新设备接收也不能重新加密再上传")
    }

    @Test("真正合并两个密码版本时仍生成含历史的新记录，随后收敛")
    func conflictingCredentialsKeepHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey()
        let a = WebCredentialVault(url: root.appendingPathComponent("a.json"), keySource: key, clock: { 1000 })
        let b = WebCredentialVault(url: root.appendingPathComponent("b.json"), keySource: key, clock: { 2000 })
        a.save(.init(user: "test", password: "older"), for: site)
        b.save(.init(user: "test", password: "newer"), for: site)
        let incoming = try #require(b.exportContainer())
        #expect(a.merge(remoteContainer: incoming))
        #expect(a.exportContainer() != incoming, "本地旧密码必须并入历史，不能直接用远端密文覆盖")
        #expect(a.credential(for: site)?.password == "newer")
        #expect(a.history(for: site).map(\.password) == ["older"])
        #expect(b.merge(remoteContainer: try #require(a.exportContainer())))
        #expect(a.exportContainer() == b.exportContainer())
        #expect(!a.merge(remoteContainer: try #require(b.exportContainer())))
    }

    private var site: WebCredentialKey {
        .init(profile: nil, scheme: "https", host: "fixture.example", port: 443, realm: "test")
    }

    private func seed(_ vault: WebCredentialVault, kind: String) {
        switch kind {
        case "credential": vault.save(.init(user: "test", password: "fixture"), for: site)
        case "form": vault.saveForm(.init(user: "test", password: "fixture"),
            for: WebFormSite(profile: nil, scheme: "https", host: "fixture.example", port: 443))
        case "profile": vault.updateProfile(id: "fixture") { $0.name = "Fixture" }
        case "remote": vault.updateRemote(name: "fixture") { $0.host = "fixture.local" }
        case "task": vault.updateTask(machine: "fixture", session: "session") { $0.task = "Fixture" }
        case "tab": vault.updateTab(machine: "fixture", session: "tab") { $0.url = "https://fixture.example" }
        case "sidebar": vault.updateSidebar(machine: "fixture", workspace: "workspace") { $0.workspaceName = "Fixture" }
        default: preconditionFailure("unknown fixture kind")
        }
    }
}
