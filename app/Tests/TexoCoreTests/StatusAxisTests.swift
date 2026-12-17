import Foundation
import Testing

@testable import TexoCore

/// See [`SidebarLayout.status`].
///
@Suite("手标的状态")
struct StatusAxisTests {
    private func session(_ id: String, state: SessionState = .idle) -> Session {
        Session(
            id: id, kind: .terminal(command: ["zsh"], cwd: "/tmp", env: [], login: false),
            title: id, renamed: false, contentTitle: nil, task: nil, foreground: nil,
            state: state, liveness: .restorable, createdAt: 0, parent: nil, agent: nil
        )
    }


    @Test("标、改、取消，空表不在文件里留空壳")
    func setAndClear() {
        var layout = SidebarLayout()
        #expect(layout.statusOf("a") == nil)

        layout.setStatus(.doing, for: "a")
        #expect(layout.statusOf("a") == .doing)

        layout.setStatus(.waiting, for: "a")
        #expect(layout.statusOf("a") == .waiting)

        layout.setStatus(nil, for: "a")
        #expect(layout.statusOf("a") == nil)
        #expect(layout.status == nil)
    }

    @Test("「没标过」不是「待办」")
    func unmarkedIsNotTodo() {
        let layout = SidebarLayout()
        #expect(layout.statusOf("a") == nil)
        #expect(layout.statusOf("a") != .todo)
    }

    @Test("点一下推进：没标过的第一下是「在做」，「等」不在链上")
    func advancing() {
        var layout = SidebarLayout()
        layout.advanceStatus("a")
        #expect(layout.statusOf("a") == .doing)

        layout.advanceStatus("a")
        #expect(layout.statusOf("a") == .done)

        layout.advanceStatus("a")
        #expect(layout.statusOf("a") == .todo)

        layout.setStatus(.waiting, for: "b")
        layout.advanceStatus("b")
        #expect(layout.statusOf("b") == .done)
    }

    @Test("旧的 layout.json 里没这一格，照样解得开")
    func decodesOldLayout() throws {
        let old = Data(#"{"folders":[],"priority":{},"placement":{},"order":{}}"#.utf8)
        let layout = try JSONDecoder().decode(SidebarLayout.self, from: old)
        #expect(layout.status == nil)
        #expect(layout.statusOf("a") == nil)
    }

    @Test("文件里有这一版不认识的档位：那一条当没标过，整份布局照样解得开")
    func unknownStatusDoesNotPoisonTheFile() throws {
        let json = Data(#"{"folders":[],"priority":{},"placement":{},"order":{},"status":{"a":"blocked","b":"doing"}}"#.utf8)
        let layout = try JSONDecoder().decode(SidebarLayout.self, from: json)
        #expect(layout.statusOf("a") == nil)
        #expect(layout.statusOf("b") == .doing)
    }

    @Test("没标过的人，文件里根本没有这个键")
    func absentWhenUnused() throws {
        let json = try String(decoding: JSONEncoder().encode(SidebarLayout()), as: UTF8.self)
        #expect(!json.contains("status"))
    }

    @Test("会话没了，它那一格跟着清掉")
    func forgetSessionClearsStatus() {
        var layout = SidebarLayout()
        layout.setStatus(.doing, for: "a")
        layout.forget(session: "a")
        #expect(layout.status == nil)
    }

    @Test("分组删了，它身上那三枚记号跟着清掉；里面的东西自己标的还算数")
    func removingFolderClearsItsOwnMarks() {
        var layout = SidebarLayout()
        layout.folders = [SidebarLayout.Folder(id: "f1", name: "一摊活")]
        layout.setStatus(.doing, for: "f1")
        layout.setPriority(.high, for: "f1")
        layout.setTags(["今天"], for: "f1")
        layout.placement["s1"] = "f1"
        layout.setStatus(.waiting, for: "s1")

        _ = layout.removeFolder("f1")
        #expect(layout.statusOf("f1") == nil)
        #expect(layout.priorityOf("f1") == .none)
        #expect(layout.tags(of: "f1").isEmpty)
        #expect(layout.statusOf("s1") == .waiting)
    }

    @Test("三类行共用同一张表，键撞不了")
    func oneTableForEveryKindOfRow() {
        var layout = SidebarLayout()
        layout.setStatus(.doing, for: "a3f9k2")                       // Session ID with six characters
        layout.setStatus(.waiting, for: "claude:9f8e7d6c")            // External row with a prefixed ID
        layout.setStatus(.done, for: UUID().uuidString)               // Group identified by UUID
        #expect(layout.status?.count == 3)
        #expect(layout.statusOf("a3f9k2") == .doing)
        #expect(layout.statusOf("claude:9f8e7d6c") == .waiting)
    }


    private func tree(_ layout: SidebarLayout, _ filter: SessionFilter) -> [TreeNode] {
        Tree.build(
            layout: layout, sessions: [session("marked"), session("plain")], filter: filter
        )
    }

    @Test("只看某一档：没标过的散行不进任何一档")
    func onlyStatusFiltersLooseSessions() {
        var layout = SidebarLayout()
        layout.setStatus(.waiting, for: "marked")
        var f = SessionFilter()
        f.onlyStatus = .waiting
        #expect(tree(layout, f).map(\.id) == ["s:marked"])

        f.onlyStatus = .doing
        #expect(tree(layout, f).isEmpty)
    }

    @Test("不开这条筛选时，标过的和没标过的一样都在，顺序也不变")
    func markingAloneChangesNothing() {
        var layout = SidebarLayout()
        layout.setStatus(.done, for: "marked")
        #expect(tree(layout, SessionFilter()).map(\.id)
            == tree(SidebarLayout(), SessionFilter()).map(\.id))
    }

    @Test("和程序自己报的那根轴分得开")
    func independentFromSessionState() {
        var layout = SidebarLayout()
        layout.setStatus(.waiting, for: "busy")
        let sessions = [session("busy", state: .busy(what: nil)), session("idle")]

        var byState = SessionFilter()
        byState.onlyAttention = true
        #expect(Tree.build(layout: layout, sessions: sessions, filter: byState).isEmpty)

        var byMark = SessionFilter()
        byMark.onlyStatus = .waiting
        #expect(Tree.build(layout: layout, sessions: sessions, filter: byMark).map(\.id)
            == ["s:busy"])
    }

