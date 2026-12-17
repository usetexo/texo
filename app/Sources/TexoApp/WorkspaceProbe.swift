import AppKit
import Combine
import TexoCore
import Foundation
import SwiftUI

///
/// ```sh
/// TEXO_PROBE=workspace app/.build/debug/Context
/// ```
///
///
enum WorkspaceProbe {
    @MainActor
    private static let size = NSSize(width: 250, height: 600)

    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }

        var model: WorkspaceModel! = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        let company = "probe-company"
        model.workspaces = Workspaces(list: [Workspace(id: company, name: "公司")])
        model.layout.addFolder(name: "demo", id: "f-company")

        let personal = model.workspaces.add(name: "个人")
        model.switchTo(workspace: personal)
        model.layout.addFolder(name: "博客", id: "f-personal")
        model.layout.addFolder(name: "读书", id: "f-personal-2")


        check(
            folders(model) == ["f-personal", "f-personal-2"],
            "切过去只看得见这个工作区的分组",
            "看见的是 \(folders(model))"
        )
        model.switchTo(workspace: company)
        check(
            folders(model) == ["f-company"],
            "切回来看见的是原来那棵树",
            "看见的是 \(folders(model))"
        )


        //
        model.switchTo(workspace: company)
        guard let companySession = newSession(model, id: "co0001", titled: "公司那条") else {
            check(false, "造得出公司那条会话")
            return false
        }
        model.switchTo(workspace: personal)
        guard let personalSession = newSession(model, id: "pe0001", titled: "个人那条") else {
            check(false, "造得出个人那条会话")
            return false
        }

        model.switchTo(workspace: company)
        model.filter.text = "公司"
        check(sessionTitles(model) == ["公司那条"], "关键词裁的是这摊里的会话", "\(sessionTitles(model))")
        model.switchTo(workspace: personal)
        check(
            model.filter.text.isEmpty, "切过去不带着上一摊的关键词",
            "那边还挂着「\(model.filter.text)」"
        )
        check(
            sessionTitles(model) == ["个人那条"], "那边的列表没被上一摊的关键词裁空",
            "看见的是 \(sessionTitles(model))"
        )
        model.filter.onlyAttention = true
        check(sessionTitles(model).isEmpty, "「只看在等我的」在这摊里生效", "\(sessionTitles(model))")
        model.switchTo(workspace: company)
        check(
            model.filter.text == "公司" && !model.filter.onlyAttention,
            "切回来，原来那份条件原样还在，也没混进那边开的那条",
            "读回来是 text=「\(model.filter.text)」onlyAttention=\(model.filter.onlyAttention)"
        )
        check(sessionTitles(model) == ["公司那条"], "列表照原来那份条件画", "\(sessionTitles(model))")

        model.filter = SessionFilter()
        model.removeForProbe(companySession)
        model.switchTo(workspace: personal)
        model.filter = SessionFilter()
        model.removeForProbe(personalSession)


        //
        model.layout.addFolder(name: "zzz", id: "f-sort-z")
        model.layout.addFolder(name: "aaa", id: "f-sort-a")
        let sortPair = ["f-sort-z", "f-sort-a"]
        check(
            folderOrder(model, among: sortPair) == ["f-sort-z", "f-sort-a"],
            "手动顺序下按加进来的先后画", "\(folderOrder(model, among: sortPair))"
        )
        model.sort = .name
        check(
            folderOrder(model, among: sortPair) == ["f-sort-a", "f-sort-z"],
            "在这摊里改成按名字排，顺序跟着翻过来", "\(folderOrder(model, among: sortPair))"
        )
        model.switchTo(workspace: company)
        check(model.sort == .manual, "切过去还是手动顺序 —— 排序没跟着过来", "那边成了 \(model.sort.label)")
        model.sort = .recent
        model.switchTo(workspace: personal)
        check(model.sort == .name, "切回来还是这一摊自己那档", "读回来是 \(model.sort.label)")
        model.switchTo(workspace: company)
        check(model.sort == .recent, "那一摊也还是它自己那档", "读回来是 \(model.sort.label)")


        //
        model.switchTo(workspace: company)
        model.filter.text = "公司"
        model.filter.onlyAgents = true
        model.filter.onlyPriority = .high
        model.sort = .recent
        model.switchTo(workspace: personal)
        model.sort = .name
        check(ProbeSupport.flushWorkspaceWrites(model), "模拟退出时异步布局和筛选保存全部完成")
        guard ProbeSupport.retireWorkspaceWriter(&model, at: home) else { return false }
        do {
            let reopened = WorkspaceModel()
            guard reopened.layoutReliabilityOwnsReplica else { print("✗ workspace reopen lost ownership"); return false }
            reopened.ignoreSyncedWorkspaceLayoutForProbe = true
            model = reopened
            check(
                reopened.workspaces.currentID == personal,
                "重开回到上次那一摊", "回到的是 \(reopened.workspaces.currentID)"
            )
            check(reopened.sort == .name, "这一摊的排序还在", "读回来是 \(reopened.sort.label)")
            reopened.switchTo(workspace: company)
            check(
                reopened.filter.text == "公司" && reopened.filter.onlyAgents
                    && reopened.filter.onlyPriority == .high,
                "那一摊的过滤条件三格都在",
                "读回来是 text=「\(reopened.filter.text)」"
                    + "onlyAgents=\(reopened.filter.onlyAgents) "
                    + "onlyPriority=\(String(describing: reopened.filter.onlyPriority))"
            )
            check(
                reopened.sort == .recent, "那一摊的排序也各是各的",
                "读回来是 \(reopened.sort.label)"
            )
            check(ProbeSupport.flushWorkspaceWrites(reopened), "重开实例关闭前完成保存")
        }

        let scratch = model.workspaces.add(name: "临时")
        model.switchTo(workspace: scratch)
        model.filter.onlyAttention = true
        check(ProbeSupport.flushWorkspaceWrites(model), "新工作区筛选已完成异步保存")
        check(
            SidebarViewStateStore.load().filters[scratch] != nil,
            "先确认它那份条件真的落到盘上了 —— 不然下面那条恒真"
        )
        model.switchTo(workspace: personal)
        model.removeWorkspace(scratch)
        check(ProbeSupport.flushWorkspaceWrites(model), "删除工作区的筛选清理已完成保存")
        check(
            SidebarViewStateStore.load().filters[scratch] == nil,
            "删掉工作区，它那份条件跟着一起走"
        )

        model.switchTo(workspace: company)
        model.filter = SessionFilter()
        model.switchTo(workspace: personal)
        model.filter = SessionFilter()
        model.switchTo(workspace: company)

        model.sort = .manual
        model.switchTo(workspace: personal)
        model.sort = .manual
        model.removeFolder("f-sort-z")
        model.removeFolder("f-sort-a")
        model.switchTo(workspace: company)

        // Release the window and its model before the next writer opens.
        ok = autoreleasepool { render(model, personal: personal) } && ok
        return verifyMoves(&model, home: home, company: company, personal: personal) && ok
    }

    @MainActor
    private static func render(_ model: WorkspaceModel, personal: String) -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let hosting = NSHostingView(rootView: SidebarView(model: model))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        settle(hosting)

        guard let atCompany = Bitmap(view: hosting) else {
            print("✗ 侧栏画不出来")
            return false
        }

        model.switchTo(workspace: personal)
        settle(hosting)
        guard let atPersonal = Bitmap(view: hosting) else {
            print("✗ 切过去之后侧栏画不出来")
            return false
        }
        check(
            differs(atCompany, atPersonal),
            "切工作区之后侧边栏真的重画了",
            "两张位图一模一样 —— 数据换了，界面没跟上"
        )

        model.workspaces.rename(personal, to: "私人项目")
        settle(hosting)
        guard let renamed = Bitmap(view: hosting) else {
            print("✗ 改完名侧栏画不出来")
            return false
        }
        check(differs(atPersonal, renamed), "改完名字切换器上当场就变", "位图没变")

        let footer = Int(50 * renamed.scale)
        check(
            differs(atPersonal, renamed, rows: (renamed.height - footer)..<renamed.height),
            "工作区那一栏在侧边栏最底下",
            "最下面那一条一个像素都没变"
        )
        check(
            !differs(atPersonal, renamed, rows: 0..<(renamed.height - footer)),
            "而且改名字只动它自己那一条，上面的列表纹丝不动",
            "上面也跟着变了 —— 是不是还有一处在画工作区名字？"
        )

        check(scrollGapSurvives(), "滚动列表时固定顶栏和顶部留白保持不变")

        if let png = renamed.rep.representation(using: .png, properties: [:]) {
            let path = "/tmp/texo-workspace.png"
            try? png.write(to: URL(fileURLWithPath: path))
            print("  （这一屏画在 \(path)）")
        }

        window.orderOut(nil)
        window.contentView = nil
        return ok
    }

    @MainActor
    private static func verifyMoves(_ writer: inout WorkspaceModel?, home: URL, company: String, personal: String) -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
        var model: WorkspaceModel! = writer
        writer = nil


        model.move(folder: "f-personal", toWorkspace: company)
        check(
            folders(model) == ["f-personal-2"],
            "搬走的那个不在这个工作区里了，没搬的还在",
            "还剩 \(folders(model))"
        )
        model.switchTo(workspace: company)
        check(
            folders(model) == ["f-company", "f-personal"],
            "搬到那个工作区里去了，原来的也还在",
            "那边是 \(folders(model))"
        )
        model.switchTo(workspace: personal)


        check(ProbeSupport.flushWorkspaceWrites(model), "移动后的工作区在重开前保存完成")
        guard ProbeSupport.retireWorkspaceWriter(&model, at: home) else { return false }
        let reopened = WorkspaceModel()
        guard reopened.layoutReliabilityOwnsReplica else { print("✗ workspace reopen lost ownership"); return false }
        reopened.ignoreSyncedWorkspaceLayoutForProbe = true
        check(
            reopened.workspaces.list.count == 2,
            "重开之后两个工作区都还在",
            "只剩 \(reopened.workspaces.list.map(\.name))"
        )
        check(
            reopened.workspaces.currentID == personal,
            "重开之后停在关掉时那个工作区上",
            "停在 \(reopened.workspaces.current.name)"
        )
        check(
            folders(reopened) == ["f-personal-2"]
                && reopened.workspaces[company]?.layout.folders.map(\.id).sorted()
                == ["f-company", "f-personal"],
            "搬过去的目录重开之后还在那边",
            "当前 \(folders(reopened))｜那边 "
                + "\(reopened.workspaces[company]?.layout.folders.map(\.id).sorted() ?? [])"
        )


        let token = "P0FILE00-0000-4000-8000-000000000003"
        reopened.bindWebProfile(token, toWorkspace: reopened.workspaces.currentID)
        check(
            reopened.workspaces.current.resolvedWebProfile(of: "f-personal-2") == token,
            "工作区绑了身份，底下没另外表态的分组就跟着它",
            "算出来是 \(reopened.workspaces.current.resolvedWebProfile(of: "f-personal-2") ?? "nil")"
        )
        check(
            reopened.workspaces[company]?.webProfile == nil,
            "绑的是这一个工作区，不是所有工作区",
            "那边成了 \(reopened.workspaces[company]?.webProfile ?? "nil")"
        )

        check(ProbeSupport.flushWorkspaceWrites(reopened), "浏览身份在重开前保存完成")
        let reloaded = WorkspaceModel()
        reloaded.ignoreSyncedWorkspaceLayoutForProbe = true
        check(
            reloaded.workspaces.current.webProfile == token,
            "重开之后，工作区绑的身份还在",
            "读回来是 \(reloaded.workspaces.current.webProfile ?? "nil")"
        )


        check(cwdMenuSaysWhereItIsBound(), "工作区菜单上那条工作区默认目录：写着绑到哪、点得动、解得开")


        check(menuMoveStaysVisible(), "从菜单移到分组：真落进去了，而且当场看得见")


        reopened.removeWorkspace(company)
        reopened.removeWorkspace(reopened.workspaces.currentID)
        check(
            reopened.workspaces.list.count == 1,
            "删到最后一个就删不动了",
            "还剩 \(reopened.workspaces.list.count) 个"
        )
        check(
            reopened.layout.folder("f-company") == nil,
            "删掉的工作区，它那棵树跟着没，不会并进隔壁",
            "隔壁那棵树是 \(folders(reopened))"
        )

        // The legacy /layout/op client now reaches the same durable Core writer.
        reopened.startWorkspaceCommandServer()
        let ipcID=reopened.workspaces.currentID,ipcName=reopened.workspaces.current.name
        let process=Process(),output=Pipe()
        process.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
        process.arguments=["-c", """
        import socket,json,sys
        for name in ['Core IPC',sys.argv[3]]:
            s=socket.socket(socket.AF_UNIX);s.connect(sys.argv[1])
            s.sendall((json.dumps({'op':'rename_workspace','workspace':sys.argv[2],'name':name})+'\\n').encode())
            result=json.loads(s.makefile().readline())
            assert 'error' not in result,result
            assert next(w for w in result['value']['list'] if w['id']==sys.argv[2])['name']==name
            s.close()
        print('durable')
        """,home.appendingPathComponent("run/layout.sock").path,ipcID,ipcName]
        process.standardOutput=output;process.standardError=output
        do {
            try process.run()
            check(ProbeSupport.waitFor(timeout:15){!process.isRunning} && process.terminationStatus==0,
                  "CLI 兼容命令通过同一本机 Core 宿主完成可靠保存")
            check(WorkspacesStore.loadMigrating()[ipcID]?.name==ipcName,"Core 命令响应后业务缓存与模型一致")
        } catch {check(false,"Core 命令 socket 探针可运行","\(error)")}


        reopened.stop()
        ok = chips(shot: false) && ok

        return ok
    }

    ///
    ///
    ///
    @MainActor
    private static func chips(shot: Bool) -> Bool {
        let home = ProbeSupport.claimProbeRoot("workspace-chips")
        defer { ProbeSupport.releaseProbeRoot(home) }
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }

        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [
            Workspace(id: "chip-a", name: "demo"),
            Workspace(id: "chip-b", name: "proton"),
            Workspace(id: "chip-c", name: "demo-community"),
        ])
        // Give the fixture an explicit owner; discovery never follows the active window.
        func feed(_ workspace: String, _ list: [Session]) {
            model.switchTo(workspace: workspace)
            model.ingestForProbe(list.map { original in
                var session = original
                session.creation = SessionCreationIntent(workspace: workspace)
                return session
            })
        }
        func session(_ id: String, state: String = "idle", why: String? = nil) -> Session? {
            ProbeSupport.fakeSession(
                id: id, socket: "/tmp/probe-\(id).sock", pid: 1, kind: .claude,
                title: "第 \(id) 条", state: state, why: why
            )
        }
        let a = (0..<4).compactMap { session("a\($0)") }
        let b = (0..<2).compactMap { session("b\($0)") }
        let waiting = session("bw", state: "waiting", why: "Claude needs your permission to use Bash")
        guard a.count == 4, b.count == 2, let waiting else {
            check(false, "造得出假会话")
            return false
        }
        feed("chip-b", b + [waiting])
        feed("chip-a", a)

        let size = NSSize(width: 420, height: WorkspaceBarView.height)
        let hosting = WorkspaceBarHost(model: model, size: size)
        let window = NSWindow(
            contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.makeKeyAndOrderFront(nil)
        hosting.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.4)
        defer { window.orderOut(nil) }

        var popped: [NSMenu] = []
        let original = ContextMenuIsland.present
        ContextMenuIsland.present = { menu, _, _ in popped.append(menu) }
        defer { ContextMenuIsland.present = original }

        func liveChips() -> [WorkspaceChipView] {
            hosting.descendants(WorkspaceChipView.self)
                .sorted { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }
        }
        let islands = liveChips()
        check(islands.count == 3, "三个工作区画了三颗胶囊", "画出来 \(islands.count) 颗")
        guard islands.count == 3,
              let plusButton = hosting.bar.descendants(NativeCustomButton.self).first
        else { return false }
        let rightmost = islands[2].convert(NSPoint(x: islands[2].bounds.maxX, y: 0), to: nil).x
        let plusFrame = plusButton.convert(plusButton.bounds, to: nil)
        let visible = islands.allSatisfy { chip in
            guard let clip = chip.enclosingScrollView?.contentView else { return false }
            return clip.bounds.contains(chip.convert(chip.bounds, to: clip).insetBy(dx: 0.5, dy: 0.5))
        }
        check(
            visible && rightmost + 6 <= plusFrame.minX && plusFrame.maxX == size.width - 8,
            "三颗一行摆得下，「＋」固定在距右边缘 8 点处",
            "最右边到 \(rightmost)，「＋」在 \(plusFrame)，三颗各 \(islands.map { $0.bounds.width })"
        )
        check(islands[0].bounds.width >= 30, "短名字的胶囊按自己的宽度排开", "\(islands.map { $0.bounds.width })")
        check(
            islands.allSatisfy { $0.bounds.height >= WorkspaceChipView.height - 1 },
            "每颗都有一整颗胶囊那么高的点击区",
            "\(islands.map { $0.bounds.height })"
        )

        func send(_ kind: NSEvent.EventType, at point: NSPoint) {
            guard let event = NSEvent.mouseEvent(
                with: kind, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ) else { return }
            ContextMenuIsland.currentEvent = { event }
            window.sendEvent(event)
            ContextMenuIsland.currentEvent = { NSApp.currentEvent }
            ProbeSupport.settle(0.05)
        }
        func center(_ view: NSView) -> NSPoint {
            view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }


        guard let atA = Bitmap(view: hosting) else {
            check(false, "取得到位图")
            return false
        }
        send(.leftMouseDown, at: center(islands[1]))
        send(.leftMouseUp, at: center(islands[1]))
        ProbeSupport.settle(0.3)
        check(
            model.workspaceID(of: model.activeWindow) == "chip-b",
            "左键点第二颗：一下就切过去了",
            "停在 \(model.workspaceID(of: model.activeWindow))"
        )
        let chipB = model.workspaceBarSnapshot(in: model.activeWindow).chips.first { $0.workspace.id == "chip-b" }
        check(
            chipB?.isCurrent == true && chipB?.waiting == 1,
            "切到乙之后，快照里仍保留它的待办数字",
            "isCurrent=\(String(describing: chipB?.isCurrent)) waiting=\(String(describing: chipB?.waiting))"
        )
        check(popped.isEmpty, "这一下没弹任何菜单", "弹了 \(popped.count) 份")
        guard let atB = Bitmap(view: hosting) else {
            check(false, "再取得到位图")
            return false
        }
        check(differs(atA, atB), "填底的那颗跟着挪了位置")


        let currentIslands = liveChips()
        guard currentIslands.count == 3 else {
            check(false, "切换后仍有三颗工作区胶囊"); return false
        }
        send(.rightMouseDown, at: center(currentIslands[2]))
        check(popped.count == 1, "右键弹了一份菜单", "弹了 \(popped.count) 份")
        guard let menu = popped.last else { return false }
        let titles = menu.items.map(\.title)
        let headers = menu.items.filter { $0.isSectionHeader }.map(\.title)
        check(headers == ["Workspace", "Danger Zone"], "菜单分成「工作区」「危险操作」两段", "\(headers)")
        check(!menu.items.contains(where: { $0.isSeparatorItem }), "段与段之间不插分隔线", "\(titles)")
        check(
            titles.contains(L10n.tr("Rename “%@”", "demo-community")) && titles.contains(L10n.tr("Delete “%@”…", "demo-community")),
            "改名和删除都落在点中的那一颗上，不是当前那颗（名字写在这两条里）",
            "\(titles)"
        )
        check(titles.contains(L10n.tr("Workspace Default Folder")), "「工作区默认目录」还在这张菜单上", "\(titles)")
        check(
            model.workspaceID(of: model.activeWindow) == "chip-b",
            "右键不改变我在哪一摊",
            "停在 \(model.workspaceID(of: model.activeWindow))"
        )


        let plus = center(plusButton)
        send(.leftMouseDown, at: plus)
        send(.leftMouseUp, at: plus)
        ProbeSupport.settle(0.3)
        check(model.workspaces.list.count == 4, "点「＋」当场多出一个工作区", "还是 \(model.workspaces.list.count) 个")
        check(
            model.renamingWorkspace != nil && model.renamingWorkspace == model.workspaces.list.last?.id,
            "新建的那颗当场就在改名",
            "renaming=\(model.renamingWorkspace ?? "nil")"
        )
        check(
            model.workspaceID(of: model.activeWindow) == model.workspaces.list.last?.id,
            "而且人已经在新的那一摊里了"
        )

        window.setContentSize(NSSize(width: 240, height: size.height))
        hosting.layoutSubtreeIfNeeded()
        let narrowPlus = plusButton.convert(plusButton.bounds, to: hosting)
        if let scroll = liveChips().first?.enclosingScrollView, let document = scroll.documentView {
            check(
                document.bounds.width > scroll.contentSize.width &&
                scroll.convert(scroll.bounds, to: hosting).maxX + 6 <= narrowPlus.minX &&
                narrowPlus.maxX == hosting.bounds.maxX - 8,
                "工作区溢出时只滚动胶囊，「＋」仍固定在最右侧", "滚动区 \(scroll.frame)，「＋」在 \(narrowPlus)"
            )
        } else {
            check(false, "新建后仍能找到工作区滚动区")
        }
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()


        func hasWaitingOrange(_ bitmap: Bitmap) -> Bool {
            var y = 0
            while y < bitmap.height {
                var x = 0
                while x < bitmap.width {
                    let c = bitmap.pixel(x: x, y: y)
                    let (r, g, b) = (c.redComponent * 255, c.greenComponent * 255, c.blueComponent * 255)
                    if r > 180, g > b + 50, r > g + 25, r > b + 100 { return true }
                    x += 2
                }
                y += 2
            }
            return false
        }
        check(hasWaitingOrange(atA), "切进去之前，别的工作区胶囊上画着待办数字")
        check(hasWaitingOrange(atB), "切进去之后，当前工作区胶囊上仍保留待办数字")

        if shot || ProcessInfo.processInfo.environment["TEXO_SHOT"] != nil {
            model.switchTo(workspace: "chip-a")
            ProbeSupport.settle(0.3)
            let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-wsbar.png"
            if let rep = Bitmap(view: hosting)?.rep,
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                print("✓ 画在 \(path)")
            }
        }
        return ok
    }

    @MainActor
    static func shot() -> Bool {
        let home = ProbeSupport.claimProbeRoot()
        defer { ProbeSupport.releaseProbeRoot(home) }
        return chips(shot: true)
    }

    ///
    ///
    @MainActor
    private static func cwdMenuSaysWhereItIsBound() -> Bool {
        let homeRoot = ProbeSupport.claimProbeRoot("workspace-cwdmenu")
        defer { ProbeSupport.releaseProbeRoot(homeRoot) }
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [Workspace(id: "cwd", name: "一摊活儿")])
        let menus = WorkspaceMenus(model: model) { _ in }

        func rows() -> [String] {
            guard let current = model.workspaces["cwd"],
                  let submenu = menus.menu(for: current).items.first(where: { $0.title == L10n.tr("Workspace Default Folder") })?
                .submenu
            else { return [] }
            return submenu.items.map(\.title)
        }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let machine = L10n.tr("This Mac")
        let unbound = L10n.tr("%@: %@", machine, L10n.tr("Not Set · %@", L10n.tr("Use Home Folder")))
        let unbind = L10n.tr("Unbind %@", machine)
        let before = rows()
        guard before == [unbound] else {
            print("  没绑时那一条是 \(before)")
            return false
        }

        model.setCwd("\(home)/projects/sample", for: .workspace("cwd"))
        let after = rows()
        guard after == [L10n.tr("%@: %@", machine, "~/projects/sample"), unbind] else {
            print("  绑完那两条是 \(after)")
            return false
        }

        guard model.workspaces.current.resolvedCwd(of: nil) == "\(home)/projects/sample" else {
            print("  链算出来是 \(model.workspaces.current.resolvedCwd(of: nil) ?? "nil")")
            return false
        }

        guard let current = model.workspaces["cwd"],
              let clear = menus.menu(for: current).items.first(where: { $0.title == L10n.tr("Workspace Default Folder") })?
            .submenu?.items.first(where: { $0.title == unbind })
        else {
            print("  找不到「解除」那一条")
            return false
        }
        _ = clear.target?.perform(clear.action, with: clear)
        guard model.workspaces.current.cwd == nil, rows() == [unbound] else {
            print("  解除之后是 \(model.workspaces.current.cwd ?? "nil")｜\(rows())")
            return false
        }
        return true
    }

    ///
    @MainActor
    private static func scrollGapSurvives() -> Bool {
        let home = ProbeSupport.claimProbeRoot("workspace-scrollgap")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [Workspace(id: "scroll", name: "满的")])
        for i in 0..<24 { model.layout.addFolder(name: "目录 \(i)", id: "s\(i)") }

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let hosting = NSHostingView(rootView: SidebarView(model: model))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        settle(hosting)
        defer { window.orderOut(nil) }

        guard let atTop = Bitmap(view: hosting) else {
            print("  （画不出来）")
            return false
        }
        guard let scroller = scrollView(in: hosting) else {
            print("  （找不到那个 NSScrollView —— SwiftUI 换实现了？）")
            return false
        }

        var moved = false
        for offset in stride(from: CGFloat(40), through: 200, by: 4) {
            scroller.contentView.scroll(to: NSPoint(x: 0, y: offset))
            scroller.reflectScrolledClipView(scroller.contentView)
            settle(hosting)

            guard let scrolled = Bitmap(view: hosting) else {
                print("  （滚到 \(Int(offset)) 之后画不出来）")
                return false
            }
            moved = moved || differs(atTop, scrolled)
            if offset == 100, let png = scrolled.rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "/tmp/texo-workspace-scrolled.png"))
            }

            let viewport = hosting.convert(scroller.bounds, from: scroller)
            let top = hosting.isFlipped ? viewport.minY : hosting.bounds.height - viewport.maxY
            let fixedRows = 0..<max(0, Int(top * scrolled.scale) - 1)
            if differs(atTop, scrolled, rows: fixedRows) {
                print("  （滚动时列表上方的固定区域发生变化）")
                return false
            }
        }
        guard moved else {
            print("  （画面自始至终没动 —— 没滚起来，这条什么都没验到）")
            return false
        }
        return true
    }

    ///
    ///
    @MainActor
    private static func menuMoveStaysVisible() -> Bool {
        let home = ProbeSupport.claimProbeRoot("workspace-menumove")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [Workspace(id: "menu-move", name: "菜单")])
        model.layout.addFolder(name: "公司", id: "m-corp")
        model.layout.addFolder(name: "读书", id: "m-book")
        model.layout.toggleCollapsed("m-corp")

        func depth(of folder: String) -> Int? {
            model.rows.first { $0.id == "f:" + folder }?.depth
        }

        guard depth(of: "m-book") == 0 else {
            print("  （一开始「读书」就不在最外层：\(model.rows.map(\.id))）")
            return false
        }
        model.move(.folder("m-book"), intoFolder: "m-corp")
        guard model.layout.folder("m-book")?.parent == "m-corp" else {
            print("  （压根没进去，parent 还是 \(model.layout.folder("m-book")?.parent ?? "最外层")）")
            return false
        }
        guard depth(of: "m-book") == 1 else {
            print("  （进去了却看不见 —— 目的地是折着的，那一行没画出来：\(model.rows.map(\.id))）")
            return false
        }
        guard model.layout.folder("m-corp")?.collapsed == false else {
            print("  （画出来了，但目的地还记着自己是折着的 —— 下次重画又会消失）")
            return false
        }

        model.move(.folder("m-book"), intoFolder: nil)
        guard depth(of: "m-book") == 0 else {
            print("  （送不回最外层：\(model.rows.map { "\($0.id)@\($0.depth)" })）")
            return false
        }
        return true
    }

    @MainActor
    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        for sub in view.subviews {
            if let found = scrollView(in: sub) { return found }
        }
        return nil
    }

    @MainActor
    private static func folders(_ model: WorkspaceModel) -> [String] {
        model.layout.folders.map(\.id).sorted()
    }

    @MainActor
    private static func sessionTitles(_ model: WorkspaceModel) -> [String] {
        model.rows.compactMap { row in
            if case let .session(session) = row.node { return session.displayName }
            return nil
        }
    }

    @MainActor
    private static func folderOrder(_ model: WorkspaceModel, among ids: [String]) -> [String] {
        model.rows.compactMap { row -> String? in
            guard case let .folder(folder, _) = row.node, ids.contains(folder.id) else { return nil }
            return folder.id
        }
    }

    @MainActor
    private static func newSession(_ model: WorkspaceModel, id: String, titled title: String) -> String? {
        guard var session = ProbeSupport.fakeSession(
            id: id, socket: "/tmp/\(id).sock", pid: 4200, title: title
        ) else { return nil }
        session.creation = SessionCreationIntent(workspace: model.workspaces.currentID)
        model.ingestForProbe([session])
        return model.workspaces.owns(session.id) ? session.id : nil
    }

    ///
    @MainActor
    private static func settle(_ view: NSView) {
        // run(mode:before:) returns after the first handled source, not after
        // the deadline. Native row sizing can run before the snapshot refresh.
        ProbeSupport.settle(0.3)
        view.layoutSubtreeIfNeeded()
        ProbeSupport.settle(0.1)
    }

    @MainActor
    private static func differs(
        _ before: Bitmap, _ after: Bitmap, rows: Range<Int>? = nil
    ) -> Bool {
        guard before.width == after.width, before.height == after.height else { return true }
        let band = rows ?? 0..<after.height
        for y in stride(from: band.lowerBound, to: band.upperBound, by: 2) {
            for x in stride(from: 0, to: after.width, by: 2) {
                let (old, new) = (before.pixel(x: x, y: y), after.pixel(x: x, y: y))
                let delta = abs(old.redComponent - new.redComponent)
                    + abs(old.greenComponent - new.greenComponent)
                    + abs(old.blueComponent - new.blueComponent)
                if delta > 0.05 { return true }
            }
        }
        return false
    }
}


///
@MainActor
final class WorkspaceBarHost: NSView {
    let bar: WorkspaceBarView
    private var changes: AnyCancellable?

    init(model: WorkspaceModel, size: NSSize) {
        bar = WorkspaceBarView(model: model, window: model.activeWindow)
        super.init(frame: NSRect(origin: .zero, size: size))
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        let refresh: @MainActor () -> Void = { [weak self, weak model] in
            guard let self, let model else { return }
            self.bar.apply(model.workspaceBarSnapshot(in: model.activeWindow))
        }
        refresh()
        changes = model.objectWillChange.sink { _ in DispatchQueue.main.async { MainActor.assumeIsolated { refresh() } } }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        SidebarInk.sidebar.setFill()
        bounds.fill()
    }
}
