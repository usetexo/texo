import CryptoKit
import Foundation
import Testing

@testable import TexoCore

///
@Suite("保险库合并")
struct VaultMergeTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-merge-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func key(host: String = "example.com", realm: String = "admin") -> WebCredentialKey {
        WebCredentialKey(profile: nil, scheme: "https", host: host, port: 443, realm: realm)
    }

    private func device(_ shared: FixedVaultKey, at time: Double) -> WebCredentialVault {
        WebCredentialVault(url: scratch(), keySource: shared, clock: { time })
    }


    @Test("只在一边的条目会被带过来")
    func mergePullsInWhatTheOtherSideHas() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        let b = device(shared, at: 100)
        a.save(WebCredential(user: "a", password: "1"), for: key(host: "one.example"))
        b.save(WebCredential(user: "b", password: "2"), for: key(host: "two.example"))

        #expect(a.merge(remoteContainer: b.exportContainer()!))
        #expect(a.credential(for: key(host: "one.example"))?.user == "a")
        #expect(a.credential(for: key(host: "two.example"))?.user == "b")
    }

    @Test("合并第二遍什么都不做")
    func mergingTwiceChangesNothing() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        let b = device(shared, at: 100)
        b.save(WebCredential(user: "b", password: "2"), for: key())

        let container = b.exportContainer()!
        #expect(a.merge(remoteContainer: container))
        #expect(!a.merge(remoteContainer: container))
    }

    @Test("解不开的条目不动本地的东西，而且原样收下带着走")
    func undecryptableEntriesAreKeptNotDropped() throws {
        let mine = FixedVaultKey()
        let a = device(mine, at: 100)
        a.save(WebCredential(user: "a", password: "1"), for: key())

        let stranger = device(FixedVaultKey(), at: 200)
        stranger.save(WebCredential(user: "x", password: "x"), for: key(host: "other.example"))
        a.merge(remoteContainer: stranger.exportContainer()!)

        #expect(a.credential(for: key())?.user == "a")
        #expect(a.savedKeys().count == 1)

        let container = try JSONSerialization.jsonObject(with: a.exportContainer()!)
        let entries = (container as! [String: Any])["entries"] as! [[String: Any]]
        #expect(entries.count == 2, "自己那条 + 收下的那条，一共两条")
    }


    @Test("同一处两个密码，新的赢")
    func theNewerCredentialWins() {
        let shared = FixedVaultKey()
        let old = device(shared, at: 100)
        let new = device(shared, at: 200)
        old.save(WebCredential(user: "me", password: "旧"), for: key())
        new.save(WebCredential(user: "me", password: "新"), for: key())

        #expect(old.merge(remoteContainer: new.exportContainer()!))
        #expect(old.credential(for: key())?.password == "新")

        #expect(new.merge(remoteContainer: old.exportContainer()!))
        #expect(new.credential(for: key())?.password == "新")
    }

    @Test("输的那份不丢，降级成历史")
    func theLoserIsKeptAsHistory() {
        let shared = FixedVaultKey()
        let old = device(shared, at: 100)
        let new = device(shared, at: 200)
        old.save(WebCredential(user: "me", password: "旧"), for: key())
        new.save(WebCredential(user: "me", password: "新"), for: key())
        old.merge(remoteContainer: new.exportContainer()!)

        #expect(old.history(for: key()).contains(WebCredential(user: "me", password: "旧")))
    }

    @Test("历史不会无限涨")
    func historyIsCapped() {
        let shared = FixedVaultKey()
        let vault = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        for i in 1 ... 10 {
            vault.save(WebCredential(user: "me", password: "第\(i)个"), for: key())
        }
        #expect(vault.history(for: key()).count <= VaultRecord.historyLimit)
        #expect(vault.history(for: key()).first?.password == "第9个")
    }

    @Test("同一台设备上换密码，旧的也留一条")
    func changingOnOneDeviceAlsoKeepsHistory() {
        let vault = WebCredentialVault(url: scratch(), keySource: FixedVaultKey(), clock: { 100 })
        vault.save(WebCredential(user: "me", password: "旧"), for: key())
        vault.save(WebCredential(user: "me", password: "新"), for: key())
        #expect(vault.history(for: key()) == [WebCredential(user: "me", password: "旧")])
    }


    @Test("删掉的条目不会从另一台设备长回来")
    func deletionsDoNotComeBack() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        let b = device(shared, at: 100)
        a.save(WebCredential(user: "me", password: "1"), for: key())
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.credential(for: key()) != nil)

        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.remove(key())
        #expect(aLater.credential(for: key()) == nil)

        #expect(b.merge(remoteContainer: aLater.exportContainer()!))
        #expect(b.credential(for: key()) == nil, "删掉的条目又长回来了")
        #expect(b.savedKeys().isEmpty)
    }

    @Test("删掉之后另一台又改了密码，看谁更新")
    func deletionAndEditRaceOnTime() {
        let shared = FixedVaultKey()

        let deleted = device(shared, at: 300)
        deleted.save(WebCredential(user: "me", password: "1"), for: key())
        deleted.remove(key())
        let edited = device(shared, at: 200)
        edited.save(WebCredential(user: "me", password: "2"), for: key())

        #expect(deleted.merge(remoteContainer: edited.exportContainer()!) == false
            || deleted.credential(for: key()) == nil)
        #expect(deleted.credential(for: key()) == nil)
        #expect(deleted.history(for: key()).isEmpty)

        let late = device(shared, at: 500)
        late.save(WebCredential(user: "me", password: "3"), for: key())
        let tombstoned = device(shared, at: 100)
        tombstoned.save(WebCredential(user: "me", password: "0"), for: key())
        tombstoned.remove(key())

        late.merge(remoteContainer: tombstoned.exportContainer()!)
        #expect(late.credential(for: key())?.password == "3")
    }

    @Test("墓碑不进「已保存的登录」，也不算一条凭据")
    func tombstonesAreInvisible() {
        let vault = WebCredentialVault(url: scratch(), keySource: FixedVaultKey(), clock: { 100 })
        vault.save(WebCredential(user: "me", password: "1"), for: key())
        vault.remove(key())
        #expect(vault.credential(for: key()) == nil)
        #expect(vault.savedKeys().isEmpty)
        #expect(vault.history(for: key()).isEmpty)
    }

    @Test("墓碑过了保质期会被清掉")
    func oldTombstonesGetPruned() {
        let shared = FixedVaultKey()
        let url = scratch()
        let vault = WebCredentialVault(url: url, keySource: shared, clock: { 100 })
        vault.save(WebCredential(user: "me", password: "1"), for: key())
        vault.remove(key())

        let later = WebCredentialVault(
            url: url, keySource: shared, clock: { 100 + 365 * 24 * 3600 }
        )
        #expect(later.savedKeys().isEmpty)
        let container = try! JSONSerialization.jsonObject(
            with: later.exportContainer()!
        ) as! [String: Any]
        #expect((container["entries"] as! [Any]).isEmpty)
    }

    @Test("删掉一份浏览身份，写的也是墓碑")
    func forgettingAProfileWritesTombstones() {
        let shared = FixedVaultKey()
        let doomed = UUID().uuidString
        let a = device(shared, at: 100)
        let profiled = WebCredentialKey(
            profile: doomed, scheme: "https", host: "example.com", port: 443, realm: "admin"
        )
        a.save(WebCredential(user: "me", password: "1"), for: profiled)

        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)

        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.forget(profile: doomed)

        b.merge(remoteContainer: aLater.exportContainer()!)
        #expect(b.credential(for: profiled) == nil)
    }
}

