import Foundation
import Testing

@testable import TexoCore

///
@Suite("工作区布局的闸")
struct WorkspaceLayoutGuardTests {
    private func populated() -> SidebarLayout {
        var layout = SidebarLayout()
        _ = layout.addFolder(name: "MAIN", id: "f1")
        layout.placement["s1"] = "f1"
        return layout
    }

    @Test("把一棵有东西的树整份换成空树：挡回去，原样留着")
    func refusesToWipeALayout() {
        var spaces = Workspaces(list: [Workspace(id: "w1", name: "demo", layout: populated())])
        #expect(spaces.replaceLayout(SidebarLayout(), of: "w1") == false)
        #expect(spaces["w1"]?.layout.folders.count == 1)
        #expect(spaces["w1"]?.layout.placement["s1"] == "f1")
    }

    @Test("部分改动照旧放行 —— 这道闸只认「整份变回出厂值」")
    func partialEditsStillGoThrough() {
        var spaces = Workspaces(list: [Workspace(id: "w1", name: "demo", layout: populated())])
        var trimmed = populated()
        trimmed.placement.removeValue(forKey: "s1")
        #expect(spaces.replaceLayout(trimmed, of: "w1") == true)
        #expect(spaces["w1"]?.layout.folders.count == 1)
        #expect(spaces["w1"]?.layout.placement.isEmpty == true)
    }

    @Test("本来就是空的，换成空的照旧放行")
    func emptyToEmptyIsFine() {
        var spaces = Workspaces(list: [Workspace(id: "w1", name: "新", layout: SidebarLayout())])
        #expect(spaces.replaceLayout(SidebarLayout(), of: "w1") == true)
    }

    @Test("清除唯一右栏属于本机偏好，不能被清空业务树的闸误挡")
    func clearingPresentationDoesNotWipeBusiness() {
        var layout = SidebarLayout()
        layout.rightPane = "s1"
        layout.rightPaneFraction = 0.4
        var spaces = Workspaces(list: [Workspace(id: "w1", name: "新", layout: layout, members: ["s1"])])
        #expect(spaces.replaceLayout(SidebarLayout(), of: "w1") == true)
        #expect(spaces["w1"]?.layout.rightPane == nil)
        #expect(spaces["w1"]?.members == ["s1"])

        // Retaining a local preference must not disguise a business-tree wipe.
        spaces.updateLayout(of: "w1") { $0 = populated() }
        #expect(spaces.replaceLayout(layout, of: "w1") == false)
        #expect(spaces["w1"]?.layout.folder("f1") != nil)
    }

    @Test("currentLayout 那个 setter 也走同一道闸")
    func currentLayoutSetterIsGuarded() {
        var spaces = Workspaces(list: [Workspace(id: "w1", name: "demo", layout: populated())])
        spaces.currentLayout = SidebarLayout()
        #expect(spaces.currentLayout.folders.count == 1, "整份换成出厂值该被挡回去")
    }

    @Test("别的工作区不受影响")
    func onlyTheNamedWorkspaceChanges() {
        var spaces = Workspaces(list: [
            Workspace(id: "w1", name: "demo", layout: populated()),
            Workspace(id: "w2", name: "proton", layout: populated()),
        ])
        var trimmed = populated()
        trimmed.placement.removeValue(forKey: "s1")
        #expect(spaces.replaceLayout(trimmed, of: "w1") == true)
        #expect(spaces["w2"]?.layout.placement["s1"] == "f1")
    }

    @Test("就地改那扇门不挡 —— 删到最后一个文件夹、正好回到出厂值也照删")
    func inPlaceEditsMayEmptyTheLayout() {
        var spaces = Workspaces(list: [Workspace(id: "w1", name: "demo", layout: populated())])
        spaces.updateLayout(of: "w1") { layout in
            layout.placement.removeValue(forKey: "s1")
            _ = layout.removeFolder("f1")
        }
        #expect(spaces["w1"]?.layout == SidebarLayout())
    }

    @Test("迁移后不写 workspaces.json，删除 sqlite 后拒绝回退旧 JSON")
    func migratedDatabaseRefusesStaleJSON() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("workspaces.json")
        let legacy = Workspaces(list: [Workspace(id: "w1", name: "legacy", layout: populated())])
        try WorkspacesStore.stableJSON(of: legacy).write(to: url)
        #expect(WorkspacesStore.load(from: url)?.current.name == "legacy")
        let dbURL = dir.appendingPathComponent("workspaces.sqlite3")
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("workspaces.sqlite3.migrated").path))
        try FileManager.default.removeItem(at: dbURL)
        #expect(WorkspacesStore.load(from: url) == nil)
    }
}
