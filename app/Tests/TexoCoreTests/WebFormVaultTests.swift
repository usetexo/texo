import CryptoKit
import Foundation
import Testing

@testable import TexoCore

///
@Suite("表单密码")
struct WebFormVaultTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-form-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func site(
        profile: String? = nil, scheme: String = "https", host: String = "example.com",
        port: Int? = nil
    ) -> WebFormSite {
        WebFormSite(profile: profile, scheme: scheme, host: host, port: port)
    }

    private func vault(
        _ url: URL? = nil, key: FixedVaultKey = FixedVaultKey(), at time: Double = 100
    ) -> WebCredentialVault {
        WebCredentialVault(url: url ?? scratch(), keySource: key, clock: { time })
    }


    @Test("存进去，换一个实例还读得回来")
    func survivesAReopen() {
        let url = scratch()
        let source = FixedVaultKey()
        vault(url, key: source).saveForm(
            WebCredential(user: "demo", password: "hunter2"), for: site()
        )

        let reopened = vault(url, key: source)
        #expect(reopened.formCredentials(for: site()) == [
            WebCredential(user: "demo", password: "hunter2"),
        ])
    }

    @Test("同一个站点存得下两个账号")
    func twoAccountsOnOneSite() {
        let store = vault()
        store.saveForm(WebCredential(user: "a", password: "1"), for: site())
        store.saveForm(WebCredential(user: "b", password: "2"), for: site())

        let saved = store.formCredentials(for: site())
        #expect(saved.count == 2)
        #expect(Set(saved.map(\.user)) == ["a", "b"])
    }

    @Test("同一个账号改密码是覆盖，旧的进历史")
    func changingPasswordKeepsHistory() {
        let store = vault()
        store.saveForm(WebCredential(user: "a", password: "old"), for: site())
        store.saveForm(WebCredential(user: "a", password: "new"), for: site())

        #expect(store.formCredentials(for: site()) == [WebCredential(user: "a", password: "new")])
        let key = WebFormKey(site: site(), user: "a")
        #expect(store.formHistory(for: key) == [WebCredential(user: "a", password: "old")])
    }

    @Test("换协议、换端口、换身份都是另一处")
    func siteIsExact() {
        let store = vault()
        store.saveForm(WebCredential(user: "a", password: "1"), for: site())

        #expect(store.formCredentials(for: site(scheme: "http", port: 80)).isEmpty)
        #expect(store.formCredentials(for: site(port: 8443)).isEmpty)
        #expect(store.formCredentials(for: site(profile: "work")).isEmpty)
        #expect(store.formCredentials(for: site(host: "login.example.com")).isEmpty)
        #expect(store.formCredentials(for: site(port: 443)).count == 1)
    }

    @Test("大小写归一到同一处，但账号名不归一")
    func hostIsNormalizedButUserIsNot() {
        let store = vault()
        store.saveForm(WebCredential(user: "demo", password: "1"), for: site())

        #expect(store.formCredentials(for: site(scheme: "HTTPS", host: "Example.COM")).count == 1)
        #expect(store.formCredential(for: WebFormKey(site: site(), user: "demo")) == nil)
    }

    @Test("账号名空的不存")
    func emptyUserIsRejected() {
        let store = vault()
        store.saveForm(WebCredential(user: "", password: "1"), for: site())
        #expect(store.formCredentials(for: site()).isEmpty)
        #expect(store.savedFormKeys().isEmpty)
    }


    @Test("删掉的写墓碑，不会从另一台设备长回来")
    func removalIsATombstone() {
        let shared = FixedVaultKey()
        let a = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        let b = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        a.saveForm(WebCredential(user: "a", password: "1"), for: site())
        #expect(b.merge(remoteContainer: a.exportContainer()!))

        let later = WebCredentialVault(url: scratch(), keySource: shared, clock: { 200 })
        _ = later.merge(remoteContainer: a.exportContainer()!)
        later.removeForm(WebFormKey(site: site(), user: "a"))

        #expect(b.merge(remoteContainer: later.exportContainer()!))
        #expect(b.formCredentials(for: site()).isEmpty)
    }

    @Test("删掉一份浏览身份，它名下的表单密码一起清")
    func forgettingAProfileClearsItsForms() {
        let store = vault()
        store.saveForm(WebCredential(user: "a", password: "1"), for: site(profile: "work"))
        store.saveForm(WebCredential(user: "a", password: "1"), for: site())

        store.forget(profile: "work")
        #expect(store.formCredentials(for: site(profile: "work")).isEmpty)
        #expect(store.formCredentials(for: site()).count == 1)
    }


    @Test("说过永不保存就一直算数，而且能撤销")
    func blockingASiteSticks() {
        let url = scratch()
        let source = FixedVaultKey()
        let store = vault(url, key: source)
        #expect(!store.isFormBlocked(site()))
        store.blockForm(site())
        #expect(store.isFormBlocked(site()))

        let reopened = WebCredentialVault(url: url, keySource: source, clock: { 200 })
        #expect(reopened.isFormBlocked(site()))
        #expect(reopened.blockedFormSites().count == 1)
        #expect(reopened.savedFormKeys().isEmpty)

        reopened.unblockForm(site())
        #expect(!reopened.isFormBlocked(site()))
        #expect(reopened.blockedFormSites().isEmpty)
    }

    @Test("手动存一条就把「永不保存」撤掉")
    func savingClearsTheBlock() {
        let store = vault()
        store.blockForm(site())
        store.saveForm(WebCredential(user: "a", password: "1"), for: site())
        #expect(!store.isFormBlocked(site()))
        #expect(store.formCredentials(for: site()).count == 1)
    }

    @Test("墓碑过期清掉，永不保存留着")
    func blocksOutliveTombstones() {
        let url = scratch()
        let source = FixedVaultKey()
        let store = WebCredentialVault(url: url, keySource: source, clock: { 100 })
        store.saveForm(WebCredential(user: "a", password: "1"), for: site())
        store.removeForm(WebFormKey(site: site(), user: "a"))
        store.blockForm(site())

        let year: Double = 365 * 24 * 3600
        let later = WebCredentialVault(url: url, keySource: source, clock: { 100 + year })
        #expect(later.isFormBlocked(site()))
        #expect(later.formCredentials(for: site()).isEmpty)
    }


    @Test("两台设备各存各的账号，合完两个都在")
    func mergeUnionsAccounts() {
        let shared = FixedVaultKey()
        let a = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        let b = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        a.saveForm(WebCredential(user: "a", password: "1"), for: site())
        b.saveForm(WebCredential(user: "b", password: "2"), for: site())

        #expect(a.merge(remoteContainer: b.exportContainer()!))
        #expect(Set(a.formCredentials(for: site()).map(\.user)) == ["a", "b"])
    }

    @Test("同一个账号两边都改过，新的赢、旧的进历史")
    func mergeKeepsTheNewerAndDemotesTheOlder() {
        let shared = FixedVaultKey()
        let old = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        let new = WebCredentialVault(url: scratch(), keySource: shared, clock: { 200 })
        old.saveForm(WebCredential(user: "a", password: "旧"), for: site())
        new.saveForm(WebCredential(user: "a", password: "新"), for: site())

        #expect(old.merge(remoteContainer: new.exportContainer()!))
        #expect(old.formCredentials(for: site()) == [WebCredential(user: "a", password: "新")])
        #expect(old.formHistory(for: WebFormKey(site: site(), user: "a"))
            == [WebCredential(user: "a", password: "旧")])
    }

    @Test("合并第二遍什么都不做")
    func mergingTwiceChangesNothing() {
        let shared = FixedVaultKey()
        let a = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        let b = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        b.saveForm(WebCredential(user: "b", password: "2"), for: site())

        let container = b.exportContainer()!
        #expect(a.merge(remoteContainer: container))
        #expect(!a.merge(remoteContainer: container))
    }

    @Test("「永不保存」也跟着同步")
    func blocksSync() {
        let shared = FixedVaultKey()
        let a = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        let b = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        a.blockForm(site())

        #expect(b.merge(remoteContainer: a.exportContainer()!))
        #expect(b.isFormBlocked(site()))
    }


    @Test("存一份一模一样的，容器字节不变")
    func resavingTheSameThingIsAnNoOp() {
        let store = vault()
        store.saveForm(WebCredential(user: "a", password: "1"), for: site())
        let before = store.exportContainer()

        store.saveForm(WebCredential(user: "a", password: "1"), for: site())
        #expect(store.exportContainer() == before)
    }


    @Test("换主密钥之后表单密码还在")
    func rekeyCarriesFormsOver() {
        let url = scratch()
        let source = SwappableVaultKey()
        let store = WebCredentialVault(url: url, keySource: source, clock: { 100 })
        store.saveForm(WebCredential(user: "a", password: "1"), for: site())

        let account = SymmetricKey(size: .bits256)
        #expect(store.rekey(to: account))

        let reopened = WebCredentialVault(url: url, keySource: source, clock: { 100 })
        #expect(reopened.formCredentials(for: site()) == [WebCredential(user: "a", password: "1")])
    }
}

private final class SwappableVaultKey: WebVaultKeySource, @unchecked Sendable {
    private let lock = NSLock()
    private var key = SymmetricKey(size: .bits256)

    func vaultKey() -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        return key
    }

    func replace(with key: SymmetricKey) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.key = key
        return true
    }
}
