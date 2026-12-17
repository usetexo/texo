import CryptoKit
import Foundation
import Testing

@testable import TexoCore

@Suite("网页凭据保险库")
struct WebCredentialsTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-vault-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func key(
        profile: String? = nil,
        host: String = "example.com",
        port: Int = 443,
        realm: String = "admin"
    ) -> WebCredentialKey {
        WebCredentialKey(profile: profile, scheme: "https", host: host, port: port, realm: realm)
    }

    @Test("存进去，换一个实例还读得回来")
    func survivesAReopen() {
        let url = scratch()
        let source = FixedVaultKey()
        let vault = WebCredentialVault(url: url, keySource: source)
        vault.save(WebCredential(user: "demo", password: "hunter2"), for: key())

        let reopened = WebCredentialVault(url: url, keySource: source)
        #expect(reopened.credential(for: key()) == WebCredential(user: "demo", password: "hunter2"))
    }

    @Test("换一把主密钥就什么都读不出来")
    func aDifferentKeyReadsNothing() {
        let url = scratch()
        WebCredentialVault(url: url, keySource: FixedVaultKey())
            .save(WebCredential(user: "demo", password: "hunter2"), for: key())

        let stranger = WebCredentialVault(url: url, keySource: FixedVaultKey())
        #expect(stranger.credential(for: key()) == nil)
        #expect(stranger.savedKeys().isEmpty)
    }

    @Test("落盘的文件里搜不到主机名、用户名和密码")
    func nothingIdentifyingHitsTheDisk() throws {
        let url = scratch()
        let vault = WebCredentialVault(url: url, keySource: FixedVaultKey())
        vault.save(
            WebCredential(user: "demo", password: "hunter2"),
            for: key(host: "intranet.corp.example")
        )

        let text = String(decoding:try Data(contentsOf:SQLiteCollections.databaseURL(for:url)),as:UTF8.self)
        #expect(!text.contains("hunter2"))
        #expect(!text.contains("demo"))
        #expect(!text.contains("intranet.corp.example"))
        #expect(!text.contains("admin"), "realm 也是站点信息")
    }

    @Test("文件权限是 0600")
    func theFileIsNotWorldReadable() throws {
        let url = scratch()
        WebCredentialVault(url: url, keySource: FixedVaultKey())
            .save(WebCredential(user: "a", password: "b"), for: key())

        let mode = try FileManager.default.attributesOfItem(atPath: SQLiteCollections.databaseURL(for:url).path)[.posixPermissions]
        #expect(mode as? Int == 0o600)
    }

    @Test("一模一样的密码重存一遍，文件一个字节都不动")
    func rewritingTheSameCredentialLeavesTheFileAlone() throws {
        let url = scratch()
        let source = FixedVaultKey()
        let vault = WebCredentialVault(url: url, keySource: source)
        vault.save(WebCredential(user: "a", password: "b"), for: key(host: "one.example"))
        vault.save(WebCredential(user: "c", password: "d"), for: key(host: "two.example"))
        let first = try Data(contentsOf: SQLiteCollections.databaseURL(for:url))

        let again = WebCredentialVault(url: url, keySource: source)
        again.save(WebCredential(user: "a", password: "b"), for: key(host: "one.example"))
        #expect(try Data(contentsOf: SQLiteCollections.databaseURL(for:url)) == first)

        again.save(WebCredential(user: "a", password: "changed"), for: key(host: "one.example"))
        #expect(try Data(contentsOf: SQLiteCollections.databaseURL(for:url)) != first)
    }

    @Test("浏览身份不同就是两条凭据")
    func profilesDoNotShareCredentials() {
        let vault = WebCredentialVault(url: scratch(), keySource: FixedVaultKey())
        let work = UUID().uuidString
        let personal = UUID().uuidString
        vault.save(WebCredential(user: "work", password: "1"), for: key(profile: work))
        vault.save(WebCredential(user: "me", password: "2"), for: key(profile: personal))

        #expect(vault.credential(for: key(profile: work))?.user == "work")
        #expect(vault.credential(for: key(profile: personal))?.user == "me")
        #expect(vault.credential(for: key(profile: nil)) == nil)
    }

    @Test("realm 不同就是两条凭据")
    func realmsDoNotShareCredentials() {
        let vault = WebCredentialVault(url: scratch(), keySource: FixedVaultKey())
        vault.save(WebCredential(user: "a", password: "1"), for: key(realm: "admin"))
        vault.save(WebCredential(user: "b", password: "2"), for: key(realm: "metrics"))

        #expect(vault.credential(for: key(realm: "admin"))?.user == "a")
        #expect(vault.credential(for: key(realm: "metrics"))?.user == "b")
    }

    @Test("主机名和 scheme 的大小写不算两处")
    func hostCaseIsNormalized() {
        let vault = WebCredentialVault(url: scratch(), keySource: FixedVaultKey())
        vault.save(WebCredential(user: "a", password: "1"), for: key(host: "Example.COM"))
        #expect(vault.credential(for: key(host: "example.com"))?.user == "a")
        #expect(
            WebCredentialKey(profile: nil, scheme: "HTTPS", host: "H", port: 1, realm: nil).scheme
                == "https"
        )
    }

    @Test("同一处再存一次是覆盖，不是并存")
    func savingTwiceOverwrites() {
        let vault = WebCredentialVault(url: scratch(), keySource: FixedVaultKey())
        vault.save(WebCredential(user: "a", password: "old"), for: key())
        vault.save(WebCredential(user: "a", password: "new"), for: key())
        #expect(vault.credential(for: key())?.password == "new")
        #expect(vault.savedKeys().count == 1)
    }

    @Test("删掉一份浏览身份，它那些凭据跟着走")
    func forgettingAProfileTakesItsCredentials() {
        let vault = WebCredentialVault(url: scratch(), keySource: FixedVaultKey())
        let doomed = UUID().uuidString
        vault.save(WebCredential(user: "a", password: "1"), for: key(profile: doomed))
        vault.save(WebCredential(user: "b", password: "2"), for: key(profile: nil))

        vault.forget(profile: doomed)
        #expect(vault.credential(for: key(profile: doomed)) == nil)
        #expect(vault.credential(for: key(profile: nil))?.user == "b")
    }

    @Test("拿不到主密钥时只在内存里活着，一个字都不写盘")
    func withoutAKeyItStaysInMemory() {
        let url = scratch()
        let vault = WebCredentialVault(url: url, keySource: NoVaultKey())
        #expect(vault.isEphemeral)

        vault.save(WebCredential(user: "a", password: "1"), for: key())
        #expect(vault.credential(for: key())?.password == "1")
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("比这份 app 新的容器只读不写")
    func aNewerContainerIsLeftAlone() throws {
        let url = scratch()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let future = #"{"version":99,"cipher":"?","kdf":"?","entries":[]}"#
        try future.write(to: url, atomically: true, encoding: .utf8)

        let vault = WebCredentialVault(url: url, keySource: FixedVaultKey())
        vault.save(WebCredential(user: "a", password: "1"), for: key())

        #expect(try String(contentsOf: url, encoding: .utf8) == future)
    }
}

