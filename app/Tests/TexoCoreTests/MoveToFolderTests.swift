import Foundation
import Testing

@testable import TexoCore

///
@Suite("移到文件夹")
struct MoveToFolderTests {
    /// ```
    /// ```
    private func nested() -> SidebarLayout {
        var layout = SidebarLayout()
        layout.addFolder(name: "公司", id: "corp")
        layout.addFolder(name: "项目 A", parent: "corp", id: "a")
        layout.addFolder(name: "杂", parent: "a", id: "misc")
        layout.addFolder(name: "私人", id: "home")
        return layout
    }


    @Test("候选按侧栏的先后深度优先排开，每条带完整路径")
    func targetsAreDepthFirstWithPaths() {
        let layout = nested()
        let targets = layout.moveTargets(for: .session("s"))
        #expect(targets.map(\.id) == ["corp", "a", "misc", "home"])
        #expect(targets.map(\.label) == ["公司", "公司 / 项目 A", "公司 / 项目 A / 杂", "私人"])
    }

    @Test("拖的是文件夹时，它自己和整棵子树都不在候选里")
    func targetsExcludeSelfAndDescendants() {
        let layout = nested()
        #expect(layout.moveTargets(for: .folder("a")).map(\.id) == ["corp", "home"])
        #expect(layout.moveTargets(for: .folder("corp")).map(\.id) == ["home"])
    }

    @Test("一个文件夹都没有时候选是空的")
    func targetsEmptyWithoutFolders() {
        #expect(SidebarLayout().moveTargets(for: .session("s")).isEmpty)
    }

    @Test("手改坏的文件里有环也不会走不出来")
    func targetsSurviveCycles() {
        var layout = SidebarLayout()
        layout.addFolder(name: "a", id: "a")
        layout.addFolder(name: "b", parent: "a", id: "b")
        layout.folders[0].parent = "b"
        #expect(layout.moveTargets(for: .session("s")).isEmpty)
    }


    @Test("会话和文件夹各存各的位置，问出来是同一个答案")
    func containerOfBothKinds() {
        var layout = nested()
        layout.placement["s1"] = "a"
        #expect(layout.container(of: .session("s1")) == "a")
        #expect(layout.container(of: .session("没归置过")) == nil)
        #expect(layout.container(of: .folder("a")) == "corp")
        #expect(layout.container(of: .folder("corp")) == nil)
    }


    @Test("会话移进文件夹排在整个容器的末尾")
    func sessionLandsLast() {
        var layout = nested()
        let all = ["s1", "s2", "s3"]
        for id in ["s1", "s2"] { layout.placement[id] = "corp" }
        layout.order = ["s1": 0, "s2": 1]

        let plan = layout.plan(move: .session("s3"), into: "corp", sessions: all)
        #expect(plan == DropPlan(container: "corp", index: 3))

        layout.move("s3", kind: .session, to: plan.container, index: plan.index, sessions: all)
        #expect(layout.orderedSessions(in: "corp", among: all) == ["s1", "s2", "s3"])
    }

    @Test("同一个文件夹里的会话移回去时不把自己数进去")
    func sessionAlreadyInsideCountsWithoutItself() {
        var layout = nested()
        let all = ["s1", "s2"]
        for id in all { layout.placement[id] = "corp" }
        layout.order = ["s1": 0, "s2": 1]
        #expect(layout.plan(move: .session("s1"), into: "corp", sessions: all).index == 2)
    }

    @Test("文件夹移进文件夹排在子文件夹的末尾")
    func folderLandsLast() {
        var layout = nested()
        let plan = layout.plan(move: .folder("home"), into: "corp", sessions: [])
        #expect(plan == DropPlan(container: "corp", index: 1))

        let moved = layout.move("home", kind: .folder, to: plan.container, index: plan.index)
        #expect(moved)
        #expect(layout.children(of: "corp").map(\.id) == ["a", "home"])
    }

    @Test("移到最外层就是排在最外层那几个的后面")
    func moveToRoot() {
        var layout = nested()
        let plan = layout.plan(move: .folder("a"), into: nil, sessions: [])
        #expect(plan == DropPlan(container: nil, index: 2))

        let moved = layout.move("a", kind: .folder, to: nil, index: plan.index)
        #expect(moved)
        #expect(layout.children(of: nil).map(\.id) == ["corp", "home", "a"])
        #expect(layout.children(of: "a").map(\.id) == ["misc"])
    }


    @Test("移进折起来的文件夹时，它连同上级一起摊开")
    func revealOpensWholeChain() {
        var layout = nested()
        for id in ["corp", "a", "misc"] { layout.toggleCollapsed(id) }
        #expect(layout.folder("corp")?.collapsed == true)

        layout.reveal("misc")
        #expect(layout.folders.allSatisfy { !$0.collapsed })
    }

    @Test("摊开一个不存在的文件夹什么也不做")
    func revealUnknownIsNoop() {
        var layout = nested()
        layout.toggleCollapsed("corp")
        layout.reveal("没这个")
        #expect(layout.folder("corp")?.collapsed == true)
    }
}

///
struct RemovalImpactTests {
    @Test func 空文件夹没有连带() {
        var layout = SidebarLayout()
        let id = layout.addFolder(name: "空的")
        let impact = layout.removalImpact(of: id)
        #expect(impact.folders == 0)
        #expect(impact.contents == 0)
    }

    @Test func 整棵子树都算上() {
        var layout = SidebarLayout()
        let root = layout.addFolder(name: "Alpha")
        let mid = layout.addFolder(name: "版本日志", parent: root)
        _ = layout.addFolder(name: "SHARED", parent: mid)
        _ = layout.addFolder(name: "SaaS", parent: mid)
        _ = layout.addFolder(name: "CI/CD", parent: root)
        #expect(layout.removalImpact(of: root).folders == 4)
        #expect(layout.removalImpact(of: mid).folders == 2)
    }

    @Test func 会话和外部行一起数() {
        var layout = SidebarLayout()
        let root = layout.addFolder(name: "Alpha")
        let child = layout.addFolder(name: "SHARED", parent: root)
        layout.placement["s1"] = root
        layout.placement["s2"] = child
        layout.placement["external:claude:x"] = child
        let impact = layout.removalImpact(of: root)
        #expect(impact.folders == 1)
        #expect(impact.contents == 3)
        #expect(layout.removalImpact(of: child).contents == 2)
    }

    @Test func 问出来的数和真删掉的对得上() {
        var layout = SidebarLayout()
        let root = layout.addFolder(name: "Alpha")
        let mid = layout.addFolder(name: "版本日志", parent: root)
        _ = layout.addFolder(name: "SHARED", parent: mid)
        layout.placement["s1"] = mid
        layout.placement["s2"] = root
        let impact = layout.removalImpact(of: root)
        let foldersBefore = layout.folders.count
        let placedBefore = layout.placement.count
        layout.removeFolder(root)
        #expect(foldersBefore - layout.folders.count == impact.folders + 1)
        #expect(placedBefore - layout.placement.count == impact.contents)
    }
}