///
@Suite("浏览身份同步")
struct ProfileSyncTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-profile-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func device(_ shared: FixedVaultKey, at time: Double) -> WebCredentialVault {
        WebCredentialVault(url: scratch(), keySource: shared, clock: { time })
    }

    @Test("身份跟着容器同步过去")
    func profilesTravel() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        let b = device(shared, at: 100)
        let work = WebProfile(name: "公司")
        a.putProfile(work)

        #expect(b.merge(remoteContainer: a.exportContainer()!))
        #expect(b.syncedProfiles() == [work])
    }

    @Test("改名按时间戳，新的赢")
    func renamesFollowTheClock() {
        let shared = FixedVaultKey()
        let profile = WebProfile(name: "旧名字")
        let early = device(shared, at: 100)
        early.putProfile(profile)
        let late = device(shared, at: 200)
        late.merge(remoteContainer: early.exportContainer()!)
        late.putProfile(WebProfile(id: profile.id, name: "新名字"))

        early.merge(remoteContainer: late.exportContainer()!)
        #expect(early.syncedProfiles().first?.name == "新名字")
    }

    @Test("删掉的身份不会从另一台长回来，而且墓碑不带名字")
    func deletionsStickAndCarryNoName() throws {
        let shared = FixedVaultKey()
        let profile = WebProfile(name: "客户 A")
        let a = device(shared, at: 100)
        a.putProfile(profile)
        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)

        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.removeProfile(id: profile.token)
        #expect(aLater.syncedProfiles().isEmpty)

        b.merge(remoteContainer: aLater.exportContainer()!)
        #expect(b.syncedProfiles().isEmpty, "删掉的身份又长回来了")

        let dumped = String(data: aLater.exportContainer()!, encoding: .utf8)!
        #expect(!dumped.contains("客户"))
    }

    @Test("身份和凭据在同一个容器里互不干扰")
    func profilesAndCredentialsCoexist() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        let profile = WebProfile(name: "公司")
        a.putProfile(profile)
        let scoped = WebCredentialKey(
            profile: profile.token, scheme: "https", host: "intranet.example",
            port: 443, realm: "admin"
        )
        a.save(WebCredential(user: "me", password: "1"), for: scoped)

        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedProfiles() == [profile])
        #expect(b.credential(for: scoped)?.password == "1")
    }

    @Test("头一回把 settings 里已有的搬进来，之后不再覆盖")
    func seedingOnlyHappensOnce() {
        let shared = FixedVaultKey()
        let existing = [WebProfile(name: "甲"), WebProfile(name: "乙")]
        let vault = device(shared, at: 100)
        vault.seedProfiles(from: existing)
        #expect(vault.syncedProfiles().count == 2)

        vault.removeProfile(id: existing[0].token)
        vault.seedProfiles(from: existing)
        #expect(vault.syncedProfiles().count == 1)
    }
}

