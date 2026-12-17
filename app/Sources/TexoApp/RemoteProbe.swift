import AppKit
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// cargo build && swift build --package-path app
/// TEXO_PROBE=remote app/.build/debug/Context
/// ```
///
///
///
enum RemoteProbe {
    private static let banner = "HELLO-FROM-THE-OTHER-MACHINE"
    private static let remoteName = "probe"

    @MainActor
    static func run(sharedLayout: Bool = false) -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        guard let tools = locateTools() else {
            print("✗ 找不到 texo / texo-broker，先 cargo build")
            return false
        }
        ProbeSupport.linkToolsNextToExecutable(
            from: URL(fileURLWithPath: tools.ctx).deletingLastPathComponent()
        )

        let local = ProbeSupport.claimProbeRoot()
        let remote = ProbeSupport.claimProbeRoot("r", setEnv: false)
        defer {
            ProbeSupport.releaseProbeRoot(local)
            ProbeSupport.releaseProbeRoot(remote)
        }
        let base = ProbeSupport.probeScratch("remote")
        try? FileManager.default.removeItem(at: base)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            at: remote.appendingPathComponent("bin"), withIntermediateDirectories: true
        )
        let toolDir = URL(fileURLWithPath: tools.ctx).deletingLastPathComponent()
        for name in ["texo", "texo-broker", "texo-session"] {
            try? FileManager.default.createSymbolicLink(
                at: remote.appendingPathComponent("bin/\(name)"),
                withDestinationURL: toolDir.appendingPathComponent(name)
            )
        }
        guard let ssh = writeFakeSSH(into: base) else {
            print("✗ 写不出假 ssh")
            return false
        }
        setenv("TEXO_SSH", ssh, 1)
        defer {
            unsetenv("TEXO_SSH")
            shutdownBrokers(tools: tools, local: local, remote: remote)
            try? FileManager.default.removeItem(at: base)
        }

        guard runTool(tools.ctx, args: ["new", "--", "/bin/sh", "-c",
                                       "printf '\(banner)\\n'; exec /bin/sh -i"],
                      home: remote) != nil
        else {
            print("✗ 在假远端上起不来会话")
            return false
        }

        //
        if sharedLayout { WorkspacesStore.save(Workspaces()) }
        let model = WorkspaceModel()
        if sharedLayout {
            return runSync(timeout: 30, {
                await sharedLayoutChecks(model, remoteHome: remote, check: check)
            }) ?? false
        }
        guard let attempt = runSync(timeout: 60, {
            await connectRemote(model, remoteHome: remote, check: check)
        }), let session = attempt else {
            return false
        }

        ok = terminalChecks(session: session, check: check) && ok

        let wrapUp = runSync(timeout: 60, {
            await teardownChecks(model, session: session, remoteHome: remote, check: check)
        })
        return ok && (wrapUp ?? false)
    }

    /// Session transport can arrive before the account layout. It must not publish a default
    /// workspace assignment that wins over the source Mac's original group membership.
    @MainActor
    private static func sharedLayoutChecks(
        _ model: WorkspaceModel, remoteHome: URL,
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) async -> Bool {
        let vault = WebCredentialVault.shared
        vault.putRemote(.init(name: remoteName, host: "fake-host", texoHome: remoteHome.path,
            auto: false, relayName: "mac-source", desktop: true))
        var layout = SidebarLayout()
        layout.folders = [.init(id: "synced-group", name: "原来的分组")]
        var source = Workspaces(list: [.init(id: "synced-workspace", name: "原来的工作区", layout: layout)])
        let identity = WorkspaceSyncIdentity(machine: "mac-source")
        let initial = WorkspaceSyncProjection(source, identity: identity)
        vault.publishWorkspaces(initial, previous: nil, writer: identity.machine)
        model.adoptSyncedWorkspaces()
        await model.start()
        _ = await model.addRemote(name: remoteName, host: "fake-host", texoHome: remoteHome.path, quiet: true)
        guard let session = model.sessions.first(where: { $0.origin?.name == remoteName }) else {
            check(false, "共享 Mac 会话已通过真实 broker 接入", "没收到会话")
            model.stop()
            return false
        }
        check(true, "共享 Mac 会话已通过真实 broker 接入", "")
        let deferred = model.workspaces.owner(of: session.id) == nil
        check(deferred, "会话先到时没有自动放进接收端默认 workspace", "\(model.workspaces.owner(of: session.id) ?? "nil")")
        let unchanged = vault.syncedWorkspaces() == initial
        check(unchanged, "等待源布局期间没有反向上传错误的 tab 归属", "共享字段被改了")
        _ = source.adopt(session.rawID, into: "synced-workspace")
        source.updateLayout(of: "synced-workspace") { $0.placement[session.rawID] = "synced-group" }
        vault.publishWorkspaces(WorkspaceSyncProjection(source, identity: identity), previous: initial, writer: identity.machine)
        model.adoptSyncedWorkspaces()
        let shown = model.currentSessions.contains { $0.id == session.id }
        let grouped = model.workspaces["synced-workspace"]?.layout.placement[session.id] == "synced-group"
        check(shown, "源布局到达后远端 tab 出现在正确 workspace", "没有显示 tab")
        check(grouped, "tab 保留源 Mac 的 group 归属", "group 不匹配")
        model.stop()
        return deferred && unchanged && shown && grouped
    }

    ///
    @MainActor
    static func adoptRun() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
        guard let tools = locateTools() else {
            print("✗ 找不到 texo / texo-broker，先 cargo build")
            return false
        }
        ProbeSupport.linkToolsNextToExecutable(
            from: URL(fileURLWithPath: tools.ctx).deletingLastPathComponent()
        )
        let local = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(local) }

        let model = WorkspaceModel()
        let done = runSync(timeout: 60, { () async -> Bool in
            await model.start()
            check(model.connectionError == nil, "本机 broker 连上了", model.connectionError ?? "")
            let vault = WebCredentialVault.shared
            let me = SSHTarget.sanitize(name: MachineIdentity.name())

            check(await model.addRemote(name: "box", host: "box.invalid", texoHome: nil),
                  "合规的名字 broker 收下了")
            vault.publishSelf(name: MachineIdentity.name(), texoBin: "/nowhere/texo")
            vault.putRemote(SyncedRemote(name: "box.lan", host: "box.invalid", texoHome: nil, auto: true))
            vault.putRemote(SyncedRemote(name: "other", host: "other.invalid", texoHome: nil, auto: true))
            vault.putRemote(SyncedRemote(name: "only.phone", host: "phone-only.invalid", texoHome: nil, auto: true))

            await model.adoptSyncedRemotes()
            await model.refreshRemotes()
            let names = Set(model.remotes.map(\.name))
            let synced = Set(vault.syncedRemotes().map(\.name))
            check(names.contains("other"), "新的那台收进本机了", "\(names.sorted())")
            check(!names.contains(me), "这台 Mac 自己发布的那条没收进本机（不 ssh 自己）", "\(names.sorted())")
            check(synced.contains(me), "那条仍留在同步里（手机靠它找这台 Mac）", "\(synced.sorted())")
            check(!synced.contains("box.lan"), "和 box 重复、本机收不下的那条从同步里删了", "\(synced.sorted())")
            check(synced.contains("only.phone"), "不重复的那条留着，本机收不下也不删", "\(synced.sorted())")
            check(model.connectionError == nil, "同步那条路失败不弹错", model.connectionError ?? "")

            await model.removeRemote("other")
            check(!model.remotes.contains { $0.name == "other" }, "连不上的远端仍可从本机移除")
            check(!vault.syncedRemotes().contains { $0.name == "other" }, "移除成功后同步删除记录")
            await model.adoptSyncedRemotes()
            check(!model.remotes.contains { $0.name == "other" }, "下一轮同步不会重新加入已移除的远端")
            await model.removeRemote("only.phone")
            check(model.connectionError?.hasPrefix("移除远端 only.phone 失败：") == true,
                  "本机没有这台远端时明确显示移除失败", model.connectionError ?? "")
            check(vault.syncedRemotes().contains { $0.name == "only.phone" }, "移除失败不删除其他设备的同步记录")

            let added = await model.addRemote(name: "build.host", host: "pt.invalid", texoHome: nil)
            check(!added, "不合规的名字 broker 不收")
            let message = model.connectionError ?? ""
            check(message.hasPrefix("加远端失败：") && !message.contains("failed("),
                  "弹的是人话，不是 failed(\"…\")", message)
            check(!Set(vault.syncedRemotes().map(\.name)).contains("build.host"),
                  "加失败的不写进同步")
            return true
        })
        return ok && (done ?? false)
    }

    ///
    @MainActor
    private static func runSync<T>(
        timeout: TimeInterval, _ work: @escaping @MainActor () async -> T
    ) -> T? {
        let box = Box<T>()
        Task { @MainActor in
            box.value = await work()
            box.done = true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !box.done, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        if !box.done { print("✗ 等了 \(Int(timeout)) 秒没跑完，多半卡在某一步的等待上") }
        return box.value
    }

    @MainActor
    private final class Box<T> {
        var done = false
        var value: T?
    }

    @MainActor
    private static func connectRemote(
        _ model: WorkspaceModel,
        remoteHome: URL,
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) async -> Session? {
        await model.start()
        check(model.connectionError == nil, "本机 broker 连上了", model.connectionError ?? "")

        await model.addRemote(
            name: remoteName,
            host: "fake-host",
            texoHome: remoteHome.path
        )
        guard let remote = model.remotes.first(where: { $0.name == remoteName }) else {
            check(false, "远端加进清单了", "清单是空的")
            return nil
        }
        check(remote.state.isUp, "隧道通了，远端 broker 应答了", "\(remote.state)")
        check(remote.home != nil, "问出了远端的家目录（新建会话要用它当 cwd）", "没问出来")
        check(
            model.remoteBuildMismatch[remoteName] == nil,
            "远端 core 和本机同版",
            model.remoteBuildMismatch[remoteName] ?? ""
        )

        guard let session = model.sessions.first(where: { $0.origin?.name == remoteName }) else {
            check(
                false, "远端的会话并进来了",
                "一共 \(model.sessions.count) 个，没有带戳的；连接报错：\(model.connectionError ?? "无")"
            )
            return nil
        }
        check(true, "远端的会话并进来了（\(session.id)）", "")
        check(
            session.id.hasPrefix("\(remoteName)/"),
            "客户端这边的键带机器前缀 —— 两台机器的短 id 撞上不该共用面板",
            session.id
        )
        check(
            session.rawID == String(session.id.dropFirst(remoteName.count + 1)),
            "但发给 broker 的还是它自己那个 id",
            session.rawID
        )
        guard case let .viaBroker(socket, target) = session.attachTarget else {
            check(false, "远端会话该走 broker 多路复用接上去", "\(String(describing: session.attachTarget))")
            return nil
        }
        check(
            socket.hasSuffix("r-\(remoteName).sock") && target == session.rawID,
            "接的是那台机器转发出来的 socket，报的是它自己的 id",
            "\(socket) / \(target)"
        )

        await cwdChecks(model, check: check)
        await pickerChecks(model, check: check)
        return session
    }

    ///
    @MainActor
    private static func cwdChecks(
        _ model: WorkspaceModel,
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) async {
        guard let remote = model.remotes.first(where: { $0.name == remoteName }) else { return }

        func createdCwd(in folder: String?) async -> String? {
            let previous = Set(model.sessions.map(\.id))
            await model.newSession(in: folder, program: .shell, on: remoteName)
            for _ in 0..<50 {
                if model.sessions.contains(where: { $0.origin?.name == remoteName && !previous.contains($0.id) }) { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return model.sessions
                .filter { $0.origin?.name == remoteName && !previous.contains($0.id) }
                .compactMap { session -> String? in
                    guard case let .terminal(_, cwd, _, _) = session.kind else { return nil }
                    return cwd
                }
                .last
        }

        let home = await createdCwd(in: nil)
        check(
            home == remote.home,
            "没绑目录时，远端会话起在那台机器的家目录",
            "起在了 \(home ?? "nil")，那台机器的家是 \(remote.home ?? "nil")"
        )

        //
        let project = ProbeSupport.probeScratch("remote-cwd").path
        try? FileManager.default.createDirectory(
            atPath: project, withIntermediateDirectories: true
        )
        let folder = model.layout.addFolder(name: "项目")
        model.layout.setCwd("/Users/nobody/not-on-that-machine", for: folder)
        model.layout.setCwd(project, for: folder, on: remoteName)
        let bound = await createdCwd(in: folder)
        check(
            bound == project,
            "绑了那台机器上的目录之后，会话起在那儿（不是本机那条）",
            "起在了 \(bound ?? "nil")，绑的是 \(project)"
        )

        let unbound = model.layout.addFolder(name: "只绑本机的项目")
        model.layout.setCwd("/Users/nobody/local-only", for: unbound)
        let beforeAsk = Set(model.sessions.map(\.id))
        await model.newSession(in: unbound, program: .shell, on: remoteName)
        ProbeSupport.settle(0.4)
        check(
            model.remoteCwdPick?.owner == .folder(unbound) && model.remoteCwdPick?.remote == remoteName
                && model.remoteCwdPick?.purpose == .beforeCreate
                && !model.sessions.contains { $0.origin?.name == remoteName && !beforeAsk.contains($0.id) },
            "项目在那台机器上没对应目录时，先弹那台机器的目录面板，不悄悄落到家目录",
            "pick=\(String(describing: model.remoteCwdPick?.owner))"
        )
        model.setRemoteCwd(project, for: .folder(unbound), on: remoteName)
        model.remoteCwdPick = nil
        var asked: String?
        for _ in 0..<100 {
            asked = model.sessions
                .filter { $0.origin?.name == remoteName && !beforeAsk.contains($0.id) }
                .compactMap { session -> String? in
                    guard case let .terminal(_, cwd, _, _) = session.kind else { return nil }
                    return cwd
                }.last
            if asked != nil { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        check(asked == project, "挑完目录接着把会话建在挑的目录里", "起在了 \(asked ?? "nil")")
        try? FileManager.default.removeItem(atPath: project)

        //
        let wsProject = ProbeSupport.probeScratch("remote-ws-cwd").path
        try? FileManager.default.createDirectory(
            atPath: wsProject, withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(atPath: wsProject) }
        let workspace = BindingOwner.workspace(model.workspaces.currentID)

        model.setCwd("/Users/nobody/not-on-that-machine", for: workspace)
        let leaked = await createdCwd(in: nil)
        check(
            leaked == remote.home,
            "工作区只绑了本机那格时，远端会话还是那台机器的家目录",
            "起在了 \(leaked ?? "nil")，那台机器的家是 \(remote.home ?? "nil")"
        )

        model.setCwd(wsProject, for: workspace, on: remoteName)
        let fromWorkspace = await createdCwd(in: nil)
        check(
            fromWorkspace == wsProject,
            "工作区绑了那台机器上的目录，从最外层新建的远端会话就起在那儿",
            "起在了 \(fromWorkspace ?? "nil")，绑的是 \(wsProject)"
        )
        model.setCwd(nil, for: workspace)
        model.setCwd(nil, for: workspace, on: remoteName)
    }

    ///
    ///
    @MainActor
    private static func pickerChecks(
        _ model: WorkspaceModel,
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) async {
        let base = ProbeSupport.probeScratch("remote-picker")
        let project = base.appendingPathComponent("proj")
        let nested = project.appendingPathComponent("src")
        let hidden = base.appendingPathComponent(".secrets")
        for dir in [nested, hidden] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? "x".write(to: base.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: base) }

        let folder = model.layout.addFolder(name: "挑目录")
        model.chooseRemoteCwd(for: folder, on: remoteName)
        _ = ProbeSupport.waitFor { model.remoteCwdPick != nil }
        guard let pick = model.remoteCwdPick else {
            check(false, "点「设置在远端上的目录」摆得出面板", "remoteCwdPick 还是 nil")
            return
        }
        check(pick.remote == remoteName && pick.owner == .folder(folder), "面板认得出是给谁挑的", pick.id)

        let browser = RemoteDirectoryBrowser(
            remote: pick.remote, client: pick.client, initial: base.path
        )
        await browser.start()
        check(browser.error == nil, "列得动那台机器上的目录", browser.error ?? "")
        check(
            browser.listing?.entries.contains { $0.name == "proj" } == true,
            "子目录列出来了", (browser.listing?.entries.map(\.name) ?? []).description
        )
        check(
            browser.listing?.entries.contains { $0.name == "a.txt" } == false,
            "文件不占位置", (browser.listing?.entries.map(\.name) ?? []).description
        )
        check(
            !browser.visible.contains { $0.hidden },
            "隐藏目录默认收着", browser.visible.map(\.name).description
        )
        browser.showHidden = true
        check(
            browser.visible.contains { $0.name == ".secrets" },
            "但打开开关就看得见 —— `.config` 底下有正经项目",
            browser.visible.map(\.name).description
        )

        check(browser.pick == base.path, "没选中时选的是当前目录", browser.pick ?? "nil")
        await browser.enter(DirEntry(name: "proj", path: project.path))
        check(browser.pick == project.path, "进去之后选的是进到的那个", browser.pick ?? "nil")
        check(
            browser.breadcrumbs.last?.path == project.path && browser.breadcrumbs.first?.path == "/",
            "面包屑从根一路排到当前", browser.breadcrumbs.map(\.name).description
        )
        browser.selected = nested.path
        check(browser.pick == nested.path, "选中一行之后选的是那一行", browser.pick ?? "nil")
        await browser.goUp()
        check(browser.listing?.path == base.path, "回得到上一级", browser.listing?.path ?? "nil")
        check(browser.selected == nil, "换目录之后清掉上一次的选中", browser.selected ?? "nil")

        let stale = RemoteDirectoryBrowser(
            remote: pick.remote, client: pick.client,
            initial: base.appendingPathComponent("gone").path
        )
        await stale.start()
        let remoteHome = model.remotes.first(where: { $0.name == remoteName })?.home
        check(
            stale.listing.map { Files.normalize($0.path) }
                == remoteHome.map { Files.normalize($0) },
            "绑着的目录没了就退回那台机器的家目录",
            "\(stale.listing?.path ?? "nil") vs \(remoteHome ?? "nil")"
        )
        check(stale.error != nil, "而且说清楚原来那条为什么没进去", "一声没吭")

        let view = RemoteDirectoryPicker(
            remote: pick.remote, client: pick.client, initial: base.path,
            ownerName: pick.ownerName
        ) { _ in }
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 620, height: 540),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let hosting = NSHostingView(rootView: view)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)
        check(
            hosting.fittingSize.width > 0 && hosting.fittingSize.height > 0,
            "目录面板摆得出来", "fittingSize=\(hosting.fittingSize)"
        )
        window.orderOut(nil)

        model.setRemoteCwd(project.path, for: .folder(folder), on: remoteName)
        model.remoteCwdPick = nil
        let previousIDs = Set(model.sessions.map(\.id))
        await model.newSession(in: folder, program: .shell, on: remoteName)
        for _ in 0..<50 {
            if model.sessions.contains(where: { $0.origin?.name == remoteName && !previousIDs.contains($0.id) }) { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let started = model.sessions
            .filter { $0.origin?.name == remoteName && !previousIDs.contains($0.id) }
            .compactMap { session -> String? in
                guard case let .terminal(_, cwd, _, _) = session.kind else { return nil }
                return cwd
            }
            .last
        check(started == project.path, "挑完的目录真的成了新会话的 cwd", started ?? "nil")

        model.setRemoteCwd(nil, for: .folder(folder), on: remoteName)
        check(
            model.layout.folder(folder)?.remoteCwds?[remoteName] == nil,
            "解除之后那一格是空的",
            model.layout.folder(folder)?.remoteCwds?.description ?? "nil"
        )
    }

    @MainActor
    private static func terminalChecks(
        session: Session,
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) -> Bool {
        let pane = TerminalPane(session: session)
        let window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000),
                                size: NSSize(width: 900, height: 600)),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = NSHostingView(rootView: TerminalPaneView(pane: pane))
        window.makeKeyAndOrderFront(nil)

        check(
            waitForText(pane, containing: banner),
            "远端那一屏画出来了（回执那一行摘干净了，Restore 没被吃掉）",
            pane.viewportText ?? "（面板是空的）"
        )
        check(pane.failure == nil, "接的过程里没有报错", pane.failure ?? "")

        let marker = "REMOTE-ROUNDTRIP-OK"
        pane.typeForProbe("echo \(marker)\n")
        check(
            waitForText(pane, containing: marker, timeout: 8),
            "敲进去的命令在那台机器上跑完，结果回到了面板上",
            pane.viewportText ?? ""
        )

        pane.detach()
        return true
    }

    @MainActor
    private static func teardownChecks(
        _ model: WorkspaceModel,
        session: Session,
        remoteHome: URL,
        check: (Bool, String, @autoclosure () -> String) -> Void
    ) async -> Bool {
        //
        killRemoteBroker(remoteHome)
        var recovered = false
        for _ in 0 ..< 300 {
            try? await Task.sleep(for: .milliseconds(100))
            if model.sessions.contains(where: { $0.id == session.id }),
               model.remotes.first(where: { $0.name == remoteName })?.state.isUp == true
            {
                recovered = true
                break
            }
        }
        check(recovered, "远端 broker 挂掉之后自己接了回来，会话没丢",
              "远端状态：\(model.remotes.first { $0.name == remoteName }.map { "\($0.state)" } ?? "没了")")

        await model.setRemoteConnected(false, name: remoteName)
        check(
            model.sessions.contains { $0.id == session.id && model.isRemoteOffline($0) },
            "断开之后保留远端 tab 并标为离线",
            "剩余 \(model.sessions.filter { $0.origin?.name == remoteName }.count) 个"
        )

        let restored = WorkspaceModel()
        check(restored.sessions.contains { $0.id == session.id && restored.isRemoteOffline($0) },
              "离线重开应用仍能恢复远端 tab", "")
        check(model.remoteLabel(forSession: session)?.contains("离线") == true,
              "侧栏远端标签显示离线状态", "")
        func interrupted(_ model: WorkspaceModel, _ session: Session) -> Bool? {
            model.rowSnapshot(Tree.Row(node: .session(session), depth: 0), in: model.activeWindow)
                .session?.interrupted
        }
        if let offline = model.sessions.first(where: { $0.id == session.id }) {
            check(interrupted(model, offline) == true, "断连后侧栏显示中断，不再沿用进行中转圈", "")
        }
        if let cached = restored.sessions.first(where: { $0.id == session.id }) {
            check(interrupted(restored, cached) == true, "离线重开后侧栏仍显示中断", "")
        }

        await model.setRemoteConnected(true, name: remoteName)
        let back = model.sessions.first { $0.origin?.name == remoteName }
        check(back?.id == session.id, "重连之后还是原来那个会话", "\(back?.id ?? "没回来")")
        if let back {
            check(interrupted(model, back) == false, "重连后侧栏撤掉中断状态", "")
        }

        await model.removeRemote(remoteName)
        check(model.remotes.isEmpty, "移除之后清单空了", "\(model.remotes.count)")
        check(!model.sessions.contains { $0.origin?.name == remoteName }, "明确移除设备后才清理它的 tab", "")
        check(!RemoteSessionDirectory.cachedMachines().contains(remoteName), "移除设备清理离线缓存", "")
        return true
    }


    private struct Tools {
        let ctx: String
        let broker: String
    }

    private static func locateTools() -> Tools? {
        var dirs: [String] = []
        if let dir = Bundle.main.executableURL?.deletingLastPathComponent() {
            dirs.append(dir.path)
        }
        let cwd = FileManager.default.currentDirectoryPath
        dirs.append("\(cwd)/target/debug")
        dirs.append("\(cwd)/../target/debug")
        return dirs
            .first {
                FileManager.default.isExecutableFile(atPath: "\($0)/texo")
                    && FileManager.default.isExecutableFile(atPath: "\($0)/texo-broker")
            }
            .map { Tools(ctx: "\($0)/texo", broker: "\($0)/texo-broker") }
    }

    ///
    private static func writeFakeSSH(into dir: URL) -> String? {
        let path = dir.appendingPathComponent("fake-ssh").path
        let script = """
        #!/usr/bin/env python3
        import os, socket, subprocess, sys, threading
        argv, forward, rest, i = sys.argv[1:], None, [], 0
        while i < len(argv):
            a = argv[i]
            if a == "-o": i += 2; continue
            if a == "-L": forward = argv[i + 1]; i += 2; continue
            if a in ("-N", "-T"): i += 1; continue
            rest.append(a); i += 1
        if forward:
            local, remote = forward.split(":", 1)
            try: os.unlink(local)
            except FileNotFoundError: pass
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(local); srv.listen(64)
            def pipe(a, b):
                try:
                    while True:
                        data = a.recv(65536)
                        if not data: break
                        b.sendall(data)
                except OSError: pass
                finally:
                    for s in (a, b):
                        try: s.shutdown(socket.SHUT_RDWR)
                        except OSError: pass
            while True:
                conn, _ = srv.accept()
                up = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                try: up.connect(remote)
                except OSError: conn.close(); continue
                threading.Thread(target=pipe, args=(conn, up), daemon=True).start()
                threading.Thread(target=pipe, args=(up, conn), daemon=True).start()
        sys.exit(subprocess.call(["/bin/sh", "-c", rest[-1]]))
        """
        guard (try? script.write(toFile: path, atomically: true, encoding: .utf8)) != nil else {
            return nil
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    @discardableResult
    private static func runTool(_ binary: String, args: [String], home: URL) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["TEXO_HOME"] = home.path
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func killRemoteBroker(_ home: URL) {
        guard let socket = try? UnixSocket(
            path: "\(home.path)/run/broker.sock", label: "ctx.probe.kill"
        ) else { return }
        try? socket.write(Data("{\"seq\":1,\"req\":\"shutdown\"}\n".utf8))
        Thread.sleep(forTimeInterval: 0.3)
        socket.close()
    }

    ///
    private static func shutdownBrokers(tools: Tools, local: URL, remote: URL) {
        for home in [local, remote] {
            let socket = "\(home.path)/run/broker.sock"
            guard let client = try? UnixSocket(path: socket, label: "ctx.probe.shutdown") else {
                continue
            }
            try? client.write(Data("{\"seq\":1,\"req\":\"shutdown\"}\n".utf8))
            Thread.sleep(forTimeInterval: 0.2)
            client.close()
        }
    }

    @MainActor
    private static func waitForText(
        _ pane: TerminalPane, containing needle: String, timeout: TimeInterval = 10
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pane.viewportText?.contains(needle) == true { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return false
    }
}
