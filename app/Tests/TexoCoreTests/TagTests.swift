import Foundation
import Testing

@testable import TexoCore

///
@Suite("标签")
struct TagTests {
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

    private func filter(_ tags: Set<String>) -> SessionFilter {
        var f = SessionFilter()
        f.tags = tags
        return f
    }


    @Test("打上、摘掉，空集合不在文件里留空壳")
    func toggling() {
        var layout = SidebarLayout()
        layout.toggleTag("今天", for: "a")
        #expect(layout.tags(of: "a") == ["今天"])

        layout.toggleTag("线上", for: "a")
        #expect(layout.tags(of: "a") == ["今天", "线上"])

        layout.toggleTag("今天", for: "a")
        #expect(layout.tags(of: "a") == ["线上"])

        layout.toggleTag("线上", for: "a")
        #expect(layout.tags(of: "a").isEmpty)
        #expect(layout.tags == nil)
    }

    @Test("两头的空白掐掉，只有空白的一律不当回事")
    func normalization() {
        var layout = SidebarLayout()
        layout.addTags(["  今天  "], to: "a")
        #expect(layout.tags(of: "a") == ["今天"])

        layout.addTags(["   ", ""], to: "b")
        #expect(layout.tags(of: "b").isEmpty)
    }

    @Test("大小写不折 —— 落盘的东西折过一次就折不回来")
    func caseIsPreserved() {
        var layout = SidebarLayout()
        layout.addTags(["API"], to: "a")
        layout.addTags(["api"], to: "b")
        #expect(layout.allTags.count == 2)
    }

    @Test("摘掉一个标签就是从所有会话身上摘掉，它自己跟着没")
    func forgettingATag() {
        var layout = SidebarLayout()
        layout.addTags(["今天", "线上"], to: "a")
        layout.addTags(["今天"], to: "b")

        layout.forgetTag("今天")
        #expect(layout.tags(of: "a") == ["线上"])
        #expect(layout.tags(of: "b").isEmpty)
        #expect(layout.allTags == ["线上"])
    }

    @Test("会话没了，它的标签一起清掉")
    func forgetSessionClearsTags() {
        var layout = SidebarLayout()
        layout.addTags(["今天"], to: "a")
        layout.forget(session: "a")
        #expect(layout.tags == nil)
    }


    @Test("同名标签共用颜色，重载后保留，默认灰色可恢复")
    func colorsPersist() throws {
        var layout = SidebarLayout()
        layout.addTags(["今天"], to: "a")
        layout.addTags(["今天", "线上"], to: "b")
        layout.setTagColor(.blue, for: "  今天  ")
        let restored = try JSONDecoder().decode(SidebarLayout.self, from: JSONEncoder().encode(layout))
        #expect(restored.colors(for: restored.tags(of: "a")) == ["今天": .blue])
        #expect(restored.colors(for: restored.tags(of: "b")) == ["今天": .blue])
        layout.setTagColor(nil, for: "今天")
        #expect(layout.tagColors == nil)
        #expect(layout.tags(of: "a") == ["今天"])
        #expect(layout.tags(of: "b") == ["今天", "线上"])
    }

    @Test("旧布局与未知颜色可读，删除标签清颜色，不把颜色定义当空标签")
    func colorCompatibility() throws {
        var layout = SidebarLayout()
        layout.addTags(["今天"], to: "a")
        let oldData = try JSONEncoder().encode(layout)
        #expect(try JSONDecoder().decode(SidebarLayout.self, from: oldData).tagColors == nil)
        layout.tagColors = ["今天": "future-color"]
        let restored = try JSONDecoder().decode(SidebarLayout.self, from: JSONEncoder().encode(layout))
        #expect(restored.tagColor("今天") == nil)
        #expect(restored.tags(of: "a") == ["今天"])
        #expect(restored.tagColors?["今天"] == "future-color")
        layout.setTagColor(.red, for: "   ")
        #expect(layout.tagColors?.count == 1)
        layout.forgetTag("今天")
        #expect(layout.tagColors == nil)
        layout.setTagColor(.green, for: "再用")
        #expect(layout.allTags.isEmpty)
    }

    @Test("移到工作区保留颜色，目标已有同名颜色时沿用目标")
    func movingWithColors() {
        var layout = SidebarLayout()
        layout.addTags(["今天", "线上"], to: "s1")
        layout.setTagColor(.blue, for: "今天")
        layout.setTagColor(.red, for: "线上")
        var target = SidebarLayout()
        target.addTags(["今天"], to: "s2")
        target.setTagColor(.green, for: "今天")
        var workspaces = Workspaces(list: [
            Workspace(id: "a", name: "A", layout: layout, members: ["s1"]),
            Workspace(id: "b", name: "B", layout: target, members: ["s2"])
        ])
        workspaces.move(session: "s1", to: "b")
        #expect(workspaces["b"]?.layout.colors(for: ["今天", "线上"]) == ["今天": .green, "线上": .red])
        #expect(workspaces["b"]?.layout.tags(of: "s1") == ["今天", "线上"])
    }

    @Test("多选是交集，不是并集")
    func multipleTagsIntersect() {
        var layout = SidebarLayout()
        layout.addTags(["今天", "线上"], to: "both")
        layout.addTags(["今天"], to: "one")

        let tree = Tree.build(
            layout: layout, sessions: [session("both"), session("one")],
            filter: filter(["今天", "线上"])
        )
        #expect(tree.map(\.id) == ["s:both"])
    }

    @Test("没打过标签的会话在标签筛选里不出现")
    func untaggedSessionsAreFilteredOut() {
        var layout = SidebarLayout()
        layout.addTags(["今天"], to: "a")
        let tree = Tree.build(
            layout: layout, sessions: [session("a"), session("b")], filter: filter(["今天"])
        )
        #expect(tree.map(\.id) == ["s:a"])
    }


    @Test("标签筛选不剪空文件夹 —— 结构是坐标，不是被看的东西")
    func foldersSurviveTagFiltering() {
        var layout = SidebarLayout()
        layout.addFolder(name: "命中的", id: "hit")
        layout.addFolder(name: "没命中的", id: "miss")
        layout.addFolder(name: "空的", id: "empty")
        layout.placement["a"] = "hit"
        layout.placement["b"] = "miss"
        layout.addTags(["今天"], to: "a")

        let tree = Tree.build(
            layout: layout, sessions: [session("a"), session("b")], filter: filter(["今天"])
        )
        #expect(tree.map(\.id) == ["f:hit", "f:miss", "f:empty"])

        guard case let .folder(_, hitChildren) = tree[0],
              case let .folder(_, missChildren) = tree[1]
        else { Issue.record("前两行该是文件夹"); return }
        #expect(hitChildren.map(\.id) == ["s:a"])
        #expect(missChildren.isEmpty)
    }

    @Test("搜一个词照旧剪空文件夹 —— 这两条过滤答的不是同一个问题")
    func textFilterStillPrunes() {
        var layout = SidebarLayout()
        layout.addFolder(name: "空的", id: "empty")
        var f = SessionFilter()
        f.text = "找不到的"
        let tree = Tree.build(layout: layout, sessions: [session("a")], filter: f)
        #expect(tree.isEmpty)
    }


    @Test("标签让筛选图标点亮，但不算「会裁结构」那一类")
    func activeButNotNarrowing() {
        let f = filter(["今天"])
        #expect(f.isActive)
        #expect(!f.narrowsResults)
    }
}