///
@Suite("远端清单同步")
struct RemoteSyncTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-remote-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func device(_ shared: FixedVaultKey, at time: Double) -> WebCredentialVault {
        WebCredentialVault(url: scratch(), keySource: shared, clock: { time })
    }

    private let core = SyncedRemote(name: "core", host: "build-host", texoHome: nil, auto: true)

    @Test("远端跟着容器同步过去")
    func remotesTravel() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.putRemote(core)
        let b = device(shared, at: 100)

        #expect(b.merge(remoteContainer: a.exportContainer()!))
        #expect(b.syncedRemotes() == [core])
    }

    @Test("改地址是改这一条，不是新增一条")
    func theNameIsThePrimaryKey() {
        let shared = FixedVaultKey()
        let early = device(shared, at: 100)
        early.putRemote(core)
        let late = device(shared, at: 200)
        late.merge(remoteContainer: early.exportContainer()!)
        late.putRemote(SyncedRemote(name: "core", host: "192.0.2.9", texoHome: nil, auto: true))

        early.merge(remoteContainer: late.exportContainer()!)
        #expect(early.syncedRemotes().count == 1, "同一个名字不该变成两条")
        #expect(early.syncedRemotes().first?.host == "192.0.2.9")
    }

    @Test("删掉的远端不会从别的设备长回来，墓碑里不留地址")
    func deletionsStickAndCarryNoHost() {
        let shared = FixedVaultKey()
        let secret = SyncedRemote(name: "box", host: "root@10.1.2.3", texoHome: nil, auto: true)
        let a = device(shared, at: 100)
        a.putRemote(secret)
        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)

        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.removeRemote(name: "box")

        b.merge(remoteContainer: aLater.exportContainer()!)
        #expect(b.syncedRemotes().isEmpty, "删掉的远端又长回来了")
        let dumped = String(data: aLater.exportContainer()!, encoding: .utf8)!
        #expect(!dumped.contains("10.1.2.3"))
    }

    @Test("三种东西在同一个容器里互不干扰")
    func allThreeKindsCoexist() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        let profile = WebProfile(name: "公司")
        a.putProfile(profile)
        a.putRemote(core)
        a.save(
            WebCredential(user: "me", password: "1"),
            for: WebCredentialKey(
                profile: nil, scheme: "https", host: "x.example", port: 443, realm: "r"
            )
        )

        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedRemotes() == [core])
        #expect(b.syncedProfiles() == [profile])
        #expect(b.savedKeys().count == 1)
    }
}

