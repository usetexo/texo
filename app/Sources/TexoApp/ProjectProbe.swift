import AppKit
import TexoCore

///
enum ProjectProbe {
    @MainActor
    static func run() -> Bool {
        var ok = true
        func check(_ passed: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
            print(passed ? "✓ \(what)" : "✗ \(what) —— \(detail())")
            ok = ok && passed
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-project-\(UUID().uuidString)", isDirectory: true)
        let alpha = root.appendingPathComponent("alpha", isDirectory: true)
        let beta = root.appendingPathComponent("beta", isDirectory: true)
        for directory in [alpha, beta] {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let file = root.appendingPathComponent("readme.md")
        try? "x".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: root) }

        let model = WorkspaceModel()
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.workspaces = Workspaces(list: [Workspace(id: "proj", name: "项目验收", layout: SidebarLayout(),
                                                       members: [])])
        let window = model.activeWindow
        let workspace = model.workspaceID(of: window)

        check(!model.hasProjects(in: workspace), "空工作区没有项目（首页会先摆「打开项目文件夹」）")

        let first = model.openProject(directory: alpha)
        let folder = first.flatMap { model.layout.folder($0) }
        check(folder?.name == "alpha" && folder?.cwd.map(Files.normalize) == Files.normalize(alpha.path),
              "打开项目 = 建一个同名分组并绑上这个目录", "\(folder?.name ?? "nil") \(folder?.cwd ?? "nil")")
        check(window.selection == first.map { DragPayload.folder($0).text }, "打开后选中这个项目（接着新建就开在项目目录）")
        check(model.hasProjects(in: workspace), "建过项目后首页不再提示")

        let foldersBefore = model.layout.folders.count
        let again = model.openProject(directory: URL(fileURLWithPath: alpha.path + "/"))
        check(again == first && model.layout.folders.count == foldersBefore,
              "同一个文件夹再打开一次，跳到已有的项目，不重复建")

        check(!model.openProjects(dropped: [file]), "拖进来的是文件时不接")
        check(model.openProjects(dropped: [beta]) && model.projectFolder(boundTo: beta.path, in: workspace) != nil,
              "拖进来的文件夹打开成项目")

        if let first {
            let child = model.layout.addFolder(name: "子分组", parent: first)
            check(model.projectFolder(containing: child, in: workspace) == first, "子分组往上找得到所在的项目")
        }
        check(model.projectFolder(containing: nil, in: workspace) == nil, "最外层不在任何项目里")

        if let first {
            model.select(DragPayload.folder(first).text, in: window)
            check(model.projectDestinationFolder(in: window) == first, "选中项目时，⌘T 等新建落进这个项目")
            let plain = model.layout.addFolder(name: "普通分组")
            model.select(DragPayload.folder(plain).text, in: window)
            check(model.projectDestinationFolder(in: window) == nil, "选中不绑目录的普通分组时，新建仍落在最外层")
            model.select(nil, in: window)
            check(model.projectDestinationFolder(in: window) == nil, "什么都没选时落在最外层")
        }

        let remoteOnly = model.openRemoteProject(path: "/srv/work/gamma", on: "core")
        let remoteFolder = remoteOnly.flatMap { model.layout.folder($0) }
        check(remoteFolder?.name == "gamma" && remoteFolder?.remoteCwds?["core"] == "/srv/work/gamma"
                && (remoteFolder?.cwd ?? "").isEmpty && remoteFolder?.isProject == true,
              "在远端打开项目：建同名项目、绑那台机器上的路径，本机不绑也算项目")
        check(model.openRemoteProject(path: "/srv/work/gamma", on: "core") == remoteOnly,
              "远端同一条路径再打开一次，跳回已有项目")
        if let remoteOnly {
            let child = model.layout.addFolder(name: "远端子分组", parent: remoteOnly)
            check(model.projectFolder(containing: child, in: workspace) == remoteOnly,
                  "只绑远端目录的项目，子分组也找得到它（远端新建前据此决定要不要先问目录）")
        }

        if let betaID = model.projectFolder(boundTo: beta.path, in: workspace) {
            model.requestRemoveFolder(betaID)
            check(model.layout.folder(betaID) == nil && model.folderConfirmation == nil
                    && model.undoNotice?.message == L10n.tr("Removed project “%@”. Its files remain on disk.", beta.lastPathComponent),
                  "移除空项目不弹框，底部给撤销并说明磁盘文件不动", model.undoNotice?.message ?? "没有撤销提示")
            model.performUndo()
            check(model.layout.folder(betaID)?.cwd.map(Files.normalize) == Files.normalize(beta.path),
                  "撤销后项目和它绑的目录回来了")
        }

        if let project = first {
            model.requestRemoveFolder(project)
            let pending = model.folderConfirmation
            check(pending?.isProject == true && pending?.message.hasPrefix(L10n.tr("The project will leave the sidebar. Its files stay on disk.")) == true
                    && pending?.message.contains(L10n.tr("Removing the project and subgroup structure cannot be undone.")) == true,
                  "移除项目时确认框第一句说磁盘上的文件不动，用「子分组」的说法", pending?.message ?? "没弹确认")
            model.folderConfirmation = nil
        }

        check(Omnibar.Creation.openFolder.matches("文件夹") && Omnibar.Destination.browseFolder.matches("文件夹"),
              "命令面板搜「文件夹」时，「打开项目…」和「浏览文件夹…」都在")
        check(["项目", "目录", "folder", "project", "directory"].allSatisfy { Omnibar.Creation.openFolder.matches($0) },
              "project search recognizes both English and Chinese aliases")
        check(Omnibar.Creation.group.name == "New Empty Group", "命令面板里也叫「新建空白分组」")
        return ok
    }
}
