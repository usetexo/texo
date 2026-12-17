import Foundation
import Testing

@testable import TexoCore

@Suite("侧边栏布局与树")
struct TreeTests {
    private func session(
        _ id: String,
        created: UInt64 = 0,
        title: String? = nil,
        renamed: Bool = false,
        contentTitle: String? = nil,
        task: String? = nil,
        foreground: String? = nil,
        state: SessionState = .idle,
        archived: Bool = false,
        kind: SessionKind = .terminal(command: ["zsh"], cwd: "/tmp", env: [], login: false)
    ) -> Session {
        var session = Session(
            id: id,
            kind: kind,
            title: title ?? id, renamed: renamed, contentTitle: contentTitle,
            task: task, foreground: foreground, state: state, liveness: .restorable,
            createdAt: created, parent: nil, agent: nil
        )
        session.archived = archived
        return session
    }

    private func layoutWith(_ build: (inout SidebarLayout) -> Void) -> SidebarLayout {
        var l = SidebarLayout()
        build(&l)
        return l
    }

    @Test("Agent 子文档跟随父行，网页筛选和搜索不会藏掉资料")
    func agentDocumentsFollowTheirParent() {
        let agent = session("agent", kind: .agentStream(
            command: ["texo", "claude-app"], cwd: "/tmp", env: [], login: false))
        var document = session("doc", kind: .web(url: "https://example.com/doc", profile: nil, onHost: false))
        document.parent = agent.id
        let documents = [agent.id: [document]]
        let nodes = Tree.build(layout: SidebarLayout(), sessions: [agent, document], documents: documents)
        #expect(nodes.map(\.id) == ["s:agent"])
        #expect(Tree.rows(nodes, documents: documents).map(\.id) == ["s:agent"])
        let rows = Tree.rows(nodes, documents: documents, documentExpansion: [agent.id: true])
        #expect(rows.map(\.id) == ["s:agent", "s:doc"])
        #expect(rows.map(\.depth) == [0, 1])

        var agentsOnly = SessionFilter()
        agentsOnly.onlyAgents = true
        let agentDocuments = documents.mapValues { documents in
            documents.filter {
                agentsOnly.matches($0, priority: .none, tags: [], suspended: false)
            }
        }
        #expect(Tree.rows(Tree.build(layout: SidebarLayout(), sessions: [agent, document],
            filter: agentsOnly, documents: agentDocuments), documents: agentDocuments,
            documentExpansion: [agent.id: true]).map(\.id) == ["s:agent"])

        var webOnly = SessionFilter()
        webOnly.onlyWeb = true
        let webNodes = Tree.build(layout: SidebarLayout(), sessions: [agent, document],
            filter: webOnly, documents: documents)
        #expect(Tree.rows(webNodes, documents: documents).map(\.id) == ["s:doc"])
        #expect(Tree.rows(webNodes, documents: documents).map(\.depth) == [0])
    }


    @Test("没归置过的会话待在根级")
    func unfiledSessionsStayAtRoot() {
        let tree = Tree.build(layout: SidebarLayout(), sessions: [session("a"), session("b")])
        #expect(tree.map(\.id) == ["s:a", "s:b"])
    }

    @Test("归档默认隐藏，打开开关才出现")
    func archivedSessionsStayOutOfTheWorkingSet() {
        let sessions = [session("live"), session("old", archived: true)]
        #expect(Tree.build(layout: SidebarLayout(), sessions: sessions).map(\.id) == ["s:live"])

        var filter = SessionFilter()
        filter.showArchived = true
        #expect(
            Tree.build(layout: SidebarLayout(), sessions: sessions, filter: filter).map(\.id)
                == ["s:live", "s:old"]
        )
    }

    @Test("嵌套的文件夹拼成树，会话落进各自的文件夹")
    func nesting() {
        let layout = layoutWith {
            $0.addFolder(name: "工作", id: "w")
            $0.addFolder(name: "子", parent: "w", id: "sub")
            $0.placement["a"] = "sub"
        }
        let tree = Tree.build(layout: layout, sessions: [session("a")])
        guard case let .folder(root, rootChildren) = tree[0] else { return }
        #expect(root.name == "工作")
        guard case let .folder(_, subChildren) = rootChildren[0] else { return }
        #expect(subChildren.map(\.id) == ["s:a"])
    }

    @Test("同级里文件夹排在会话前面")
    func foldersBeforeSessions() {
        let layout = layoutWith {
            $0.addFolder(name: "f", id: "f")
        }
        let tree = Tree.build(layout: layout, sessions: [session("a")])
        #expect(tree.map(\.id) == ["f:f", "s:a"])
    }

    @Test("放在已经不存在的文件夹里的会话被提回根级")
    func sessionsInVanishedFoldersSurface() {
        var layout = SidebarLayout()
        layout.placement["a"] = "gone"
        #expect(Tree.build(layout: layout, sessions: [session("a")]).map(\.id) == ["s:a"])
    }

    @Test("布局文件被改出环时既不挂死，东西也还看得见")
    func cyclesAreSurvivable() {
        var layout = SidebarLayout()
        layout.folders = [
            .init(id: "a", name: "a", parent: "b"),
            .init(id: "b", name: "b", parent: "a"),
        ]
        let ids = Set(flatten(Tree.build(layout: layout, sessions: [])).map(\.id))
        #expect(ids == ["f:a", "f:b"])
    }


    @Test("折叠的文件夹不展开子节点，但自己那行还在")
    func collapsedFoldersHideChildren() {
        var layout = layoutWith {
            $0.addFolder(name: "f", id: "f")
            $0.placement["a"] = "f"
        }
        let sessions = [session("a")]

        var rows = Tree.rows(Tree.build(layout: layout, sessions: sessions))
        #expect(rows.map(\.id) == ["f:f", "s:a"])

        layout.toggleCollapsed("f")
        rows = Tree.rows(Tree.build(layout: layout, sessions: sessions))
        #expect(rows.map(\.id) == ["f:f"], "折叠后只剩文件夹那一行")
    }

    @Test("行带着缩进层级")
    func rowsCarryDepth() {
        let layout = layoutWith {
            $0.addFolder(name: "a", id: "a")
            $0.addFolder(name: "b", parent: "a", id: "b")
            $0.placement["s"] = "b"
        }
        let rows = Tree.rows(Tree.build(layout: layout, sessions: [session("s")]))
        #expect(rows.map(\.depth) == [0, 1, 2])
    }


    @Test("展开的会话，改动过的文件挂在它下面一层")
    func expandedSessionShowsChanges() {
        let layout = layoutWith { $0.addFolder(name: "f", id: "f"); $0.placement["a"] = "f" }
        let tree = Tree.build(layout: layout, sessions: [session("a")])
        let changes = ["a": [
            FileChange(path: "src/app.rs", status: .modified),
            FileChange(path: "notes.md", status: .untracked),
        ]]

        let collapsed = Tree.rows(tree, changes: changes)
        #expect(collapsed.map(\.id) == ["f:f", "s:a"], "没展开就只有会话那一行")

        let rows = Tree.rows(tree, expanded: ["a"], changes: changes)
        #expect(rows.map(\.id) == ["f:f", "s:a", "c:a::src/app.rs", "c:a::notes.md"])
        #expect(rows.map(\.depth) == [0, 1, 2, 2])
    }

    @Test("展开了但一个改动都没有：只留会话那一行，不留一层空的")
    func expandedWithoutChanges() {
        let layout = layoutWith { _ in }
        let tree = Tree.build(layout: layout, sessions: [session("a")])
        let rows = Tree.rows(tree, expanded: ["a"], changes: [:])
        #expect(rows.map(\.id) == ["s:a"])
    }

    @Test("同一个仓库两个会话都展开，两边的行各认各的会话")
    func changeRowsAreScopedToTheirSession() {
        let layout = layoutWith { _ in }
        let tree = Tree.build(layout: layout, sessions: [session("a"), session("b")])
        let file = [FileChange(path: "src/app.rs", status: .modified)]
        let rows = Tree.rows(
            tree, expanded: ["a", "b"], changes: ["a": file, "b": file]
        )
        #expect(Set(rows.map(\.id)).count == rows.count, "行 id 不重复")
        #expect(rows.map(\.id).contains("c:a::src/app.rs"))
        #expect(rows.map(\.id).contains("c:b::src/app.rs"))
    }

    @Test("一个会话同时改了原目录和 .work 副本里的同一个文件：两行 id 不能一样")
    func changeRowsAreScopedToTheirRepo() {
        //
        let layout = layoutWith { _ in }
        let tree = Tree.build(layout: layout, sessions: [session("a")])
        let changes = ["a": [
            FileChange(path: "app/Sources/TexoApp/WebPane.swift", status: .modified,
                       repoRoot: "/Users/x/proton/deck/coai-context"),
            FileChange(path: "app/Sources/TexoApp/WebPane.swift", status: .modified,
                       repoRoot: "/Users/x/proton/deck/.work/fix/coai-context"),
        ]]

        let rows = Tree.rows(tree, expanded: ["a"], changes: changes)
        #expect(rows.count == 3, "会话那一行 + 两个仓库各一行")
        #expect(Set(rows.map(\.id)).count == rows.count, "行 id 不重复")
    }


    @Test("显示名：手动改过的名字压过一切")
    func renamedWins() {
        let s = session("a", title: "我的", renamed: true, contentTitle: "npm run dev",
                        task: "改登录页", foreground: "node")
        #expect(s.displayName == "我的")
    }

    @Test("显示名：没改过时，任务 > 程序标题 > 前台进程 > 命令")
    func automaticNamePrecedence() {
        #expect(session("a", title: "zsh", contentTitle: "Claude Code",
                        task: "整理今日的热门新闻", foreground: "claude")
            .displayName == "整理今日的热门新闻")
        #expect(session("a", title: "zsh", contentTitle: "Claude Code", foreground: "claude")
            .displayName == "Claude Code")
        #expect(session("a", title: "zsh", foreground: "claude").displayName == "claude")
        #expect(session("a", title: "zsh").displayName == "zsh")
    }


    @Test("按优先级排：高的在前，同级保持手动顺序")
    func sortsByPriority() {
        var layout = SidebarLayout()
        for (i, id) in ["a", "b", "c", "d"].enumerated() { layout.order[id] = i }
        layout.setPriority(.high, for: "c")
        layout.setPriority(.low, for: "a")

        let ids = Tree.build(
            layout: layout,
            sessions: ["a", "b", "c", "d"].map { session($0) },
            sort: .priority
        ).map(\.id)
        #expect(ids == ["s:c", "s:b", "s:d", "s:a"])
    }

    @Test("没标过优先级的排在「低」上面")
    func unsetOutranksLow() {
        var layout = SidebarLayout()
        layout.order = ["low": 0, "unset": 1]
        layout.setPriority(.low, for: "low")
        #expect(Tree.build(layout: layout, sessions: [session("low"), session("unset")], sort: .priority)
            .map(\.id) == ["s:unset", "s:low"])
    }

    @Test("按最近排：新建的在前")
    func sortsByRecent() {
        let sessions = [session("old", created: 1), session("new", created: 9)]
        #expect(Tree.build(layout: SidebarLayout(), sessions: sessions, sort: .recent)
            .map(\.id) == ["s:new", "s:old"])
    }

    @Test("按名字排用的是显示名，不是原始 title")
    func sortsByDisplayName() {
        let sessions = [
            session("a", title: "zzz", contentTitle: "aaa"),
            session("b", title: "aaa", contentTitle: "zzz"),
        ]
        #expect(Tree.build(layout: SidebarLayout(), sessions: sessions, sort: .name)
            .map(\.id) == ["s:a", "s:b"])
    }

    @Test("文件夹也跟着排序模式排")
    func foldersFollowSort() {
        let layout = layoutWith {
            $0.addFolder(name: "z", id: "z")
            $0.addFolder(name: "a", id: "a")
        }
        #expect(Tree.build(layout: layout, sessions: [], sort: .manual).map(\.id) == ["f:z", "f:a"])
        #expect(Tree.build(layout: layout, sessions: [], sort: .name).map(\.id) == ["f:a", "f:z"])
    }


    @Test("按关键词过滤，匹配的是显示名")
    func filtersByText() {
        var filter = SessionFilter()
        filter.text = "登录"
        let sessions = [session("a", contentTitle: "改登录页"), session("b", contentTitle: "跑测试")]
        #expect(Tree.build(layout: SidebarLayout(), sessions: sessions, filter: filter)
            .map(\.id) == ["s:a"])
    }

    @Test("只看在等我的")
    func filtersByAttention() {
        var filter = SessionFilter()
        filter.onlyAttention = true
        let sessions = [
            session("idle"),
            session("waiting", foreground: "claude", state: .waiting(why: "要不要继续")),
            session("busy", state: .busy(what: nil)),
            session("shell-waiting", state: .waiting(why: "查看结果")),
            session("shell-exited", state: .exited(code: -1)),
        ]
        #expect(Tree.build(layout: SidebarLayout(), sessions: sessions, filter: filter)
            .map(\.id) == ["s:waiting"])
    }

    @Test("只看「高」")
    func filtersByHighPriority() {
        var layout = SidebarLayout()
        layout.setPriority(.high, for: "marked")
        var filter = SessionFilter()
        filter.onlyPriority = .high
        let sessions = [session("marked"), session("plain")]
        #expect(Tree.build(layout: layout, sessions: sessions, filter: filter)
            .map(\.id) == ["s:marked"])
    }

    @Test("只看「低」")
    func filtersByLowPriority() {
        var layout = SidebarLayout()
        layout.setPriority(.low, for: "parked")
        layout.setPriority(.high, for: "later")
        var filter = SessionFilter()
        filter.onlyPriority = .low
        let sessions = [session("parked"), session("later"), session("plain")]
        #expect(Tree.build(layout: layout, sessions: sessions, filter: filter)
            .map(\.id) == ["s:parked"])
    }

    @Test("优先级和「在等我的」是两回事")
    func priorityIsNotAttention() {
        var layout = SidebarLayout()
        layout.setPriority(.high, for: "idle")
        var filter = SessionFilter()
        filter.onlyPriority = .high
        let sessions = [session("idle"), session("waiting", state: .waiting(why: "批权限"))]
        #expect(Tree.build(layout: layout, sessions: sessions, filter: filter)
            .map(\.id) == ["s:idle"])
    }

    @Test("只看 agent 认的是此刻在跑的程序")
    func filtersByAgent() {
        var filter = SessionFilter()
        filter.onlyAgents = true
        let sessions = [session("plain"), session("agent", foreground: "claude")]
        #expect(Tree.build(layout: SidebarLayout(), sessions: sessions, filter: filter)
            .map(\.id) == ["s:agent"])
    }

    @Test("只看网页保留嵌套网页，隐藏终端、Agent、文件与空分组")
    func filtersByWeb() {
        let web = session("web", kind: .web(url: "https://example.com", profile: nil))
        let file = session("file", kind: .file(path: "/tmp"))
        let sessions = [web, file, session("shell"), session("agent", foreground: "codex")]
        let layout = layoutWith {
            $0.addFolder(name: "项目", id: "project")
            $0.addFolder(name: "文档", parent: "project", id: "docs")
            $0.addFolder(name: "终端", id: "terminals")
            $0.placement["web"] = "docs"
            $0.placement["agent"] = "terminals"
        }
        var filter = SessionFilter()
        filter.onlyWeb = true
        let tree = Tree.build(layout: layout, sessions: sessions, filter: filter)
        #expect(filter.isActive && filter.narrowsResults)
        #expect(tree.map(\.id) == ["f:project"])
        #expect(tree.first?.children.map(\.id) == ["f:docs"])
        #expect(tree.first?.children.first?.children.map(\.id) == ["s:web"])

        filter.text = "no-match"
        #expect(Tree.build(layout: layout, sessions: sessions, filter: filter).isEmpty)
        filter.text = ""
        filter.onlyWeb = false
        #expect(!filter.isActive && !filter.narrowsResults)
        #expect(Tree.build(layout: layout, sessions: sessions, filter: filter)
            == Tree.build(layout: layout, sessions: sessions))
    }

    @Test("网页和 Agent 类型筛选直接互切，再次点击恢复全部类型")
    func sessionTypeFiltersAreExclusive() {
        var filter = SessionFilter()
        filter.onlyAgents = true
        filter.onlyWeb.toggle()
        #expect(filter.onlyWeb && !filter.onlyAgents)
        filter.onlyAgents.toggle()
        #expect(filter.onlyAgents && !filter.onlyWeb)
        filter.onlyAgents.toggle()
        #expect(!filter.onlyAgents && !filter.onlyWeb && !filter.isActive)
    }

    @Test("过滤时整棵子树都空了的文件夹收起来")
    func filteringHidesEmptyFolders() {
        let layout = layoutWith {
            $0.addFolder(name: "有", id: "hit")
            $0.addFolder(name: "空", id: "miss")
            $0.placement["a"] = "hit"
            $0.placement["b"] = "miss"
        }
        var filter = SessionFilter()
        filter.text = "a"
        #expect(Tree.build(layout: layout, sessions: [session("a"), session("b")], filter: filter)
            .map(\.id) == ["f:hit"])
    }

    @Test("不过滤时空文件夹要留着")
    func emptyFoldersSurviveWithoutFilter() {
        let layout = layoutWith { $0.addFolder(name: "空", id: "f") }
        #expect(Tree.build(layout: layout, sessions: []).map(\.id) == ["f:f"])
    }


    @Test("拖文件夹换上级")
    func moveFolderReparents() {
        var layout = layoutWith {
            $0.addFolder(name: "a", id: "a")
            $0.addFolder(name: "b", id: "b")
        }
        let moved = layout.move("b", kind: .folder, to: "a", index: 0)
        #expect(moved)
        #expect(layout.children(of: nil).map(\.id) == ["a"])
        #expect(layout.children(of: "a").map(\.id) == ["b"])
    }

    @Test("同级重排后 order 是密的")
    func reorderStaysDense() {
        var layout = layoutWith {
            $0.addFolder(name: "a", id: "a")
            $0.addFolder(name: "b", id: "b")
            $0.addFolder(name: "c", id: "c")
        }
        let moved = layout.move("a", kind: .folder, to: nil, index: 2)
        #expect(moved)
        #expect(layout.children(of: nil).map(\.id) == ["b", "c", "a"])
        #expect(layout.children(of: nil).map(\.order) == [0, 1, 2])
    }

    @Test("不能把文件夹拖进它自己的子孙里")
    func cyclesAreRefused() {
        var layout = layoutWith {
            $0.addFolder(name: "a", id: "a")
            $0.addFolder(name: "b", parent: "a", id: "b")
            $0.addFolder(name: "c", parent: "b", id: "c")
        }
        let intoChild = layout.move("a", kind: .folder, to: "b", index: 0)
        let intoGrandchild = layout.move("a", kind: .folder, to: "c", index: 0)
        let intoSelf = layout.move("a", kind: .folder, to: "a", index: 0)
        #expect(!intoChild)
        #expect(!intoGrandchild)
        #expect(!intoSelf)
        #expect(layout.children(of: nil).map(\.id) == ["a"], "拒绝之后树没被改坏")
    }

    @Test("会话可以在文件夹之间拖，也可以拖回根级")
    func moveSessionBetweenContainers() {
        var layout = layoutWith { $0.addFolder(name: "f", id: "f") }
        let all = ["a", "b"]

        layout.move("a", kind: .session, to: "f", index: 0, sessions: all)
        #expect(layout.placement["a"] == "f")

        layout.move("a", kind: .session, to: nil, index: 0, sessions: all)
        #expect(layout.placement["a"] == nil, "拖回根级要把归属清掉，不是存个空字符串")
    }

    @Test("删文件夹连同子树，但里面的会话提回根级不删")
    func removingAFolderKeepsItsSessions() {
        var layout = layoutWith {
            $0.addFolder(name: "a", id: "a")
            $0.addFolder(name: "b", parent: "a", id: "b")
            $0.placement["s1"] = "b"
        }
        layout.removeFolder("a")
        #expect(layout.folders.isEmpty)
        #expect(layout.placement["s1"] == nil, "会话该被提回根级")
    }

    @Test("会话没了要把它的位置信息一起清掉")
    func forgettingSessionsPrunesTheLayout() {
        var layout = SidebarLayout()
        layout.placement["a"] = "f"
        layout.order["a"] = 3
        layout.setPriority(.high, for: "a")
        layout.forget(session: "a")
        #expect(layout.placement.isEmpty && layout.order.isEmpty && layout.priority.isEmpty)
    }

    @Test("设回「无」优先级是删掉条目，不是存个零")
    func clearingPriorityRemovesTheEntry() {
        var layout = SidebarLayout()
        layout.setPriority(.high, for: "a")
        layout.setPriority(.none, for: "a")
        #expect(layout.priority.isEmpty)
        #expect(layout.priorityOf("a") == .none)
    }


    @Test("布局存得下、读得回")
    func layoutRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-layout-test-\(ProcessInfo.processInfo.processIdentifier).json")
        defer { try? FileManager.default.removeItem(at: url) }

        var layout = layoutWith {
            $0.addFolder(name: "工作", id: "w")
            $0.addFolder(name: "子", parent: "w", id: "s")
            $0.placement["sess"] = "s"
        }
        layout.toggleCollapsed("w")

        SidebarLayoutStore.save(layout, to: url)
        #expect(SidebarLayoutStore.load(from: url) == layout)
    }

    @Test("布局文件不存在就是空布局，不是崩")
    func missingLayoutFile() {
        let url = URL(fileURLWithPath: "/tmp/texo-definitely-not-here-9z8y.json")
        #expect(SidebarLayoutStore.load(from: url) == SidebarLayout())
    }

    @Test("旧位置的布局会被搬到新位置")
    func layoutMigratesFromLegacyLocation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-migrate-\(ProcessInfo.processInfo.processIdentifier)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacy = dir.appendingPathComponent("legacy.json")
        let fresh = dir.appendingPathComponent("root/layout.json")

        let layout = layoutWith {
            $0.addFolder(name: "工作", id: "w")
            $0.placement["sess"] = "w"
        }
        SidebarLayoutStore.save(layout, to: legacy)

        #expect(SidebarLayoutStore.migrateIfNeeded(to: fresh, from: legacy))
        #expect(SidebarLayoutStore.load(from: fresh) == layout)
        #expect(FileManager.default.fileExists(atPath: legacy.path))
    }

    @Test("新位置已经有了就不搬，别拿旧的盖掉新的")
    func layoutMigrationDoesNotClobber() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-migrate-keep-\(ProcessInfo.processInfo.processIdentifier)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacy = dir.appendingPathComponent("legacy.json")
        let fresh = dir.appendingPathComponent("layout.json")

        SidebarLayoutStore.save(layoutWith { $0.addFolder(name: "旧", id: "old") }, to: legacy)
        let current = layoutWith { $0.addFolder(name: "新", id: "new") }
        SidebarLayoutStore.save(current, to: fresh)

        #expect(!SidebarLayoutStore.migrateIfNeeded(to: fresh, from: legacy))
        #expect(SidebarLayoutStore.load(from: fresh) == current)
    }

    @Test("旧位置也没有就什么都不做")
    func layoutMigrationWithNothingToMove() {
        let dir = FileManager.default.temporaryDirectory
        let legacy = dir.appendingPathComponent("texo-no-such-legacy-4b7d.json")
        let fresh = dir.appendingPathComponent("texo-no-such-fresh-4b7d.json")
        #expect(!SidebarLayoutStore.migrateIfNeeded(to: fresh, from: legacy))
        #expect(!FileManager.default.fileExists(atPath: fresh.path))
    }


    @Test("拖拽载荷带类型前缀，各种 id 才分得开")
    func dragPayloadRoundTrip() {
        #expect(DragPayload(text: DragPayload.folder("f2x8m4").text) == .folder("f2x8m4"))
        #expect(DragPayload(text: DragPayload.session("a3f9k2").text) == .session("a3f9k2"))
        #expect(DragPayload(text: DragPayload.external("external:codex:a3f9k2").text)
                == .external("external:codex:a3f9k2"))
    }

    @Test("坏的拖拽载荷解成 nil 而不是猜")
    func badPayloads() {
        #expect(DragPayload(text: "") == nil)
        #expect(DragPayload(text: "a3f9k2") == nil, "没前缀就分不出类型，宁可不认")
        #expect(DragPayload(text: "z:a3f9k2") == nil)
        #expect(DragPayload(text: "f:") == nil)
        #expect(DragPayload(text: "s:a:b") == .session("a:b"), "id 里带冒号也不该被切坏")
    }

    @Test("外部 app 会话能归进文件夹 —— 走排版，和会话同一张表")
    func externalSessionPlacement() {
        var layout = SidebarLayout()
        layout.addFolder(name: "项目", id: "project")
        let id = "external:codex:aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        let payload = DragPayload.external(id)

        let plan = layout.plan(move: payload, into: "project", sessions: [])
        layout.move(id, kind: .session, to: plan.container, index: plan.index, sessions: [id])
        #expect(layout.container(of: payload) == "project")

        layout.removeFolder("project")
        #expect(layout.container(of: payload) == nil, "删文件夹只把外部会话提回根级")
    }

    private func flatten(_ nodes: [TreeNode]) -> [TreeNode] {
        nodes.flatMap { [$0] + flatten($0.children) }
    }
}