///
@Suite("跨机器待办")
struct TaskSyncTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-task-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func device(_ shared: FixedVaultKey, at time: Double) -> WebCredentialVault {
        WebCredentialVault(url: scratch(), keySource: shared, clock: { time })
    }

    private func task(_ session: String, _ what: String) -> SyncedTask {
        SyncedTask(
            machine: "mac-a", machineName: "MacBook Pro",
            session: session, task: what, cwd: "~/proton/x"
        )
    }

    @Test("别的机器上的待办看得见，自己的不重复列")
    func onlyOtherMachinesShowUp() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishTasks([task("s1", "改点击开关")], from: "mac-a")

        #expect(a.syncedTasks(excluding: "mac-a").isEmpty)

        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        let seen = b.syncedTasks(excluding: "mac-b")
        #expect(seen.count == 1)
        #expect(seen.first?.task == "改点击开关")
        #expect(seen.first?.machineName == "MacBook Pro", "得说清该去哪台机器上干")
    }

    @Test("事情做完了，别的设备上跟着消失")
    func finishedWorkDisappears() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishTasks([task("s1", "改点击开关"), task("s2", "查部署")], from: "mac-a")
        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedTasks(excluding: "mac-b").count == 2)

        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.publishTasks([task("s2", "查部署")], from: "mac-a")

        b.merge(remoteContainer: aLater.exportContainer()!)
        let left = b.syncedTasks(excluding: "mac-b")
        #expect(left.count == 1)
        #expect(left.first?.session == "s2")
    }

    @Test("墓碑里不留待办正文和目录")
    func tombstonesCarryNothing() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishTasks([task("s1", "给客户 A 改报价单")], from: "mac-a")
        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.publishTasks([], from: "mac-a")

        let dumped = String(data: aLater.exportContainer()!, encoding: .utf8)!
        #expect(!dumped.contains("客户"))
        #expect(!dumped.contains("proton"))
    }

    @Test("内容没变就不重写——会话状态每秒都在抖")
    func republishingTheSameThingIsFree() throws {
        let shared = FixedVaultKey()
        let vault = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        vault.publishTasks([task("s1", "改点击开关")], from: "mac-a")
        let first = vault.exportContainer()

        vault.publishTasks([task("s1", "改点击开关")], from: "mac-a")
        #expect(vault.exportContainer() == first)
    }

    @Test("两台机器各自的会话 id 撞了也不会串")
    func sessionIdsAreScopedToTheirMachine() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishTasks([task("a3f9k2", "A 上的事")], from: "mac-a")
        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        b.publishTasks([
            SyncedTask(
                machine: "mac-b", machineName: "iMac",
                session: "a3f9k2", task: "B 上的事", cwd: "~/y"
            ),
        ], from: "mac-b")

        let fromB = b.syncedTasks(excluding: "mac-b")
        #expect(fromB.count == 1)
        #expect(fromB.first?.task == "A 上的事", "两条被当成同一条了")
    }
}

