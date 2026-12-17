import Foundation
import Testing

@testable import TexoCore

///
@Suite("远端机器的名字")
struct RemoteNameTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-remote-name-\(UUID().uuidString)")
            .appendingPathComponent("web-credentials.json")
    }

    private func device(_ shared: FixedVaultKey, at time: Double) -> WebCredentialVault {
        WebCredentialVault(url: scratch(), keySource: shared, clock: { time })
    }

    private func remote(_ name: String = "mac-000000000001", host: String = "build-host",
                        machineName: String? = nil, displayName: String? = nil) -> SyncedRemote {
        SyncedRemote(name: name, host: host, texoHome: nil, auto: true,
                     displayName: displayName, machineName: machineName)
    }


    @Test("用户起的名字 > 机器自称的电脑名 > 短名")
    func labelPriority() {
        let device = device(FixedVaultKey(), at: 100)
        device.putRemote(remote("mac-plain"))
        #expect(device.label(forRemote: "mac-plain") == "mac-plain")

        device.putRemote(remote("mac-named", machineName: "demo 的 MacBook Pro"))
        #expect(device.label(forRemote: "mac-named") == "demo 的 MacBook Pro")

        device.setRemoteDisplayName(name: "mac-named", displayName: "书房那台")
        #expect(device.label(forRemote: "mac-named") == "书房那台",
                "人起的名字该压过机器自称的电脑名")
    }

    @Test("名字两头空白不算名字，按没有处理")
    func blankIsNotAName() {
        let device = device(FixedVaultKey(), at: 100)
        device.putRemote(remote(machineName: "demo 的 MacBook Pro"))
        device.setRemoteDisplayName(name: "mac-000000000001", displayName: "   ")
        #expect(device.label(forRemote: "mac-000000000001") == "demo 的 MacBook Pro",
                "输入框里敲了几个空格就变成「这本书的电脑没名字」是说不通的")
        device.setRemoteDisplayName(name: "mac-000000000001", displayName: " 书房那台 ")
        #expect(device.label(forRemote: "mac-000000000001") == "书房那台")
    }

    @Test("撤掉名字就退回电脑名，再退回短名")
    func clearingFallsBack() {
        let device = device(FixedVaultKey(), at: 100)
        device.putRemote(remote("mac-named", machineName: "demo 的 MacBook Pro"))
        device.setRemoteDisplayName(name: "mac-named", displayName: "书房那台")
        device.setRemoteDisplayName(name: "mac-named", displayName: nil)
        #expect(device.label(forRemote: "mac-named") == "demo 的 MacBook Pro",
                "电脑名还在，撤掉人名就该退回它")

        device.putRemote(remote("mac-plain"))
        device.setRemoteDisplayName(name: "mac-plain", displayName: "书房那台")
        device.setRemoteDisplayName(name: "mac-plain", displayName: nil)
        #expect(device.label(forRemote: "mac-plain") == "mac-plain")
    }

    @Test("没名字可显示的机器不进名字表，视图自己退回短名")
    func labelTableOnlyHasNamedMachines() {
        let device = device(FixedVaultKey(), at: 100)
        device.putRemote(remote("mac-aaa", machineName: nil))
        device.putRemote(remote("mac-bbb", machineName: "书房的 Mac"))
        #expect(device.remoteLabels()["mac-bbb"] == "书房的 Mac")
        #expect(device.remoteLabels()["mac-aaa"] == nil)
        #expect(device.label(forRemote: "mac-aaa") == "mac-aaa")
    }

    @Test("目录的稳定机器占位与连接别名使用同一名称，改名和删除同步更新")
    func directoryMachineNames() {
        let device = device(FixedVaultKey(), at: 100)
        device.putRemote(SyncedRemote(name: "server-alias", host: "relay:core-stable", texoHome: nil,
            auto: true, relayName: "core-stable", machineName: "远端电脑"))
        let folder = SidebarLayout.Folder(id: "project", name: "项目", cwd: "/Users/local/work",
            remoteCwds: ["@core-stable": "/srv/work"])
        let connection = Remote(name: "server-alias", host: "relay:core-stable", socket: "/tmp/r-server.sock")
        let activeBefore = DirectoryBindingPresentation.activeRemotes(
            from: [connection],
            labels: device.readSnapshot.remoteLabels(for: [connection]),
            syncedRemotes: device.syncedRemotes()
        )
        let before = DirectoryBindingPresentation(bindings: folder.bound, remotes: activeBefore, home: "/Users/local")
        #expect(before.subtitle == "work · 远端电脑:work")
        #expect(before.tooltip == "本机  ~/work\n远端电脑  /srv/work")
        device.setRemoteDisplayName(name: "server-alias", displayName: "工作服务器")
        let activeAfter = DirectoryBindingPresentation.activeRemotes(
            from: [connection],
            labels: device.readSnapshot.remoteLabels(for: [connection]),
            syncedRemotes: device.syncedRemotes()
        )
        let after = DirectoryBindingPresentation(bindings: folder.bound, remotes: activeAfter, home: "/Users/local")
        #expect(after.subtitle == "work · 工作服务器:work")
        #expect(after.tooltip == "本机  ~/work\n工作服务器  /srv/work")
        #expect(before != after)
        #expect(device.remoteLabels()["server-alias"] == device.remoteLabels()["core-stable"])
        #expect(folder.remoteCwds == ["@core-stable": "/srv/work"])
        device.removeRemote(name: "server-alias")
        #expect(device.remoteLabels()["core-stable"] == nil)
        let afterRemoved = DirectoryBindingPresentation(bindings: folder.bound, remotes: [], home: "/Users/local")
        #expect(afterRemoved.subtitle == "work")
        #expect(afterRemoved.tooltip == "本机  ~/work")
        #expect(folder.remoteCwds == ["@core-stable": "/srv/work"])
    }

    @Test("同账号 relay 地址上的改名覆盖机器自报名称，并投影到 CLI")
    func renamedRelayLabels() throws {
        let url = scratch()
        let key = FixedVaultKey()
        let vault = WebCredentialVault(url: url, keySource: key, publishesRemoteLabels: true)
        let stable = "core-0000000001"
        let projection = url.deletingLastPathComponent().appendingPathComponent("remote-labels.json")
        func cliLabels() throws -> [String: String] {
            try JSONDecoder().decode([String: String].self, from: Data(contentsOf: projection))
        }

        vault.putRemote(remote(stable, machineName: "机器原名"))
        vault.putRemote(remote("workstation", host: "relay:" + stable))
        vault.setRemoteDisplayName(name: "workstation", displayName: " 办公室 ")
        #expect(vault.readSnapshot.remoteLabels[stable] == "办公室")
        let cliOnly = Remote(name: "lab", host: "relay:" + stable, socket: "/tmp/r-lab.sock")
        #expect(vault.readSnapshot.remoteLabels(for: [cliOnly])["lab"] == "办公室")
        #expect(try cliLabels()[stable] == "办公室")
        #expect(try FileManager.default.attributesOfItem(atPath: projection.path)[.posixPermissions] as? Int == 0o600)
        try FileManager.default.removeItem(at: projection)
        let reopened = WebCredentialVault(url: url, keySource: key, publishesRemoteLabels: true)
        #expect(try cliLabels() == reopened.readSnapshot.remoteLabels)
        reopened.setRemoteDisplayName(name: "workstation", displayName: nil)
        #expect(try cliLabels()[stable] == "机器原名")
        reopened.removeRemote(name: stable)
        #expect(try cliLabels()[stable] == nil)
    }

    @Test("从同一台机器的不同连接改名和清空，历史别名不会复活")
    func renameThroughEitherConnection() {
        let vault = device(FixedVaultKey(), at: 100)
        vault.putRemote(remote("stable", machineName: "原名", displayName: "首选旧名"))
        vault.putRemote(remote("alias", host: "relay:stable", displayName: "旧别名"))
        vault.putRemote(remote("other", host: "relay:other", displayName: "独立机器"))
        func labels() -> [String?] {
            ["stable", "alias", "other"].map { vault.readSnapshot.remoteLabels[$0] }
        }
        #expect(labels() == ["首选旧名", "首选旧名", "独立机器"])
        vault.setRemoteDisplayName(name: "stable", displayName: "A")
        #expect(labels() == ["A", "A", "独立机器"])
        vault.setRemoteDisplayName(name: "alias", displayName: " B ")
        #expect(labels() == ["B", "B", "独立机器"])
        vault.setRemoteDisplayName(name: "stable", displayName: "  ")
        #expect(labels() == ["原名", "原名", "独立机器"])
        #expect(vault.syncedRemotes().first { $0.name == "alias" }?.displayName == nil)
    }

    @Test("本地连接键和另一台机器同名时，只修改实际中继目标")
    func brokerAliasCollision() throws {
        let url = scratch()
        let vault = WebCredentialVault(url: url, keySource: FixedVaultKey(), publishesRemoteLabels: true)
        vault.putRemote(remote("device", host: "relay:other", displayName: "无关机器"))
        vault.putRemote(remote("a", host: "relay:device", displayName: "旧名"))
        vault.putRemote(remote("b", host: "relay:device", displayName: "另一个旧名"))
        let local = Remote(name: "lab", host: "relay:device", socket: "/tmp/r-lab.sock")
        vault.setRemoteDisplayName(name: local.name, displayName: "新名", connection: local)
        let labels = vault.readSnapshot.remoteLabels(for: [local])
        #expect(labels["lab"] == "新名")
        #expect(labels["device"] == "无关机器")
        let path = url.deletingLastPathComponent().appendingPathComponent("remote-labels.json")
        let exported = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: path))
        #expect(exported["relay:device"] == "新名")
        #expect(exported["device"] == "无关机器")
        #expect(vault.syncedRemotes().first { $0.name == "a" }?.displayName == "新名")
        #expect(vault.syncedRemotes().first { $0.name == "b" }?.displayName == nil)
    }

    @Test("旧 SSH 连接的 relayName 与另一条连接键相同时不串名")
    func legacySSHNameCollision() throws {
        let url = scratch()
        let vault = WebCredentialVault(url: url, keySource: FixedVaultKey(), publishesRemoteLabels: true)
        vault.putRemote(SyncedRemote(name: "core", host: "h1", texoHome: nil,
            auto: true, relayName: "work", displayName: "核心机"))
        vault.putRemote(remote("work", host: "h2", displayName: "工作机"))
        #expect(vault.readSnapshot.remoteLabels["core"] == "核心机")
        #expect(vault.readSnapshot.remoteLabels["work"] == "工作机")
        let connection = Remote(name: "core", host: "relay:work", socket: "/tmp/r-core.sock")
        #expect(vault.readSnapshot.remoteLabels(for: [connection])["core"] == "核心机")
        #expect(vault.readSnapshot.remoteLabels["relay:work"] == "工作机")
        let path = url.deletingLastPathComponent().appendingPathComponent("remote-labels.json")
        let exported = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: path))
        #expect(exported["core@relay:work"] == "核心机")
        #expect(exported["relay:work"] == "工作机")
        vault.setRemoteDisplayName(name: "core", displayName: "新核心机", connection: connection)
        #expect(vault.readSnapshot.remoteLabels["core"] == "新核心机")
        #expect(vault.readSnapshot.remoteLabels["work"] == "工作机")
        vault.setRemoteDisplayName(name: "work", displayName: nil)
        #expect(vault.readSnapshot.remoteLabels["core"] == "新核心机")
        #expect(vault.readSnapshot.remoteLabels["work"] == nil)
    }

    @Test("目录名解析兼容别名和占位，不在列表中的机器不显示且远端路径不缩写")
    func directoryNameFallbacks() {
        let folder = SidebarLayout.Folder(id: "f", name: "项目", remoteCwds: [
            "BUILD-HOST-ALT": "/Users/local/work", "remote:build-host-alt": "/srv/project", "@@unknown": "/unknown/project"])
        let active = DirectoryBindingPresentation.activeRemotes(
            from: [Remote(name: "build-host-alt", host: "build-host", socket: "/tmp/r-build-host-alt.sock")],
            labels: ["build-host-alt": "工作机"]
        )
        let value = DirectoryBindingPresentation(bindings: folder.bound, remotes: active, home: "/Users/local")
        #expect(value.subtitle == "工作机:work · 工作机:project")
        #expect(value.tooltip == "工作机  /Users/local/work\n工作机  /srv/project")
        #expect(!value.subtitle.contains("unknown"))
        #expect(!value.tooltip.contains("/unknown/project"))
        #expect(DirectoryBindingPresentation().subtitle.isEmpty)
        #expect(DirectoryBindingPresentation().tooltip.isEmpty)
    }

    @Test("旧版完整机器 id 记的目录按远程机器列表找名字，不在列表中的不显示")
    func legacyMachineIDDirectoryLabels() {
        let folder = SidebarLayout.Folder(id: "f", name: "NEXT", remoteCwds: [
            "@00000000-0001-4cf0-85eb-26aa0bb7ecdd": "/Users/demo/projects/demo/workstation",
            "@a1b2c3d4-0000-4000-8000-000000000000": "/srv/other"])
        let active = DirectoryBindingPresentation.activeRemotes(
            from: [Remote(name: "demo-agent", host: "relay:mac-000000000001", socket: "/tmp/r-demo.sock")],
            labels: ["relay:mac-000000000001": "demo-agent"]
        )
        let value = DirectoryBindingPresentation(bindings: folder.bound, remotes: active, home: "/Users/local")
        #expect(value.subtitle == "demo-agent:workstation")
        #expect(value.tooltip == "demo-agent  /Users/demo/projects/demo/workstation")
        #expect(!value.subtitle.contains("00000000-0001"))
        #expect(!value.subtitle.contains("a1b2c3d4"))
    }

    @Test("不在远程机器列表中的目录绑定即使有残留标签也不显示")
    func directoryOmitsUnlistedRemotesEvenWithStaleLabels() {
        let localAndRemoved = SidebarLayout.Folder(id: "f1", name: "项目", cwd: "/Users/local/app", remoteCwds: [
            "@mac-07a8c8133595": "/Users/gone/app",
            "core": "/srv/app",
        ])
        let active = DirectoryBindingPresentation.activeRemotes(
            from: [],
            labels: ["mac-07a8c8133595": "旧电脑", "core": "旧核心"]
        )
        let withLocal = DirectoryBindingPresentation(bindings: localAndRemoved.bound, remotes: active, home: "/Users/local")
        #expect(withLocal.subtitle == "app")
        #expect(withLocal.tooltip == "本机  ~/app")

        let onlyRemoved = SidebarLayout.Folder(id: "f2", name: "远端项目", remoteCwds: [
            "@mac-07a8c8133595": "/Users/gone/app"
        ])
        let empty = DirectoryBindingPresentation(bindings: onlyRemoved.bound, remotes: active, home: "/Users/local")
        #expect(empty.subtitle.isEmpty)
        #expect(empty.tooltip.isEmpty)
    }

    @Test("无账号电脑名时 relay 远端显示连接名而非原始中继 ID")
    func directoryRelayRemoteWithoutVaultLabelUsesConnectionName() {
        let folder = SidebarLayout.Folder(id: "f", name: "项目", remoteCwds: [
            "@core-0000000001": "/srv/work"
        ])
        let active = DirectoryBindingPresentation.activeRemotes(
            from: [Remote(name: "build-host-alt", host: "relay:core-0000000001", socket: "/tmp/r-build-host-alt.sock")],
            labels: [:]
        )
        let value = DirectoryBindingPresentation(bindings: folder.bound, remotes: active, home: "/Users/local")
        #expect(value.subtitle == "build-host-alt:work")
        #expect(value.tooltip == "build-host-alt  /srv/work")
        #expect(!value.subtitle.contains("core-0000000001"))
    }

    @Test("SSH 远端通过在线机器 ID 或同步中继名匹配并显示机器名")
    func directorySSHRemoteMatchesMachineIDAndSyncedRelay() {
        let uuid = "00000000-0001-4cf0-85eb-26aa0bb7ecdd"
        let onlineSSH = Remote(name: "lab-ssh", host: "10.0.0.5",
            state: .up(build: nil, home: "/home/u", machine: uuid), socket: "/tmp/r-lab.sock")
        let offlineSSH = Remote(name: "office-ssh", host: "10.0.0.8", state: .down, socket: "/tmp/r-office.sock")
        let synced = [
            SyncedRemote(name: "office-ssh", host: "10.0.0.8", texoHome: nil, auto: true,
                relayName: "mac-000000000002", machineName: "办公室 Mac")
        ]
        let labels = ["lab-ssh": "实验室", "office-ssh": "办公室 Mac"]
        let active = DirectoryBindingPresentation.activeRemotes(
            from: [onlineSSH, offlineSSH], labels: labels, syncedRemotes: synced
        )
        let onlineFolder = SidebarLayout.Folder(id: "f1", name: "在线", remoteCwds: [
            "@\(uuid)": "/srv/lab",
            "@mac-000000000001": "/srv/mac",
        ])
        let onlineValue = DirectoryBindingPresentation(bindings: onlineFolder.bound, remotes: active, home: "/Users/local")
        #expect(onlineValue.subtitle == "实验室:lab · 实验室:mac")
        #expect(onlineValue.tooltip == "实验室  /srv/lab\n实验室  /srv/mac")

        let offlineFolder = SidebarLayout.Folder(id: "f2", name: "离线", remoteCwds: [
            "@mac-000000000002": "/Users/o/work"
        ])
        let offlineValue = DirectoryBindingPresentation(bindings: offlineFolder.bound, remotes: active, home: "/Users/local")
        #expect(offlineValue.subtitle == "办公室 Mac:work")
        #expect(offlineValue.tooltip == "办公室 Mac  /Users/o/work")
    }

    @Test("isSelf 本机条目不作为远端目录重复显示")
    func directoryExcludesSelfRemote() {
        let folder = SidebarLayout.Folder(id: "f", name: "项目", cwd: "/Users/me/work", remoteCwds: [
            "@mac-000000000001": "/Users/me/work"
        ])
        let selfRemote = Remote(name: "mac-self", host: "relay:mac-000000000001",
            socket: "/tmp/r-self.sock", isSelf: true)
        let active = DirectoryBindingPresentation.activeRemotes(
            from: [selfRemote],
            labels: ["mac-self": "我的 Mac", "relay:mac-000000000001": "我的 Mac"]
        )
        #expect(active.isEmpty)
        let value = DirectoryBindingPresentation(bindings: folder.bound, remotes: active, home: "/Users/me")
        #expect(value.subtitle == "work")
        #expect(value.tooltip == "本机  ~/work")
    }

    @Test("同一远端的别名和占位指向同一路径时去重")
    func directoryDeduplicatesAliasAndPlaceholderForSamePath() {
        let folder = SidebarLayout.Folder(id: "f", name: "项目", remoteCwds: [
            "build-host-alt": "/srv/work",
            "@core-0000000001": "/srv/work",
        ])
        let active = DirectoryBindingPresentation.activeRemotes(
            from: [Remote(name: "build-host-alt", host: "relay:core-0000000001", socket: "/tmp/r-build-host-alt.sock")],
            labels: ["build-host-alt": "工作机"]
        )
        let value = DirectoryBindingPresentation(bindings: folder.bound, remotes: active, home: "/Users/local")
        #expect(value.subtitle == "工作机:work")
        #expect(value.tooltip == "工作机  /srv/work")
    }

    @Test("连接键与另一台机器中继目标同名时，占位符按中继目标取名")
    func directoryPlaceholderPrefersRelayTargetOverAliasCollision() {
        let deviceRemote = Remote(name: "device", host: "relay:other", socket: "/tmp/r-device.sock")
        let labRemote = Remote(name: "lab", host: "relay:device", socket: "/tmp/r-lab.sock")
        let active = DirectoryBindingPresentation.activeRemotes(
            from: [deviceRemote, labRemote],
            labels: [
                "device": "无关机器",
                "relay:other": "无关机器",
                "lab": "新名",
                "relay:device": "新名",
            ]
        )
        let folder = SidebarLayout.Folder(id: "f", name: "项目", remoteCwds: [
            "device": "/srv/one",
            "@device": "/srv/two",
        ])
        let value = DirectoryBindingPresentation(bindings: folder.bound, remotes: active, home: "/Users/local")
        #expect(value.subtitle == "新名:two · 无关机器:one")
        #expect(value.tooltip == "新名  /srv/two\n无关机器  /srv/one")
    }

    @Test("删掉的机器不留名字")
    func tombstonesHaveNoLabel() {
        let device = device(FixedVaultKey(), at: 100)
        device.putRemote(remote(machineName: "书房的 Mac"))
        device.setRemoteDisplayName(name: "mac-000000000001", displayName: "书房那台")
        device.removeRemote(name: "mac-000000000001")
        #expect(device.label(forRemote: "mac-000000000001") == nil)
        #expect(device.remoteLabels()["mac-000000000001"] == nil)
    }


    @Test("刷新连接信息保留名字，同时跟进电脑名")
    func refreshingConnectionKeepsNameAndFollowsMachineName() throws {
        let device = device(FixedVaultKey(), at: 100)
        device.putRemote(remote(machineName: "demo 的 MacBook Pro"))
        device.setRemoteDisplayName(name: "mac-000000000001", displayName: "书房那台")

        device.putRemote(SyncedRemote(name: "mac-000000000001", host: "192.0.2.9", texoHome: nil,
                                      auto: true, sshHost: "192.0.2.9", sshUser: "demo", sshPort: 22,
                                      machineName: "demo 的 MacBook Pro"))
        let record = try #require(device.syncedRemotes().first)
        #expect(record.displayName == "书房那台")
        #expect(record.machineName == "demo 的 MacBook Pro")

        device.putRemote(remote("mac-aaa", machineName: "旧电脑名"))
        device.putRemote(remote("mac-aaa", machineName: "新电脑名"))
        #expect(device.label(forRemote: "mac-aaa") == "新电脑名")
    }

    @Test("另一端只是重发一份一样的连接信息，名字不会被顶掉")
    func identicalRefreshDoesNotBumpTheRecord() {
        let shared = FixedVaultKey()
        let mine = device(shared, at: 200)
        let other = device(shared, at: 100)

        mine.putRemote(remote(machineName: "demo 的 MacBook Pro"))
        mine.setRemoteDisplayName(name: "mac-000000000001", displayName: "书房那台")

        other.putRemote(remote(machineName: "demo 的 MacBook Pro"))
        #expect(!mine.merge(remoteContainer: other.exportContainer()!),
                "对面那份一个新版本都没有")
        #expect(mine.label(forRemote: "mac-000000000001") == "书房那台")
    }


    @Test("一台设备起的名字，另一台同步后跟着显示")
    func nameTravelsWithTheAccount() throws {
        let shared = FixedVaultKey()
        let mac = device(shared, at: 100)
        let phone = device(shared, at: 100)

        mac.putRemote(remote(machineName: "demo 的 MacBook Pro"))
        mac.setRemoteDisplayName(name: "mac-000000000001", displayName: "书房那台")

        #expect(phone.merge(remoteContainer: mac.exportContainer()!))
        let record = try #require(phone.syncedRemotes().first)
        #expect(record.displayName == "书房那台")
        #expect(phone.remoteLabels()["mac-000000000001"] == "书房那台")
    }

    @Test("手机把名字撤掉，Mac 同步后也退回电脑名")
    func clearingTravelsWithTheAccount() {
        let shared = FixedVaultKey()
        let mac = device(shared, at: 100)
        let phone = device(shared, at: 200)

        mac.putRemote(remote(machineName: "demo 的 MacBook Pro"))
        mac.setRemoteDisplayName(name: "mac-000000000001", displayName: "书房那台")
        #expect(phone.merge(remoteContainer: mac.exportContainer()!))
        #expect(phone.label(forRemote: "mac-000000000001") == "书房那台")

        phone.setRemoteDisplayName(name: "mac-000000000001", displayName: nil)
        #expect(mac.merge(remoteContainer: phone.exportContainer()!))
        #expect(mac.label(forRemote: "mac-000000000001") == "demo 的 MacBook Pro")
    }

    @Test("名字按机器自己那条记录同步，短名大小写不敏感")
    func nameIsCaseInsensitive() {
        let device = device(FixedVaultKey(), at: 100)
        device.putRemote(remote("Mac-ABC", machineName: "书房的 Mac"))
        device.setRemoteDisplayName(name: "mac-abc", displayName: "书房那台")
        #expect(device.label(forRemote: "MAC-ABC") == "书房那台")
        #expect(device.remoteLabels()["mac-abc"] == "书房那台")
    }
}
