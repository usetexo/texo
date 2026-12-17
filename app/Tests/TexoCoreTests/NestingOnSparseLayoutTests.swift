import Foundation
import Testing

@testable import TexoCore

///
///
@Suite("空树上的嵌套")
struct NestingOnSparseLayoutTests {
    private func twoRootFolders() -> SidebarLayout {
        var layout = SidebarLayout()
        _ = layout.addFolder(name: "甲", id: "f1")
        _ = layout.addFolder(name: "乙", id: "f2")
        return layout
    }

    @Test("只有两个根级分组的树：把一个放进另一个")
    func nestsAFolderOnASparseLayout() {
        var layout = twoRootFolders()
        let landed = layout.move("f2", kind: .folder, to: "f1", index: 0, among: [])
        #expect(landed, "稀疏的树上 move 直接被判成「有环」拒掉了")
        #expect(layout.folder("f2")?.parent == "f1")
    }

    @Test("放进去之后树上真的缩进了一层")
    func nestedFolderIsIndented() {
        var layout = twoRootFolders()
        _ = layout.move("f2", kind: .folder, to: "f1", index: 0, among: [])
        let rows = Tree.rows(Tree.build(layout: layout, sessions: []))
        #expect(rows.map(\.id) == ["f:f1", "f:f2"])
        #expect(rows.map(\.depth) == [0, 1])
    }

    @Test("只有一个文件夹的树：把会话放进去")
    func nestsASessionOnAlmostEmptyLayout() {
        var layout = SidebarLayout()
        _ = layout.addFolder(name: "MAIN", id: "f1")
        let landed = layout.move("s1", kind: .session, to: "f1", index: 0, among: [])
        #expect(landed)
        #expect(layout.placement["s1"] == "f1")
    }

    @Test("真的成环还是要挡住 —— 不能把东西放进它自己的子孙里")
    func stillRefusesRealCycles() {
        var layout = SidebarLayout()
        _ = layout.addFolder(name: "一", id: "f1")
        _ = layout.addFolder(name: "二", parent: "f1", id: "f2")
        _ = layout.addFolder(name: "三", parent: "f2", id: "f3")
        #expect(layout.isWithin("f3", "f1"), "f3 确实在 f1 底下")
        let landed = layout.move("f1", kind: .folder, to: "f3", index: 0, among: [])
        #expect(landed == false)
        #expect(layout.folder("f1")?.parent == nil)
    }

    @Test("放进它自己里也挡住")
    func refusesSelfNesting() {
        var layout = twoRootFolders()
        let landed = layout.move("f1", kind: .folder, to: "f1", index: 0, among: [])
        #expect(landed == false)
    }

    @Test("手改出环的文件也不死循环")
    func survivesAHandEditedCycle() {
        var layout = SidebarLayout()
        layout.folders = [
            SidebarLayout.Folder(id: "a", name: "a", parent: "b"),
            SidebarLayout.Folder(id: "b", name: "b", parent: "a"),
        ]
        #expect(layout.isWithin("a", "zzz") == true, "撞上环就当「在里面」拒掉，不是转不出来")
    }
}