///
@Suite("侧边栏同步")
struct SidebarSyncTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-sidebar-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func device(_ shared: FixedVaultKey, at time: Double) -> WebCredentialVault {
        WebCredentialVault(url: scratch(), keySource: shared, clock: { time })
    }

    private func tree(_ workspace: String, folder: String = "工作") -> SyncedSidebar {
        SyncedSidebar(
            machine: "mac-a", machineName: "MacBook Pro",
            workspace: workspace, workspaceName: "proton", current: true,
            nodes: [
                .init(isFolder: true, id: "f1", name: folder, depth: 0, collapsed: true, count: 1),
                .init(
                    isFolder: false, id: "local/s1", name: "改 Android 那份 tab", depth: 1,
                    rank: 0, kind: "terminal"
                ),
                .init(
                    isFolder: false, id: "local/s2", name: "游戏社", depth: 0,
                    rank: 3, kind: "web", url: "https://example-service.com/plays"
                ),
            ]
        )
    }

    @Test("整棵树同步过去，层级、折叠、计数都在")
    func theTreeTravels() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishSidebars([tree("w1")], from: "mac-a")
        #expect(a.syncedSidebars(excluding: "mac-a").isEmpty, "本机自己那棵不该再列一遍")

        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        let got = b.syncedSidebars(excluding: "mac-b")
        #expect(got.count == 1)
        #expect(got.first?.current == true, "手机默认要停在那台机器正开着的工作区上")
        #expect(got.first?.nodes.map(\.depth) == [0, 1, 0])
        #expect(got.first?.nodes.first?.collapsed == true)
        #expect(got.first?.nodes.first?.count == 1)
        #expect(got.first?.nodes.last?.url == "https://example-service.com/plays")
        #expect(got.first?.nodes[1].url.isEmpty == true)
        #expect(got.first?.nodes[1].rank == 0, "「在等你」那一档要传过去")
    }

    @Test("关掉开关要把整棵树撤回，而且不留名字")
    func turningItOffRetracts() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishSidebars([tree("w1", folder: "客户内网")], from: "mac-a")
        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedSidebars(excluding: "mac-b").count == 1)

        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.publishSidebars([], from: "mac-a")
        b.merge(remoteContainer: aLater.exportContainer()!)
        #expect(b.syncedSidebars(excluding: "mac-b").isEmpty, "关掉开关之后别的设备上还看得见")

        let dumped = String(data: aLater.exportContainer()!, encoding: .utf8)!
        #expect(!dumped.contains("客户内网"))
    }

    @Test("删掉一个工作区，那棵树跟着消失")
    func droppingAWorkspaceRemovesItsTree() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishSidebars([tree("w1"), tree("w2")], from: "mac-a")
        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedSidebars(excluding: "mac-b").count == 2)

        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.publishSidebars([tree("w2")], from: "mac-a")
        b.merge(remoteContainer: aLater.exportContainer()!)
        #expect(b.syncedSidebars(excluding: "mac-b").map(\.workspace) == ["w2"])
    }

    @Test("工作区照那台机器菜单的先后排，不按名字")
    func workspacesKeepTheirMenuOrder() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        func at(_ id: String, _ name: String, _ order: Int) -> SyncedSidebar {
            var t = tree(id)
            t.workspaceName = name
            t.order = order
            return t
        }
        a.publishSidebars([at("w1", "alpha", 1), at("w2", "zeta", 0)], from: "mac-a")
        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedSidebars(excluding: "mac-b").map(\.workspaceName) == ["zeta", "alpha"])
    }

    @Test("树没变就不重写")
    func republishingIsFree() {
        let shared = FixedVaultKey()
        let vault = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        vault.publishSidebars([tree("w1")], from: "mac-a")
        let first = vault.exportContainer()
        vault.publishSidebars([tree("w1")], from: "mac-a")
        #expect(vault.exportContainer() == first)
    }
}

