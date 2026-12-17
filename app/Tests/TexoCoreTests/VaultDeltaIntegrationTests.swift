import Foundation
import Testing
@testable import TexoCore

@Suite("保险库增量 HTTP 互通")
struct VaultDeltaIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TEXO_VAULT_DELTA_SERVER"] != nil))
    func twoDevicesAgainstRustService() async throws {
        let base = URL(string: ProcessInfo.processInfo.environment["TEXO_VAULT_DELTA_SERVER"]!)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = FixedVaultKey()
        let a = WebCredentialVault(url: root.appendingPathComponent("a.json"), keySource: key)
        let b = WebCredentialVault(url: root.appendingPathComponent("b.json"), keySource: key)
        let fields = Dictionary(uniqueKeysWithValues: (0..<1000).map {
            (WorkspaceSyncProjection.key(["session", "machine/session-\($0)", "note"]), Data("\"workspace fixture\"".utf8))
        })
        try a.collectWorkspaceOperations(local: WorkspaceSyncProjection(fields: fields), writer: "machine")
        a.updateRemote(name: "new-desktop") {
            $0.desktop = true; $0.relayName = "new-desktop"; $0.workspaceOperationCompression = true
        }
        let originalBytes = try #require(a.exportContainer()).count
        a.compactWorkspaceOperations()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let sessionA = URLSession(configuration: configuration), sessionB = URLSession(configuration: configuration)
        defer { sessionA.invalidateAndCancel(); sessionB.invalidateAndCancel() }
        let first = SyncEngine(vault: a, client: SyncClient(baseURL: base, session: sessionA), stateURL: root.appendingPathComponent("account-a.json"))
        let peer = SyncEngine(vault: b, client: SyncClient(baseURL: base, session: sessionB), stateURL: root.appendingPathComponent("account-b.json"))
        let email = "delta-\(UUID().uuidString.lowercased())@example.test"
        _ = try await first.register(email: email, password: "fixture password")
        try await peer.login(email: email, password: "fixture password")
        for _ in 0..<3 { try await first.sync(); try await peer.sync() }
        #expect(a.exportContainer() == b.exportContainer())
        let bytesAfter = try #require(a.exportContainer()).count
        #expect(bytesAfter < originalBytes / 3, "before=\(originalBytes) after=\(bytesAfter)")
        #expect(a.syncedWorkspaces() == b.syncedWorkspaces())
        let site = WebCredentialKey(profile: nil, scheme: "https", host: "fixture.example", port: 443, realm: "test")
        a.save(.init(user: "fixture", password: "changed once"), for: site)
        try await first.sync(); try await peer.sync()
        #expect(b.credential(for: site)?.password == "changed once")
        let settled = a.exportContainer()
        try await first.sync(); try await peer.sync()
        #expect(a.exportContainer() == settled)
        #expect(b.exportContainer() == settled)
        let remote = try await SyncClient(baseURL: base, session: sessionA).health()
        #expect(!remote.isEmpty)
    }
}
