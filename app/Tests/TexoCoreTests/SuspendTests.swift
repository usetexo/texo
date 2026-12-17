import Foundation
import Testing

@testable import TexoCore

///
@Suite("挂起")
struct SuspendTests {
    private func session(_ id: String, archived: Bool = false) -> Session {
        var session = Session(
            id: id,
            kind: .terminal(command: ["zsh"], cwd: "/tmp", env: [], login: false),
            title: id, renamed: false, contentTitle: nil,
            task: nil, foreground: nil, state: .idle, liveness: .restorable,
            createdAt: 0, parent: nil, agent: nil
        )
        session.archived = archived
        return session
    }


    @Test("挂起、取消，空集合不在文件里留空壳")
    func toggling() {
        var layout = SidebarLayout()
        #expect(!layout.isSuspended("a"))

        layout.toggleSuspended("a")
        #expect(layout.isSuspended("a"))

        layout.setSuspended(true, for: "b")
        layout.toggleSuspended("a")
        #expect(!layout.isSuspended("a"))
        #expect(layout.isSuspended("b"))

        layout.setSuspended(false, for: "b")
        #expect(layout.suspended == nil)
    }

    @Test("会话没了，挂起跟着清掉")
    func forgetSessionClearsSuspension() {
        var layout = SidebarLayout()
        layout.setSuspended(true, for: "a")
        layout.forget(session: "a")
        #expect(layout.suspended == nil)
    }

    @Test("旧的 layout.json 里没这一格，照样解得开")
    func decodesOldLayout() throws {
        let old = Data(#"{"folders":[],"priority":{},"placement":{},"order":{}}"#.utf8)
        let layout = try JSONDecoder().decode(SidebarLayout.self, from: old)
        #expect(layout.suspended == nil)
        #expect(!layout.isSuspended("a"))
    }

    @Test("没挂起过的时候，写出去的文件里根本没有这个键")
    func absentWhenUnused() throws {
        let json = try String(decoding: JSONEncoder().encode(SidebarLayout()), as: UTF8.self)
        #expect(!json.contains("suspended"))
    }


    private func tree(_ layout: SidebarLayout, _ filter: SessionFilter) -> [TreeNode] {
        Tree.build(
            layout: layout, sessions: [session("on"), session("off")], filter: filter
        )
    }

    @Test("默认什么都不藏 —— 挂起先是一枚看得见的记号")
    func visibleByDefault() {
        var layout = SidebarLayout()
        layout.setSuspended(true, for: "on")
        #expect(Set(tree(layout, SessionFilter()).map(\.id)) == ["s:on", "s:off"])
        #expect(tree(layout, SessionFilter()).map(\.id) == tree(SidebarLayout(), SessionFilter()).map(\.id))
    }

    @Test("「藏起挂起的」把它收走 —— 这一条就是这根轴存在的理由")
    func hideSuspended() {
        var layout = SidebarLayout()
        layout.setSuspended(true, for: "on")
        var f = SessionFilter()
        f.hideSuspended = true
        #expect(tree(layout, f).map(\.id) == ["s:off"])
    }

    @Test("「只看挂起」用来把搁下的捡回来")
    func onlySuspended() {
        var layout = SidebarLayout()
        layout.setSuspended(true, for: "on")
        var f = SessionFilter()
        f.onlySuspended = true
        #expect(tree(layout, f).map(\.id) == ["s:on"])
    }

    @Test("两条都开就是「既藏起来又只看它」，那本来就该空")
    func bothAtOnceIsEmpty() {
        var layout = SidebarLayout()
        layout.setSuspended(true, for: "on")
        var f = SessionFilter()
        f.hideSuspended = true
        f.onlySuspended = true
        #expect(tree(layout, f).isEmpty)
    }

    @Test("挂起和优先级是两根轴，互不干涉")
    func independentFromPriority() {
        var layout = SidebarLayout()
        layout.setSuspended(true, for: "on")
        layout.setPriority(.high, for: "on")
        #expect(layout.priorityOf("on") == .high)
        #expect(layout.isSuspended("on"))

        var f = SessionFilter()
        f.onlyPriority = .high
        #expect(tree(layout, f).map(\.id) == ["s:on"])

        f.hideSuspended = true
        #expect(tree(layout, f).isEmpty)
    }


    @Test("这两条都会裁结构 —— 和标签那条正相反")
    func narrowsResults() {
        var f = SessionFilter()
        f.hideSuspended = true
        #expect(f.isActive)
        #expect(f.narrowsResults)

        var g = SessionFilter()
        g.onlySuspended = true
        #expect(g.isActive)
        #expect(g.narrowsResults)
    }
}
