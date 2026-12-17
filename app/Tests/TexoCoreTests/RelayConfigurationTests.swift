import Foundation
import Testing

@testable import TexoCore

@Suite("桌面中继", .serialized)
struct RelayConfigurationTests {
    @Test func waveOneEventIDWireVectors() {
        let key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        #expect(ReplicaMutation(key: key, box: "YWJj", parents: []).id == "a943eccc7f567b7aa0be7650f878636181224ced70b83e2fa9b148315da561ce")
        #expect(ReplicaMutation(key: key, box: "YWJj", parents: [], retired: true).id == "145fb3aa2e3f0ff6480cde32e2c42f95ba9e88bcfdb5dcc98ab5d86d90fefe45")
        // W1 keeps committed IDs unchanged in the replica log.
        let historical = "197d964b4de696765989b7676e2f09d8312d6645c6366c8650e2a9e0b2cf09b7"
        let hash = replicaHash(Data("YWJj".utf8))
        #expect(ReplicaMutation.matchesStoredHead(historical, key: key, boxHash: hash, retired: false))
        #expect(!ReplicaMutation.matchesStoredHead(historical, key: key, boxHash: hash, retired: true))
    }

    @Test("Mac 与 Rust 和手机使用同一把派生密钥")
    func matchesTheSharedGolden() throws {
        let path = TestSources.directory
            .appendingPathComponent("../../../test-fixtures/relay-crypto-golden.json")
        let golden = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        let encodedKey = try #require(golden["vaultKey"] as? String)
        let vault = try #require(Data(base64Encoded: encodedKey))
        let name = try #require(golden["name"] as? String)
        #expect(RelayConfiguration.channelKey(vaultKey: vault, name: name).base64EncodedString() == golden["channelKey"] as? String)
    }

    @Test("授权文件仅当前用户可读，重复同步不重写，退出登录删除授权")
    func credentialsHaveALocalLifecycle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-relay-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = RelayConfiguration.Host(server: "https://sync.example/sync", name: "mac-test", token: "scoped", key: "derived", generation: "hash")
        let access = RelayConfiguration.Access(server: host.server, token: "account", keys: [host.name: host.key])
        #expect(try RelayConfiguration.write(host: host, access: access, root: root.path))
        #expect(RelayConfiguration.host(root: root.path) == host)
        for file in ["relay.json", "relay-client.json"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(file).path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        }
        #expect(try !RelayConfiguration.write(host: host, access: access, root: root.path))
        RelayConfiguration.clear(root: root.path)
        #expect(RelayConfiguration.host(root: root.path) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("relay-client.json").path))
    }

    @Test("同步保存中继身份，不覆盖目标 Mac 的真实 core 路径")
    func remoteRecordKeepsBothTransports() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-relay-vault-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        vault.putRemote(.init(name: "mac-test", host: "user@mac.local", texoHome: nil,
                              auto: false, texoBin: "/Applications/Texo.app/Contents/MacOS/texo", relayName: "mac-test", desktop: true))
        let remote = try #require(vault.syncedRemotes().first)
        #expect(remote.relayName == "mac-test")
        #expect(remote.texoBin == "/Applications/Texo.app/Contents/MacOS/texo")
        vault.removeRemote(name: remote.name)
        #expect(vault.syncedRemotes().isEmpty)
    }

    @Test("主账号授权只用于客户端，host 登记缓存且退出时吊销")
    func accountEnrollmentAndRevocation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("texo-relay-account-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = root.appendingPathComponent("sync-account.json")
        try Data(#"{"email":"test@example.test","token":"full-account-token","version":0}"#.utf8).write(to: state)
        let vault = WebCredentialVault(url: root.appendingPathComponent("vault.json"), keySource: FixedVaultKey())
        vault.putRemote(.init(name: "mac-other", host: "other.local", texoHome: nil, auto: true, relayName: "mac-other"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RelayTestProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        RelayTestProtocol.requests = []
        let engine = SyncEngine(vault: vault,
            client: SyncClient(baseURL: URL(string: "https://example.test/sync/")!, session: session), stateURL: state)
        #expect(try await engine.prepareRelay(name: "mac-test"))
        #expect(try await !engine.prepareRelay(name: "mac-test"))
        #expect(RelayTestProtocol.requests.count == 1)
        let enrollment = try #require(RelayTestProtocol.requests.first)
        #expect(enrollment.url?.path == "/sync/v1/relay/enroll")
        #expect(enrollment.value(forHTTPHeaderField: "Authorization") == "Bearer full-account-token")
        let host = try #require(RelayConfiguration.host(root: root.path))
        #expect(host.token == "scoped-host-token")
        #expect(!String(decoding: try Data(contentsOf: root.appendingPathComponent("relay.json")), as: UTF8.self).contains("full-account-token"))
        let access = try JSONDecoder().decode(RelayConfiguration.Access.self, from: Data(contentsOf: root.appendingPathComponent("relay-client.json")))
        #expect(access.token == "full-account-token")
        #expect(access.keys["mac-test"] == host.key)
        #expect(access.keys["mac-other"] != host.key)
        await engine.stopRelay()
        #expect(RelayConfiguration.host(root: root.path) == nil)
        let revocation = try #require(RelayTestProtocol.requests.last)
        #expect(revocation.url?.path == "/sync/v1/logout")
        #expect(revocation.value(forHTTPHeaderField: "Authorization") == "Bearer scoped-host-token")
    }
}

private final class RelayTestProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"token":"scoped-host-token"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