@Suite("外部 app 的行")
struct ExternalRowTests {
    private func session(_ id: String, created: UInt64 = 0) -> Session {
        Session(
            id: id, kind: .terminal(command: ["zsh"], cwd: "/tmp", env: [], login: false),
            title: id, renamed: false, contentTitle: nil, task: nil, foreground: nil,
            state: .idle, liveness: .restorable, createdAt: created, parent: nil, agent: nil
        )
    }

    private func external(
        _ id: String, title: String? = nil, created: UInt64 = 0, in container: String? = nil
    ) -> ExternalRow {
        ExternalRow(
            id: id, title: title ?? id, createdAt: created, container: container
        )
    }

    @Test("摆进文件夹的外部行和普通会话排在同一条线上，不再整块堆在最上面")
    func mixesInsideAFolder() {
        var layout = SidebarLayout()
        let folder = layout.addFolder(name: "项目", id: "fff")
        layout.placement["a"] = folder
        layout.placement["b"] = folder
        layout.placement["external:claude:x"] = folder
        layout.order = ["a": 0, "external:claude:x": 1, "b": 2]
        layout.mergedContainers = [folder]

        let tree = Tree.build(
            layout: layout, sessions: [session("a"), session("b")],
            externals: [external("external:claude:x", in: folder)]
        )
        #expect(Tree.rows(tree).map(\.id)
            == ["f:fff", "s:a", "x:external:claude:x", "s:b"])
    }

    @Test("明确摆在最外层的外部行，和根级那些 tab 混排")
    func mixesAtRoot() {
        var layout = SidebarLayout()
        layout.rootExternals = ["external:codex:t"]
        layout.order = ["a": 0, "external:codex:t": 1, "b": 2]
        layout.mergedContainers = [SidebarLayout.rootContainerKey]

        let tree = Tree.build(
            layout: layout, sessions: [session("a"), session("b")],
            externals: [external("external:codex:t")]
        )
        #expect(tree.map(\.id) == ["s:a", "x:external:codex:t", "s:b"])
    }

    @Test("容器没了的外部行不画 —— 侧栏底部那块 APP 分组会接住它")
    func unknownContainerIsDropped() {
        let tree = Tree.build(
            layout: SidebarLayout(), sessions: [],
            externals: [external("external:claude:x", in: "没这只文件夹")]
        )
        #expect(tree.isEmpty)
    }

    @Test("跟着当前排序模式走：按名字排时外部行不另开一段")
    func followsSortMode() {
        let tree = Tree.build(
            layout: SidebarLayout(), sessions: [session("a-first"), session("z-last")],
            externals: [external("external:claude:m", title: "m-middle")],
            sort: .name
        )
        #expect(tree.map(\.id) == ["s:a-first", "x:external:claude:m", "s:z-last"])
    }

    @Test("「最近」按创建时间和会话比，不另有一套")
    func recencyIsOneScale() {
        let tree = Tree.build(
            layout: SidebarLayout(),
            sessions: [session("old", created: 10), session("new", created: 30)],
            externals: [external("external:claude:mid", created: 20)],
            sort: .recent
        )
        #expect(tree.map(\.id) == ["s:new", "x:external:claude:mid", "s:old"])
    }

    @Test("收起来的容器里那些外部行，照样算「进了树」")
    func collapsedContainerStillCountsAsPlaced() {
        var layout = SidebarLayout()
        let folder = layout.addFolder(name: "等我", id: "fff")
        layout.placement["external:claude:x"] = folder
        let externals = [external("external:claude:x", in: folder)]

        layout.toggleCollapsed(folder)
        let tree = Tree.build(layout: layout, sessions: [], externals: externals)
        #expect(Tree.rows(tree).map(\.id) == ["f:fff"])
        #expect(Tree.externalIDs(in: tree) == ["external:claude:x"])
    }

    @Test("容器被裁掉的那条不算「进了树」—— 分组要接住它")
    func droppedExternalIsNotPlaced() {
        let tree = Tree.build(
            layout: SidebarLayout(), sessions: [],
            externals: [external("external:claude:x", in: "没这只文件夹")]
        )
        #expect(Tree.externalIDs(in: tree).isEmpty)
    }

    @Test("归置过没有：摆进容器算，摆到最外层也算，没碰过的不算")
    func arrangedBookkeeping() {
        var layout = SidebarLayout()
        #expect(!layout.isArranged(external: "external:claude:x"))

        layout.arrange(external: "external:claude:x", atRoot: true)
        #expect(layout.isArranged(external: "external:claude:x"))
        #expect(layout.rootExternals == ["external:claude:x"])

        layout.placement["external:claude:x"] = "fff"
        layout.arrange(external: "external:claude:x", atRoot: false)
        #expect(layout.rootExternals == nil)
        #expect(layout.isArranged(external: "external:claude:x"))

        layout.unarrange(external: "external:claude:x")
        #expect(!layout.isArranged(external: "external:claude:x"))
        #expect(layout.placement["external:claude:x"] == nil)
    }

    @Test("删掉文件夹，里面的外部行提到最外层，不是悄悄退回 APP 分组")
    func removingAFolderKeepsExternalsOnTheTree() {
        var layout = SidebarLayout()
        let folder = layout.addFolder(name: "项目", id: "fff")
        layout.placement["external:claude:x"] = folder
        layout.placement["s1"] = folder

        let displaced = layout.removeFolder(folder)
        #expect(Set(displaced) == ["external:claude:x", "s1"])
        layout.arrange(external: "external:claude:x", atRoot: true)
        #expect(layout.isArranged(external: "external:claude:x"))
    }
}