    @Test("和优先级是两根轴，同时开就是交集")
    func independentFromPriority() {
        var layout = SidebarLayout()
        layout.setStatus(.doing, for: "marked")
        layout.setPriority(.high, for: "marked")
        layout.setPriority(.high, for: "plain")

        var f = SessionFilter()
        f.onlyPriority = .high
        #expect(Set(tree(layout, f).map(\.id)) == ["s:marked", "s:plain"])

        f.onlyStatus = .doing
        #expect(tree(layout, f).map(\.id) == ["s:marked"])
    }


    @Test("会话换工作区：人标的那几样一样不丢")
    func movingASessionCarriesItsMarks() {
        var workspaces = Workspaces()
        let a = workspaces.list[0].id
        let b = workspaces.add(name: "另一摊")
        _ = workspaces.adopt("s1")
        workspaces.updateLayout(of: a) {
            $0.setPriority(.high, for: "s1")
            $0.setTags(["今天"], for: "s1")
            $0.setStatus(.waiting, for: "s1")
            $0.setSuspended(true, for: "s1")
            $0.setNote("等 CI 过了再发", for: "s1", at: 1_000)
        }

        workspaces.move(session: "s1", to: b)

        let moved = workspaces.list.first { $0.id == b }!.layout
        #expect(moved.priorityOf("s1") == .high)
        #expect(moved.tags(of: "s1") == ["今天"])
        #expect(moved.statusOf("s1") == .waiting)
        #expect(moved.isSuspended("s1"))
        #expect(moved.noteText(of: "s1") == "等 CI 过了再发")
        #expect(moved.note(of: "s1")?.at == 1_000)

        let left = workspaces.list.first { $0.id == a }!.layout
        #expect(left.statusOf("s1") == nil)
        #expect(left.priorityOf("s1") == .none)
    }

    @Test("分组换工作区：分组自己那几枚记号跟着走")
    func movingAFolderCarriesItsOwnMarks() {
        var workspaces = Workspaces()
        let a = workspaces.list[0].id
        let b = workspaces.add(name: "另一摊")
        workspaces.updateLayout(of: a) {
            $0.folders = [SidebarLayout.Folder(id: "f1", name: "一摊活")]
            $0.setStatus(.doing, for: "f1")
            $0.setPriority(.high, for: "f1")
            $0.setTags(["今天"], for: "f1")
        }

        workspaces.move(folder: "f1", to: b)

        let moved = workspaces.list.first { $0.id == b }!.layout
        #expect(moved.statusOf("f1") == .doing)
        #expect(moved.priorityOf("f1") == .high)
        #expect(moved.tags(of: "f1") == ["今天"])
        let left = workspaces.list.first { $0.id == a }!.layout
        #expect(left.status == nil)
        #expect(left.tags == nil)
    }
}
