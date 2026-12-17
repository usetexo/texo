import AppKit
import TexoCore
import Foundation

///
enum NewItemProbe {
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


        let model = WorkspaceModel()
        model.workspaces = Workspaces(list: [Workspace(id: "new-item", name: "新建")])
        for i in 0..<3 { model.layout.addFolder(name: "旧 \(i)", id: "old\(i)") }

        model.newFolder(under: nil)
        guard let first = model.renaming else {
            check(false, "新建的分组排在最外层末尾", "压根没建出来")
            return false
        }
        check(
            model.layout.children(of: nil).map(\.id) == ["old0", "old1", "old2", first],
            "新建的分组排在最外层末尾",
            "排成了 \(model.layout.children(of: nil).map(\.id))"
        )

        model.newFolder(under: nil)
        guard let second = model.renaming, second != first else {
            check(false, "连续新建分组按创建顺序追加", "第二个没建出来")
            return false
        }
        check(
            model.layout.children(of: nil).map(\.id) == ["old0", "old1", "old2", first, second],
            "连续新建分组按创建顺序追加",
            "排成了 \(model.layout.children(of: nil).map(\.id))"
        )


        model.layout.addFolder(name: "旧子组", parent: "old0", id: "child")
        model.layout.toggleCollapsed("old0")
        guard model.layout.folder("old0")?.collapsed == true else {
            check(false, "折起来的分组里新建，那一行看得见", "折都没折上")
            return false
        }
        model.newFolder(under: "old0")
        guard let inside = model.renaming else {
            check(false, "折起来的分组里新建，那一行看得见", "没建出来")
            return false
        }
        check(
            model.rows.prefix(4).map(\.id) == ["f:old0", "f:child", "f:" + inside, "f:old1"]
                && model.selection == "f:" + inside && model.scrollTarget == model.selection,
            "折起来的分组里新建，那一行看得见",
            "画出来的是 \(model.rows.map(\.id))"
        )
        check(
            model.layout.folder("old0")?.collapsed == false,
            "而且它自己也记住了「我是摊开的」",
            "还记着自己折着 —— 下次重画又会消失"
        )

        let local = model.openProject(directory: home)
        let remote = model.openRemoteProject(path: "/srv/newitem", on: "fixture")
        if let local, let remote {
            check(model.layout.children(of: nil).suffix(2).map(\.id) == [local, remote]
                    && model.selection == "f:" + remote && model.scrollTarget == model.selection,
                  "本机、远端项目依次追加，选中并定位到新项目")
        } else {
            check(false, "本机、远端项目都能创建")
        }


        check(scrollsToNewRow(), "长列表自动滚到新分组并聚焦改名框，再次新建时滚到新会话")

        return ok
    }

    @MainActor
    private static func scrollsToNewRow() -> Bool {
        // Each model needs its own workspace writer lease.
        let home = ProbeSupport.claimProbeRoot("newitem-scroll")
        defer { ProbeSupport.releaseProbeRoot(home) }
        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [Workspace(id: "scroll-new", name: "满的")])
        for i in 0..<24 { model.layout.addFolder(name: "目录 \(i)", id: "n\(i)") }

        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let sidebar = SidebarChromeView(model: model, window: model.activeWindow)
        sidebar.frame = NSRect(origin: .zero, size: size)
        window.contentView = sidebar
        window.makeKeyAndOrderFront(nil)
        ProbeSupport.settle(0.3)
        defer { sidebar.stop(); window.orderOut(nil) }

        guard let table = sidebar.descendants(NSTableView.self).first,
              let list = table.delegate as? SidebarNativeListCoordinator else { return false }
        func visible(_ id: String) -> Bool {
            guard let row = list.items.firstIndex(where: { $0.id == id }) else { return false }
            let rect = table.rect(ofRow: row)
            return table.visibleRect.minY <= rect.minY && rect.maxY <= table.visibleRect.maxY
        }
        list.move(to: 0)
        guard list.items.contains(where: { $0.id == "f:n23" }), !visible("f:n23") else { return false }
        model.newFolder(under: nil)
        guard let id = model.renaming, ProbeSupport.waitFor(timeout: 3, {
            model.scrollTarget == nil && visible("f:" + id)
                && table.descendants(NSTextField.self).contains { $0.currentEditor() != nil }
        }) else {
            print("  （新分组没有滚入视口并聚焦改名框）")
            return false
        }
        model.rename(folder: id, to: "新组")
        ProbeSupport.settle(0.1)
        list.move(to: 0)
        guard !visible("f:" + id),
              let session = ProbeSupport.fakeSession(id: "new", socket: home.appendingPathComponent("absent.sock").path,
                                                    pid: 0, state: "exited", code: 0)
        else { return false }
        model.ingestForProbe([session])
        model.placeCreatedSession(session, at: model.creationDestination(in: nil))
        guard ProbeSupport.waitFor(timeout: 3, {
            model.scrollTarget == nil && model.selection == "s:new" && visible("s:new")
        }) else { return false }
        return ProbeSupport.flushWorkspaceWrites(model)
    }
}
