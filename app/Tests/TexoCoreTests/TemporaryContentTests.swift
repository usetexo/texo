import Foundation
import Testing
@testable import TexoCore

@Suite("临时内容")
struct TemporaryContentTests {
    @Test("旧布局保持原样，临时内容与工作区稳定落盘")
    func persistence() throws {
        let old = #"{"folders":[],"priority":{},"placement":{},"order":{}}"#
        var layout = try JSONDecoder().decode(SidebarLayout.self, from: Data(old.utf8))
        #expect(!layout.isTemporary("old"))
        layout.setTemporary(true, for: "b")
        layout.setTemporary(true, for: "a")
        let workspaces = Workspaces(list: [Workspace(id: "w", name: "工作", layout: layout, members: ["old", "a", "b"])])
        let data = try WorkspacesStore.stableJSON(of: workspaces)
        let restored = try JSONDecoder().decode(Workspaces.self, from: data)
        #expect(restored.current.layout.temporary == ["a", "b"])
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let list = try #require(json["list"] as? [[String: Any]])
        let stored = try #require(list.first?["layout"] as? [String: Any])
        #expect(stored["temporary"] as? [String] == ["a", "b"])
    }

    @Test("各排序方式下临时内容都在分组和保留内容下方")
    func ordering() {
        var layout = SidebarLayout()
        layout.addFolder(name: "分组", id: "group")
        layout.setTemporary(true, for: "a")
        layout.order = ["a": 0, "z": 1]
        let sessions = [session("a"), session("z")]
        for sort in SortMode.allCases {
            let tree = Tree.build(layout: layout, sessions: sessions, sort: sort)
            #expect(tree.last?.id == "s:a")
            #expect(tree.contains { $0.id == "f:group" })
            #expect(tree.contains { $0.id == "s:z" })
        }
    }

    @Test("移入分组或保留到根级取消临时状态，删除会话清理记录")
    func moving() {
        var layout = SidebarLayout()
        layout.addFolder(name: "工作", id: "group")
        layout.setTemporary(true, for: "a")
        let movedToGroup = layout.move("a", kind: .session, to: "group", index: 0, sessions: ["a"])
        #expect(movedToGroup)
        #expect(!layout.isTemporary("a"))
        #expect(layout.temporary == nil)
        layout.setTemporary(true, for: "a")
        #expect(layout.placement["a"] == nil)
        let movedToRoot = layout.move("a", kind: .session, to: nil, index: 0, sessions: ["a"])
        #expect(movedToRoot)
        #expect(!layout.isTemporary("a"))
        layout.setTemporary(true, for: "a")
        layout.forget(session: "a")
        #expect(layout.temporary == nil)
    }

    @Test("拖放在一次 Core 命令里选择临时数轴并保持邻居顺序")
    func atomicTemporaryMove() {
        var layout = SidebarLayout()
        layout.addFolder(name: "工作", id: "group")
        layout.setTemporary(true, for: "a")
        layout.setTemporary(true, for: "b")
        layout.order = ["saved": 0, "a": 0, "b": 1]
        let all = ["saved", "a", "b"]
        let siblings = layout.orderedChildren(in: nil, sessions: all)
        let at = siblings.filter { $0.id != "saved" }.firstIndex { $0.id == "a" }! + 1
        let entered = layout.move("saved", kind: .session, to: nil, index: at,
                                  among: siblings, temporary: true)
        #expect(entered)
        #expect(layout.isTemporary("saved"))
        let temporary = layout.orderedChildren(in: nil, sessions: all)
            .filter { layout.isTemporary($0.id) }.map(\.id)
        #expect(temporary == ["a", "saved", "b"])

        // Moving back to saved root after the visible temporary rows clamps to
        // the saved axis; the temporary rows keep their existing order.
        let saved = layout.move("saved", kind: .session, to: nil, index: 99, sessions: all)
        #expect(saved)
        #expect(!layout.isTemporary("saved"))
        #expect(layout.orderedChildren(in: nil, sessions: all)
            .filter { layout.isTemporary($0.id) }.map(\.id) == ["a", "b"])
    }

    @Test("跨工作区移动带上临时属性，源工作区不残留")
    func workspaceMove() {
        var layout = SidebarLayout()
        layout.setTemporary(true, for: "a")
        var workspaces = Workspaces(list: [
            Workspace(id: "one", name: "一", layout: layout, members: ["a"]),
            Workspace(id: "two", name: "二"),
        ])
        workspaces.move(session: "a", to: "two")
        #expect(workspaces["one"]?.layout.temporary == nil)
        #expect(workspaces["two"]?.layout.isTemporary("a") == true)
    }

    @Test("跨 Mac 同步保留临时属性，保留到上方后同步清除")
    func sync() {
        var layout = SidebarLayout()
        layout.setTemporary(true, for: "a")
        var local = Workspaces(list: [Workspace(id: "w", name: "工作", layout: layout, members: ["a"])])
        let one = WorkspaceSyncIdentity(machine: "one")
        let two = WorkspaceSyncIdentity(machine: "two", remoteMachines: ["mac": "one"])
        let remote = WorkspaceSyncProjection(local, identity: one).applying(to: Workspaces(), identity: two)
        #expect(remote["w"]?.layout.isTemporary("mac/a") == true)
        local.updateLayout(of: "w") { $0.setTemporary(false, for: "a") }
        let updated = WorkspaceSyncProjection(local, identity: one).applying(to: remote, identity: two)
        #expect(updated["w"]?.layout.isTemporary("mac/a") == false)
    }

    private func session(_ id: String) -> Session {
        Session(id: id, kind: .web(url: "https://example.com", profile: nil), title: id,
                renamed: false, contentTitle: nil, task: nil, foreground: nil,
                state: .idle, liveness: .restorable, createdAt: 0, parent: nil, agent: nil)
    }
}