///
@Suite("网页标签页同步")
struct TabSyncTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-tab-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func device(_ shared: FixedVaultKey, at time: Double) -> WebCredentialVault {
        WebCredentialVault(url: scratch(), keySource: shared, clock: { time })
    }

    private func tab(_ session: String, _ url: String) -> SyncedTab {
        SyncedTab(
            machine: "mac-a", machineName: "MacBook Pro",
            session: session, url: url, title: "标题"
        )
    }

    @Test func explicitBrowserBindingTravelsInEncryptedTabsAndSidebars() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        var pinned = tab("pinned", "https://example.test/private")
        pinned.onHost = true
        a.publishTabs([tab("ordinary", "https://example.test"), pinned], from: "mac-a")
        a.publishSidebars([SyncedSidebar(machine: "mac-a", machineName: "A", workspace: "w", workspaceName: "W", current: true,
            nodes: [SyncedSidebar.Node(isFolder: false, id: "pinned", name: "Pinned", depth: 0, kind: "web", url: pinned.url, onHost: true)])], from: "mac-a")
        let b = device(shared, at: 200)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedTabs(excluding: "mac-b").first { $0.session == "pinned" }?.onHost == true)
        #expect(b.syncedTabs(excluding: "mac-b").first { $0.session == "ordinary" }?.onHost == false)
        #expect(b.syncedSidebars(excluding: "mac-b").first?.nodes.first?.onHost == true)
        let legacy = Data(#"{"machine":"mac-a","session":"old","machineName":"A","url":"https://example.test","title":"Old"}"#.utf8)
        #expect((try? JSONDecoder().decode(TabRecord.self, from: legacy))?.onHost == nil)
    }

    @Test("开着的网页同步过去，自己的不重复列")
    func tabsTravel() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishTabs([tab("s1", "https://example.com/x")], from: "mac-a")
        #expect(a.syncedTabs(excluding: "mac-a").isEmpty, "本机自己的不该再列一遍")

        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedTabs(excluding: "mac-b").first?.url == "https://example.com/x")
    }

    @Test("关掉开关要把已经传上去的撤回")
    func turningItOffRetracts() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishTabs([tab("s1", "https://intranet.corp/secret")], from: "mac-a")
        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedTabs(excluding: "mac-b").count == 1)

        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.publishTabs([], from: "mac-a")

        b.merge(remoteContainer: aLater.exportContainer()!)
        #expect(b.syncedTabs(excluding: "mac-b").isEmpty, "关掉开关之后别的设备上还看得见")

        let dumped = String(data: aLater.exportContainer()!, encoding: .utf8)!
        #expect(!dumped.contains("intranet.corp"))
    }

    @Test("关掉一个 tab，别的设备上跟着消失")
    func closingATabRemovesIt() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        a.publishTabs([tab("s1", "https://a.example"), tab("s2", "https://b.example")], from: "mac-a")
        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)

        let aLater = device(shared, at: 300)
        aLater.merge(remoteContainer: a.exportContainer()!)
        aLater.publishTabs([tab("s2", "https://b.example")], from: "mac-a")
        b.merge(remoteContainer: aLater.exportContainer()!)

        #expect(b.syncedTabs(excluding: "mac-b").map(\.session) == ["s2"])
    }

    @Test("内容没变就不重写")
    func republishingIsFree() {
        let shared = FixedVaultKey()
        let vault = WebCredentialVault(url: scratch(), keySource: shared, clock: { 100 })
        vault.publishTabs([tab("s1", "https://a.example")], from: "mac-a")
        let first = vault.exportContainer()
        vault.publishTabs([tab("s1", "https://a.example")], from: "mac-a")
        #expect(vault.exportContainer() == first)
    }

    @Test("五种条目在同一个容器里互不干扰")
    func coexistsWithEverythingElse() {
        let shared = FixedVaultKey()
        let a = device(shared, at: 100)
        let profile = WebProfile(name: "公司")
        a.putProfile(profile)
        a.putRemote(SyncedRemote(name: "core", host: "build-host", texoHome: nil, auto: true))
        a.publishTasks([SyncedTask(
            machine: "mac-a", machineName: "M", session: "t1", task: "干活", cwd: "~/x"
        )], from: "mac-a")
        a.publishTabs([tab("s1", "https://a.example")], from: "mac-a")
        a.save(
            WebCredential(user: "me", password: "1"),
            for: WebCredentialKey(
                profile: nil, scheme: "https", host: "x.example", port: 443, realm: "r"
            )
        )

        let b = device(shared, at: 100)
        b.merge(remoteContainer: a.exportContainer()!)
        #expect(b.syncedProfiles() == [profile])
        #expect(b.syncedRemotes().count == 1)
        #expect(b.syncedTasks(excluding: "mac-b").count == 1)
        #expect(b.syncedTabs(excluding: "mac-b").count == 1)
        #expect(b.savedKeys().count == 1)
    }
}
