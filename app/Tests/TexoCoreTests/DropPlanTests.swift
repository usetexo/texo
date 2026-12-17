import Foundation
import Testing

@testable import TexoCore

@Suite("拖拽落点")
struct DropPlanTests {
    private func session(_ id: String, created: UInt64 = 0) -> Session {
        Session(
            id: id,
            kind: .terminal(command: ["zsh"], cwd: "/tmp", env: [], login: false),
            title: id, renamed: false, contentTitle: nil,
            task: nil, foreground: nil, state: .idle, liveness: .restorable,
            createdAt: created, parent: nil, agent: nil
        )
    }

    private func threeFolders() -> SidebarLayout {
        var layout = SidebarLayout()
        for name in ["a", "b", "c"] { layout.addFolder(name: name, id: name) }
        return layout
    }

    private func folderOrder(_ layout: SidebarLayout, in parent: String? = nil) -> [String] {
        layout.children(of: parent).map(\.id)
    }

    private func external(_ id: String, in container: String? = nil) -> TreeNode {
        .external(ExternalRow(id: id, title: id, createdAt: 0, container: container))
    }


    @Test("拖到一条外部行的上/下边缘 = 插在它前面/后面，和拖到会话上一模一样")
    func dropBesideAnExternalRow() {
        var layout = SidebarLayout()
        layout.addFolder(name: "项目", id: "project")
        let x = "external:claude:x"
        layout.placement["a"] = "project"
        layout.placement[x] = "project"
        layout.placement["b"] = "project"
        layout.order = ["a": 0, x: 1, "b": 2]
        layout.mergedContainers = ["project"]
        let drawn = ["a", x, "b"]

        #expect(layout.plan(
            drop: .session("b"), onto: external(x, in: "project"), slot: .before,
            sessions: drawn
        ) == DropPlan(container: "project", index: 1))
        #expect(layout.plan(
            drop: .session("a"), onto: external(x, in: "project"), slot: .after,
            sessions: drawn
        ) == DropPlan(container: "project", index: 1))
    }

    @Test("反过来也成立：外部行插得进两条会话中间")
    func dragAnExternalRowBetweenSessions() {
        var layout = SidebarLayout()
        let x = "external:claude:x"
        layout.order = ["a": 0, "b": 1]
        layout.mergedContainers = [SidebarLayout.rootContainerKey]

        let plan = layout.plan(
            drop: .external(x), onto: .session(session("b")), slot: .before,
            sessions: ["a", "b"]
        )
        #expect(plan == DropPlan(container: nil, index: 1))
        layout.move(x, kind: .session, to: plan.container, index: plan.index, sessions: ["a", "b"])
        #expect(layout.orderedChildren(in: nil, sessions: ["a", x, "b"]).map(\.id) == ["a", x, "b"])
    }

    @Test("拖到一条摆在文件夹里的外部行上 = 插在它前面")
    func droppingOntoAnExternalRowInsideAFolder() {
        var layout = SidebarLayout()
        let x = "external:codex:x"
        layout.placement[x] = "project"
        #expect(layout.plan(
            drop: .session("s1"), onto: external(x, in: "project"), slot: .before,
            sessions: ["s1"]
        ) == DropPlan(container: "project", index: 0))
    }


    @Test("行的上下边缘是插入，中间才是放进去")
    func slotByHeight() {
        #expect(DropSlot.at(y: 2, height: 31, canContain: true) == .before)
        #expect(DropSlot.at(y: 15, height: 31, canContain: true) == .into)
        #expect(DropSlot.at(y: 29, height: 31, canContain: true) == .after)
    }

    @Test("会话行装不下东西，上下各一半，没有中间档")
    func slotOnLeaf() {
        #expect(DropSlot.at(y: 15, height: 31, canContain: false) == .before)
        #expect(DropSlot.at(y: 16, height: 31, canContain: false) == .after)
    }

    @Test("再矮的行也留得住 6 点的边缘带")
    func slotKeepsMinimumEdge() {
        #expect(DropSlot.at(y: 5, height: 14, canContain: true) == .before)
        #expect(DropSlot.at(y: 7, height: 14, canContain: true) == .into)
        #expect(DropSlot.at(y: 0, height: 0, canContain: true) == .into, "量不到高度就别乱插")
    }


    @Test("把后面的文件夹拖到前一个的上边缘 → 换到它前面")
    func folderMovesUp() {
        var layout = threeFolders()
        let plan = layout.plan(
            drop: .folder("c"), onto: .folder(layout.folder("a")!, children: []),
            slot: .before, sessions: []
        )
        #expect(plan == DropPlan(container: nil, index: 0))
        layout.move("c", kind: .folder, to: plan.container, index: plan.index)
        #expect(folderOrder(layout) == ["c", "a", "b"])
    }

    @Test("把前面的文件夹拖到后一个的下边缘 → 换到它后面")
    func folderMovesDown() {
        var layout = threeFolders()
        let plan = layout.plan(
            drop: .folder("a"), onto: .folder(layout.folder("b")!, children: []),
            slot: .after, sessions: []
        )
        #expect(plan == DropPlan(container: nil, index: 1))
        layout.move("a", kind: .folder, to: plan.container, index: plan.index)
        #expect(folderOrder(layout) == ["b", "a", "c"])
    }

    @Test("拖到中间还是放进去，嵌套没被换顺序顶掉")
    func folderStillNests() {
        var layout = threeFolders()
        let plan = layout.plan(
            drop: .folder("a"), onto: .folder(layout.folder("b")!, children: []),
            slot: .into, sessions: []
        )
        #expect(plan == DropPlan(container: "b", index: 0))
        layout.move("a", kind: .folder, to: plan.container, index: plan.index)
        #expect(folderOrder(layout) == ["b", "c"])
        #expect(folderOrder(layout, in: "b") == ["a"])
    }

    @Test("拖到列表空白处 → 回到根级末尾")
    func folderDropsToRoot() {
        var layout = threeFolders()
        layout.move("a", kind: .folder, to: "b", index: 0)
        let plan = layout.plan(drop: .folder("a"), onto: nil, slot: .into, sessions: [])
        #expect(plan == DropPlan(container: nil, index: 2))
        layout.move("a", kind: .folder, to: plan.container, index: plan.index)
        #expect(folderOrder(layout) == ["b", "c", "a"])
    }

    @Test("子文件夹也按同一套换顺序，不会被提到根上")
    func nestedFoldersReorder() {
        var layout = SidebarLayout()
        layout.addFolder(name: "top", id: "top")
        layout.addFolder(name: "x", parent: "top", id: "x")
        layout.addFolder(name: "y", parent: "top", id: "y")
        let plan = layout.plan(
            drop: .folder("y"), onto: .folder(layout.folder("x")!, children: []),
            slot: .before, sessions: []
        )
        #expect(plan == DropPlan(container: "top", index: 0))
        layout.move("y", kind: .folder, to: plan.container, index: plan.index)
        #expect(folderOrder(layout, in: "top") == ["y", "x"])
    }


    @Test("会话拖到另一条的下边缘 → 排到它后面")
    func sessionMovesDown() {
        var layout = SidebarLayout()
        let all = ["s1", "s2", "s3"]
        let plan = layout.plan(
            drop: .session("s1"), onto: .session(session("s2")), slot: .after, sessions: all
        )
        #expect(plan == DropPlan(container: nil, index: 1))
        layout.move("s1", kind: .session, to: plan.container, index: plan.index, sessions: all)
        #expect(layout.orderedSessions(in: nil, among: all) == ["s2", "s1", "s3"])
    }

    @Test("会话拖到另一条的上边缘 → 排到它前面")
    func sessionMovesUp() {
        var layout = SidebarLayout()
        let all = ["s1", "s2", "s3"]
        let plan = layout.plan(
            drop: .session("s3"), onto: .session(session("s1")), slot: .before, sessions: all
        )
        #expect(plan == DropPlan(container: nil, index: 0))
        layout.move("s3", kind: .session, to: plan.container, index: plan.index, sessions: all)
        #expect(layout.orderedSessions(in: nil, among: all) == ["s3", "s1", "s2"])
    }

    @Test("拖到最后一条的下边缘，真的能排到末尾")
    func sessionMovesToEnd() {
        var layout = SidebarLayout()
        let all = ["s1", "s2", "s3"]
        let plan = layout.plan(
            drop: .session("s1"), onto: .session(session("s3")), slot: .after, sessions: all
        )
        layout.move("s1", kind: .session, to: plan.container, index: plan.index, sessions: all)
        #expect(layout.orderedSessions(in: nil, among: all) == ["s2", "s3", "s1"])
    }

    @Test("会话拖进文件夹中间 → 进去排最后")
    func sessionDropsIntoFolder() {
        var layout = threeFolders()
        let all = ["s1", "s2"]
        layout.move("s1", kind: .session, to: "a", index: 0, sessions: all)
        let plan = layout.plan(
            drop: .session("s2"), onto: .folder(layout.folder("a")!, children: []),
            slot: .into, sessions: all
        )
        #expect(plan == DropPlan(container: "a", index: 1))
        layout.move("s2", kind: .session, to: plan.container, index: plan.index, sessions: all)
        #expect(layout.orderedSessions(in: "a", among: all) == ["s1", "s2"])
    }

    @Test("会话能插到两个文件夹中间")
    func sessionLandsBetweenFolders() {
        var layout = threeFolders()
        layout.addFolder(name: "b1", parent: "a", id: "b1")
        layout.addFolder(name: "b2", parent: "a", id: "b2")
        let plan = layout.plan(
            drop: .session("s1"), onto: .folder(layout.folder("b2")!, children: []),
            slot: .before, sessions: ["s1"]
        )
        #expect(plan == DropPlan(container: "a", index: 1))

        layout.move("s1", kind: .session, to: plan.container, index: plan.index, sessions: ["s1"])
        #expect(
            layout.orderedChildren(in: "a", sessions: ["s1"]).map(\.id) == ["b1", "s1", "b2"],
            "会话夹在两个文件夹中间"
        )
    }

    @Test("文件夹能插到会话后面")
    func folderLandsAfterSession() {
        var layout = threeFolders()
        layout.move("s1", kind: .session, to: "a", index: 0, sessions: ["s1"])
        let plan = layout.plan(
            drop: .folder("c"), onto: .session(session("s1")), slot: .after, sessions: ["s1"]
        )
        #expect(plan == DropPlan(container: "a", index: 1))

        layout.move("c", kind: .folder, to: plan.container, index: plan.index, sessions: ["s1"])
        #expect(layout.orderedChildren(in: "a", sessions: ["s1"]).map(\.id) == ["s1", "c"])
    }


    @Test("没排过序的会话按 createdAt 的先后算落点")
    func untouchedSessionsFollowDisplayOrder() {
        var layout = SidebarLayout()
        let displayed = ["z1", "a2", "m3"] // Sidebar order (ascending createdAt)
        #expect(layout.orderedSessions(in: nil, among: displayed) == displayed)
        let plan = layout.plan(
            drop: .session("m3"), onto: .session(session("z1")), slot: .before,
            sessions: displayed
        )
        #expect(plan == DropPlan(container: nil, index: 0))
        layout.move("m3", kind: .session, to: plan.container, index: plan.index, sessions: displayed)
        #expect(layout.orderedSessions(in: nil, among: displayed) == ["m3", "z1", "a2"])
    }

    @Test("没排过序的东西排在容器末尾")
    func unrankedGoesLast() {
        var layout = threeFolders()
        layout.move("s1", kind: .session, to: nil, index: 0, sessions: ["s1"])
        #expect(
            layout.orderedChildren(in: nil, sessions: ["s1", "s2"]).map(\.id)
                == ["s1", "a", "b", "c", "s2"],
            "排过的 s1 在最前，没排过的 s2 在最后"
        )
    }

    @Test("并线状态跟着 layout.json 一起存下来")
    func mergedContainersSurviveRoundTrip() throws {
        var layout = threeFolders()
        layout.move("s1", kind: .session, to: "a", index: 0, sessions: ["s1"])
        let decoded = try JSONDecoder().decode(
            SidebarLayout.self, from: JSONEncoder().encode(layout)
        )
        #expect(decoded.isMerged(container: "a"))
        #expect(!decoded.isMerged(container: nil))
    }

    @Test("旧的 layout.json 里没有这一格也读得动")
    func oldLayoutsDecodeWithoutMergedContainers() throws {
        let json = Data(#"{"folders":[],"priority":{},"placement":{},"order":{}}"#.utf8)
        let decoded = try JSONDecoder().decode(SidebarLayout.self, from: json)
        #expect(decoded.mergedContainers == nil)
        #expect(!decoded.isMerged(container: nil), "一个都没并过，全按三段读")
    }

    @Test("拖到自己身上算得出个不越界的序号，真要挡是调用方的事")
    func droppingOntoItselfStaysInRange() {
        let layout = threeFolders()
        let plan = layout.plan(
            drop: .folder("b"), onto: .folder(layout.folder("b")!, children: []),
            slot: .after, sessions: []
        )
        #expect(plan.container == nil)
        #expect(plan.index <= layout.children(of: nil).count)
    }
}
