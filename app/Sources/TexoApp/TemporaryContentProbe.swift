import AppKit
import TexoCore
import SwiftUI

enum TemporaryContentProbe {
    @MainActor
    static func run() -> Bool {
        let root = ProbeSupport.claimProbeRoot("temporary")
        defer { ProbeSupport.releaseProbeRoot(root) }
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.settings.telemetryEnabled = false
        model.workspaces = Workspaces(list: [Workspace(id: "proton", name: "proton")])
        model.switchTo(workspace: "proton")
        var ok = true
        func check(_ passed: Bool, _ title: String) {
            print("\(passed ? "✓" : "✗") \(title)")
            ok = passed && ok
        }
        func web(_ id: String, _ title: String) -> Session {
            ProbeSupport.fakeSession(id: id, socket: root.appendingPathComponent("absent.sock").path,
                                     pid: 0, kind: .web, title: title)!
        }
        let saved = web("saved", "coai")
        let temporary = web("temp", "百度一下，你就知道")
        let second = web("second", "临时参考资料")
        model.ingestForProbe([saved, temporary, second])
        for name in ["BUILD.HOST", "data", "AI", "COAI", "TOKENS", "DEV", "AGENTS"] {
            model.layout.addFolder(name: name, id: name)
        }
        model.placeCreatedSession(temporary, at: model.creationDestination(in: nil))
        model.placeCreatedSession(second, at: model.creationDestination(in: nil))
        check(model.layout.isTemporary(temporary.id) && model.layout.isTemporary(second.id), "新建根级内容进入临时区")
        check(!model.layout.isTemporary(saved.id), "原有根级内容留在上方")
        check(model.rows.suffix(2).map(\.id) == ["s:temp", "s:second"], "新建内容追加到临时区末尾")
        model.drop(.session(saved.id), onto: .session(temporary), slot: .after)
        check(model.layout.isTemporary(saved.id), "拖到临时行后进入临时区")
        model.move(.session(saved.id), intoFolder: "COAI")
        check(!model.layout.isTemporary(saved.id) && model.layout.placement[saved.id] == "COAI", "拖入分组转为保留内容")
        model.move(.session(temporary.id), intoFolder: nil)
        check(!model.layout.isTemporary(temporary.id), "菜单移到最外层能从临时区取出")
        model.setTemporary(true, session: temporary.id)
        model.drop(.session(temporary.id), onto: .session(saved), slot: .before)
        check(model.layout.placement[temporary.id] == "COAI" && !model.layout.isTemporary(temporary.id), "跨区拖拽到分组内的行保持正确归属")
        model.setTemporary(true, session: temporary.id)
        model.placeCreatedSession(second, at: model.creationDestination(in: "DEV"))
        check(!model.layout.isTemporary(second.id) && model.layout.placement[second.id] == "DEV", "分组内新建直接留在分组")
        model.move(.session(saved.id), intoFolder: nil)
        check(ProbeSupport.waitFor(timeout: 5, { !model.hasPendingWorkspaceWrites }), "临时区异步保存完成")
        let persisted = WorkspacesStore.loadMigrating()
        check(persisted["proton"]?.layout.isTemporary(temporary.id) == true
              && persisted["proton"]?.layout.isTemporary(saved.id) == false, "重载后临时区与保留区不混淆")
        model.selection = "s:temp"
        model.scrollTarget = nil

        let empty = ProcessInfo.processInfo.environment["TEXO_TEMPORARY_EMPTY"] == "1"
        if empty {
            model.setTemporary(false, session: temporary.id)
            model.selection = nil
            model.scrollTarget = nil
        }

        let size = NSSize(width: 280, height: empty ? 600 : 720)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: SidebarView(model: model))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        _ = ProbeSupport.waitFor(timeout: 0.5) { false }
        hosting.layoutSubtreeIfNeeded()
        if empty {
            func scroller(in view: NSView) -> NSScrollView? {
                (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scroller(in: $0) }.first
            }
            if let scroll = scroller(in: hosting), let document = scroll.documentView {
                scroll.contentView.scroll(to: NSPoint(
                    x: 0, y: max(0, document.frame.height - scroll.contentView.bounds.height)
                ))
                scroll.reflectScrolledClipView(scroll.contentView)
                _ = ProbeSupport.waitFor(timeout: 0.2) { false }
                hosting.layoutSubtreeIfNeeded()
            }
        }
        if let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            let path = ProcessInfo.processInfo.environment["TEXO_SHOT"] ?? "/tmp/texo-temporary.png"
            if let png = bitmap.representation(using: .png, properties: [:]) {
                do { try png.write(to: URL(fileURLWithPath: path)); print("✓ 原生侧栏截图：\(path)") }
                catch { check(false, "截图写入失败：\(error)") }
            } else { check(false, "侧栏截图编码失败") }
        } else { check(false, "侧栏截图失败") }
        if !empty { checkFold() }
        return ok

        @MainActor func checkFold() {
            model.selection = nil
            model.scrollTarget = nil
            guard let waiting = ProbeSupport.fakeSession(
                id: "tw", socket: root.appendingPathComponent("absent.sock").path, pid: 1, kind: .claude,
                title: "等批准", state: "waiting", why: "Claude needs your permission to use Bash") else {
                check(false, "造得出在等你的会话"); return
            }
            let extra = (0..<14).map { web("t\($0)", "临时 \($0)") }
            model.ingestForProbe([waiting] + extra)
            for session in [waiting] + extra { model.placeCreatedSession(session, at: model.creationDestination(in: nil)) }
            let host = NSHostingView(rootView: SidebarList(model: model).preferredColorScheme(.dark))
            host.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
            let foldWindow = ProbeSupport.OffscreenWindow(contentRect: host.frame.offsetBy(dx: -12000, dy: -12000),
                                                          styleMask: [.titled], backing: .buffered, defer: false)
            foldWindow.contentView = host
            foldWindow.orderFront(nil)
            defer { foldWindow.orderOut(nil) }
            ProbeSupport.settle(0.6)
            guard let table = host.descendants(NSTableView.self).first,
                  let list = table.delegate as? SidebarNativeListCoordinator else {
                check(false, "原生侧栏列表挂上了"); return
            }
            let temporaryCount = model.layout.temporary?.count ?? 0
            func shown() -> [String] {
                list.items.compactMap { item in
                    guard case let .row(snapshot) = item, case let .session(session) = snapshot.row.node,
                          model.layout.isTemporary(session.id) else { return nil }
                    return session.id
                }
            }
            check(temporaryCount > 10, "临时区确实超过 10 条 —— \(temporaryCount)")
            check(ProbeSupport.waitFor(timeout: 2) { Set(shown()) == (model.layout.temporary ?? []) }
                    && list.items.contains { $0.id == "s:tw" }
                    && !list.items.contains { $0.id == "temporary-more" },
                  "临时区不折叠：\(temporaryCount) 条全部露出来（含最早那条在等你的），没有「更早 N 条」"
                    + " —— 画了 \(shown().count) 条")
            check(!list.items.contains { $0.id == "temporary-title" }, "临时区不显示「临时」箭头标题")
            let project = model.layout.addFolder(name: "proj", cwd: root.path)
            model.selection = DragPayload.folder(project).text
            check(!list.items.contains { $0.id == "temporary-section" }, "列表里不再画「新建」那一行和分隔线")
            let entry = SidebarNewEntryView(model: model, window: model.activeWindow)
            entry.newButton.performClick(nil)
            check(ProbeSupport.waitFor(timeout: 2) { model.omnibar.current != nil }
                    && model.omnibar.current?.folder == project,
                  "选中项目时，顶上的「新建」建进项目")
            model.omnibar.dismiss()
            model.selection = "s:tw"
            entry.newButton.performClick(nil)
            check(ProbeSupport.waitFor(timeout: 2) { model.omnibar.current != nil }
                    && model.omnibar.current?.folder == nil,
                  "选中的不在项目里时，顶上的「新建」排到分组下面")
            model.omnibar.dismiss()
            model.selection = "s:tw"
            model.scrollTarget = "s:tw"
            check(ProbeSupport.waitFor(timeout: 2) { list.items.contains { $0.id == "s:tw" } }
                    && Set(shown()) == (model.layout.temporary ?? []),
                  "选中较早的会话也不会把它收起来")
            check(model.layout.temporary?.count == temporaryCount, "展示不改变临时区数据")
        }
    }
}