private struct NoVaultKey: WebVaultKeySource {
    func vaultKey() -> SymmetricKey? { nil }
}


@Suite("保险库主密钥")
struct FileVaultKeyTests {
    private func root() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-vaultkey-\(UUID().uuidString)").path
    }

    private func keyPath(_ root: String) -> String { root + "/web-vault.key" }

    @Test("头一回生成一把，落在 web-vault.key，权限 0600")
    func createsTheKeyFile() throws {
        let root = root()
        let key = FileVaultKey(root: root, legacy: NoLegacyKey()).vaultKey()
        #expect(key != nil)

        let attrs = try FileManager.default.attributesOfItem(atPath: keyPath(root))
        #expect(attrs[.size] as? Int == 32)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
    }

    @Test("第二次起来用的还是同一把，不重新生成")
    func reusesTheKeyOnDisk() {
        let root = root()
        let first = FileVaultKey(root: root, legacy: NoLegacyKey()).vaultKey()
        let second = FileVaultKey(root: root, legacy: NoLegacyKey()).vaultKey()
        #expect(first == second)
    }

    @Test("钥匙串里的旧密钥搬到文件里，老密文照样解得开")
    func migratesTheLegacyKey() throws {
        let root = root()
        let old = SymmetricKey(size: .bits256)
        let container = URL(fileURLWithPath: root).appendingPathComponent("web-credentials.json")

        let before = WebCredentialVault(url: container, keySource: FixedVaultKey(old))
        let key = WebCredentialKey(
            profile: nil, scheme: "https", host: "example.com", port: 443, realm: "admin"
        )
        before.save(WebCredential(user: "demo", password: "hunter2"), for: key)

        let legacy = KeychainStub(old)
        let source = FileVaultKey(root: root, legacy: legacy)
        #expect(source.vaultKey() == old)
        #expect(legacy.discarded)

        let after = WebCredentialVault(url: container, keySource: FileVaultKey(root: root, legacy: NoLegacyKey()))
        #expect(after.credential(for: key)?.password == "hunter2")
    }

    @Test("搬不动而容器还在时，绝不新造一把")
    func refusesToOverwriteAContainerItCannotRead() throws {
        let root = root()
        let container = URL(fileURLWithPath: root).appendingPathComponent("web-credentials.json")
        WebCredentialVault(url: container, keySource: FixedVaultKey())
            .save(
                WebCredential(user: "demo", password: "hunter2"),
                for: WebCredentialKey(
                    profile: nil, scheme: "https", host: "example.com", port: 443, realm: "admin"
                )
            )
        let sealed = try Data(contentsOf:SQLiteCollections.databaseURL(for:container))

        let source = FileVaultKey(root: root, legacy: NoLegacyKey())
        #expect(source.vaultKey() == nil)
        #expect(!FileManager.default.fileExists(atPath: keyPath(root)))

        let vault = WebCredentialVault(url: container, keySource: source)
        #expect(vault.isEphemeral)
        vault.save(
            WebCredential(user: "b", password: "2"),
            for: WebCredentialKey(
                profile: nil, scheme: "https", host: "other.example", port: 443, realm: ""
            )
        )
        #expect(try Data(contentsOf:SQLiteCollections.databaseURL(for:container)) == sealed)
    }
}

private struct NoLegacyKey: LegacyVaultKey {
    func existingKey() -> SymmetricKey? { nil }
    func discard() {}
}

private final class KeychainStub: LegacyVaultKey, @unchecked Sendable {
    private let key: SymmetricKey
    private(set) var discarded = false

    init(_ key: SymmetricKey) { self.key = key }

    func existingKey() -> SymmetricKey? { key }
    func discard() { discarded = true }
}
