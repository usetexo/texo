import Foundation
import Testing
@testable import TexoCore

@Suite("Independent delegated sessions")
struct SessionHierarchyTests {
    private func agent(_ id: String, parent: String? = nil, archived: Bool = false) -> Session {
        var value = Session(id: id, kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: "/task/\(id)", env: [], login: true),
            title: id, renamed: false, contentTitle: nil, task: nil, foreground: nil,
            state: .idle, liveness: .restorable, createdAt: 0, parent: parent, agent: nil)
        value.archived = archived
        return value
    }
    @Test func nestedTabsExpandOnceAndKeepIndependentDirectories() {
        let main = agent("main"), child = agent("child", parent: "main"), nested = agent("nested", parent: "child")
        let sessions = [main, child, nested]
        let children = SessionHierarchy.children(in: sessions)
        let nodes = Tree.build(layout: SidebarLayout(), sessions: sessions, documents: children)
        let rows = Tree.rows(nodes, documents: children)
        #expect(rows.map(\.id) == ["s:main", "s:child", "s:nested"])
        #expect(rows.map(\.depth) == [0, 1, 2])
        #expect(Set(rows.map(\.id)).count == 3)
        #expect(child.directory != main.directory)
    }
    @Test func explicitCollapseSurvivesNewChildrenAndCanBeReopened() {
        let main = agent("main"), child = agent("child", parent: "main")
        var sessions = [main, child]
        var choice = ["main": false]
        func rows() -> [String] {
            let children = SessionHierarchy.children(in: sessions)
            return Tree.rows(Tree.build(layout: SidebarLayout(), sessions: sessions, documents: children),
                documents: children, documentExpansion: choice).map(\.id)
        }
        #expect(rows() == ["s:main"])
        sessions.append(agent("new", parent: "main"))
        #expect(rows() == ["s:main"])
        choice["main"] = true
        #expect(rows() == ["s:main", "s:child", "s:new"])
        // UI choices are not persisted; a fresh client uses the default again.
        choice = [:]
        #expect(rows() == ["s:main", "s:child", "s:new"])
    }
    @Test func nestedCollapseOnlyHidesItsOwnDescendants() {
        let sessions = [agent("main"), agent("child", parent: "main"),
            agent("nested", parent: "child"), agent("sibling", parent: "main")]
        let children = SessionHierarchy.children(in: sessions)
        let nodes = Tree.build(layout: SidebarLayout(), sessions: sessions, documents: children)
        #expect(Tree.rows(nodes, documents: children, documentExpansion: ["child": false]).map(\.id)
            == ["s:main", "s:child", "s:sibling"])
        #expect(Tree.rows(nodes, documents: children, documentExpansion: ["main": false]).map(\.id)
            == ["s:main"])
    }
    @Test func movedRemoteChildAppearsAsAFolderBranchWithItsOwnChildren() throws {
        let origin = RemoteOrigin(name: "worker", socket: "/tmp/unused")
        let main = agent("main")
        let child = agent("child", parent: "local/main").tagged(origin: origin)
        let nested = agent("nested", parent: "child").tagged(origin: origin)
        let sameFolder = agent("same-folder", parent: "nested").tagged(origin: origin)
        let sessions = [main, child, nested, sameFolder]
        var layout = SidebarLayout()
        layout.folders = [.init(id: "pm", name: "PM")]
        layout.placement = [child.id: "pm", sameFolder.id: "pm"]

        let children = SessionHierarchy.children(in: sessions, layout: layout)
        let nodes = Tree.build(layout: layout, sessions: sessions, documents: children)
        let rows = Tree.rows(nodes, documents: children, documentExpansion: [main.id: false])
        let pm = try #require(nodes.first { $0.id == "f:pm" })
        let childRow = try #require(rows.first { $0.id == "s:worker/child" })
        #expect(pm.children.map(\.id) == ["s:worker/child"])
        #expect(childRow.depth == 1)
        #expect(childRow.sessionAncestors.isEmpty)
        #expect(children[main.id] == nil)
        #expect(children[child.id]?.map(\.id) == [nested.id])
        #expect(children[nested.id]?.map(\.id) == [sameFolder.id])
        #expect(child.parentSessionID == main.id)
    }
    @Test func sameOrMissingFolderKeepsTheChildUnderItsParent() {
        let main = agent("main")
        let sibling = agent("sibling", parent: main.id)
        let missingFolder = agent("missing", parent: main.id)
        let sessions = [main, sibling, missingFolder]
        var layout = SidebarLayout()
        layout.folders = [.init(id: "pm", name: "PM")]
        layout.placement = [main.id: "pm", sibling.id: "pm", missingFolder.id: "deleted"]

        let children = SessionHierarchy.children(in: sessions, layout: layout)
        let rows = Tree.rows(Tree.build(layout: layout, sessions: sessions, documents: children), documents: children)
        #expect(rows.map(\.id) == ["f:pm", "s:main", "s:missing", "s:sibling"])
        #expect(rows.map(\.depth) == [0, 1, 2, 2])
    }
    @Test func defaultRespondsToFirstChildWithoutChangingDocumentOnlyDefault() {
        let main = agent("main")
        let document = Session(id: "doc", kind: .web(url: "https://example.com", profile: nil, onHost: false),
            title: "doc", renamed: false, contentTitle: nil, task: nil, foreground: nil,
            state: .idle, liveness: .restorable, createdAt: 0, parent: main.id, agent: nil)
        let nodes: [TreeNode] = [.session(main)]
        #expect(Tree.rows(nodes).map(\.id) == ["s:main"])
        #expect(Tree.rows(nodes, documents: ["main": [document]]).map(\.id) == ["s:main"])
        let children = [document, agent("child", parent: "main")]
        #expect(Tree.rows(nodes, documents: ["main": children]).map(\.id) == ["s:main", "s:doc", "s:child"])
        #expect(Tree.rows(nodes, documents: ["main": children], documentExpansion: ["main": false]).map(\.id)
            == ["s:main"])
    }
    @Test func hiddenMissingAndCyclicParentsNeverHideLiveWork() {
        let sessions = [agent("a", parent: "b"), agent("b", parent: "a"),
                        agent("orphan", parent: "missing"), agent("archived", archived: true), agent("live", parent: "archived")]
        let children = SessionHierarchy.children(in: sessions)
        #expect(children.isEmpty)
        let rows = Tree.rows(Tree.build(layout: SidebarLayout(), sessions: sessions, documents: children))
        #expect(Set(rows.map(\.id)) == ["s:a", "s:b", "s:orphan", "s:live"])
    }
    @Test func parentSurvivesPlacementEncodingAndRemoteIdentity() throws {
        let request = BrokerRequest.createSession(command: ["texo-agent", "--stdio"], cwd: "/task", title: nil,
            stream: true, parent: "main").withCreationPlacement(.init(workspace: "w", folder: "g"))
        let object = request.json(seq: 1)
        #expect(object["parent"] as? String == "main")
        #expect(agent("child", parent: "local/main").parentSessionID == "main")
        let origin = RemoteOrigin(name: "worker", socket: "/tmp/unused")
        #expect(agent("child", parent: "main").tagged(origin: origin).parentSessionID == "worker/main")
        #expect(agent("child", parent: "other/main").tagged(origin: origin).parentSessionID == "other/main")
    }

    @Test func subagentsAppearUnderParentLikeSubsessionsWithGuidesAndCollapse() throws {
        let main = agent("main")
        let subsession = agent("child", parent: "main")
        let taskRunning = try #require(AgentBackgroundTask([
            "id": "conv-1",
            "state": "running",
            "title": "Codebase Researcher",
            "prompt": "Inspect tree layout",
            "last_message": "正在使用 read_file"
        ]))
        let taskDone = try #require(AgentBackgroundTask([
            "id": "conv-2",
            "state": "completed",
            "title": "Test Verifier",
            "prompt": "Run unit tests",
            "last_message": "All tests passed"
        ]))
        let children = SessionHierarchy.children(in: [main, subsession])
        let nodes = Tree.build(layout: SidebarLayout(), sessions: [main, subsession], documents: children)

        // Default expanded when subagents exist (even without subsessions)
        let onlySubagents = Tree.projectingSessionGuides(
            Tree.rows([.session(main)], subagents: ["main": [taskDone, taskRunning]])
        )
        #expect(onlySubagents.map(\.id) == ["s:main", "a:main:conv-1", "a:main:conv-2"])
        #expect(onlySubagents.map(\.depth) == [0, 1, 1])
        #expect(onlySubagents[0].sessionGuides == [.init(depth: 0, connection: .start)])
        #expect(onlySubagents[1].sessionGuides == [.init(depth: 0, connection: .branch)])
        #expect(onlySubagents[2].sessionGuides == [.init(depth: 0, connection: .last)])

        // Coexistence with subsessions shares the same continuous hierarchy trunk
        let mixed = Tree.projectingSessionGuides(
            Tree.rows(nodes, documents: children, subagents: ["main": [taskRunning]])
        )
        #expect(mixed.map(\.id) == ["s:main", "s:child", "a:main:conv-1"])
        #expect(mixed[1].sessionGuides == [.init(depth: 0, connection: .branch)])
        #expect(mixed[2].sessionGuides == [.init(depth: 0, connection: .last)])

        // Explicit collapse hides both subsessions and subagents
        let collapsed = Tree.rows(nodes, documents: children, documentExpansion: ["main": false],
                                  subagents: ["main": [taskRunning]])
        #expect(collapsed.map(\.id) == ["s:main"])
    }

    private func web(_ id: String, parent: String? = nil, archived: Bool = false) -> Session {
        var value = Session(id: id, kind: .web(url: "https://example.invalid/\(id)", profile: nil, onHost: false),
            title: id, renamed: false, contentTitle: nil, task: nil, foreground: nil,
            state: .idle, liveness: .restorable, createdAt: 0, parent: parent, agent: nil)
        value.archived = archived
        return value
    }

    @Test func attachedDescendantsCollectsNestedSubsessionsAndSavedDocsWithoutDetachedBranches() {
        let main = agent("main")
        let child = agent("child", parent: main.id)
        let unplaced = agent("unplaced", parent: child.id)
        let grandchild = agent("grandchild", parent: unplaced.id)
        let doc = web("doc", parent: main.id)
        let childDoc = web("child-doc", parent: child.id)
        let detached = agent("detached", parent: main.id)
        let detachedGrandchild = agent("detached-grandchild", parent: detached.id)
        let detachedDoc = web("detached-doc", parent: main.id)
        let archivedChild = agent("archived-child", parent: main.id, archived: true)
        let cycA = agent("cyc-a", parent: "cyc-b")
        let cycB = agent("cyc-b", parent: "cyc-a")
        let sessions = [main, child, unplaced, grandchild, doc, childDoc, detached, detachedGrandchild, detachedDoc, archivedChild, cycA, cycB]
        var layout = SidebarLayout()
        layout.addFolder(name: "本周", id: "week")
        layout.addFolder(name: "其他", id: "other")
        layout.placement = [
            main.id: "week",
            child.id: "week",
            grandchild.id: "week",
            doc.id: "week",
            detached.id: "other",
            detachedGrandchild.id: "other",
            detachedDoc.id: "other",
        ]

        let descendants = SessionHierarchy.attachedDescendants(of: main.id, in: sessions, layout: layout)
        #expect(descendants.map(\.id) == [child.id, unplaced.id, grandchild.id, childDoc.id, doc.id])
        #expect(SessionHierarchy.attachedDescendants(of: detached.id, in: sessions, layout: layout).map(\.id) == [detachedGrandchild.id])
        #expect(SessionHierarchy.attachedDescendants(of: cycA.id, in: sessions, layout: layout).isEmpty)
    }

    @Test func moveWithDescendantsKeepsSubsessionsNestedAcrossFolderRootAndScratchMoves() {
        let main = agent("main")
        let child = agent("child", parent: main.id)
        let siblingChild = agent("sibling-child", parent: main.id)
        let grandchild = agent("grandchild", parent: child.id)
        let doc = web("doc", parent: main.id)
        let detached = agent("detached", parent: main.id)
        let peer = agent("peer")
        let sessions = [main, child, siblingChild, grandchild, doc, detached, peer]
        let ordered = sessions.map(\.id)

        var layout = SidebarLayout()
        layout.addFolder(name: "本周", id: "week")
        layout.addFolder(name: "LOOP", id: "loop")
        layout.addFolder(name: "其他", id: "other")
        layout.placement = [
            main.id: "week",
            child.id: "week",
            siblingChild.id: "week",
            grandchild.id: "week",
            doc.id: "week",
            peer.id: "week",
            detached.id: "other",
        ]

        // 1. Move parent from week -> loop
        let toLoopDescendants = SessionHierarchy.attachedDescendants(of: main.id, in: sessions, layout: layout).map(\.id)
        let movedToLoop = layout.moveWithDescendants(
            main.id, kind: .session, to: "loop", index: 0,
            sessions: ordered, attachedDescendants: toLoopDescendants
        )
        #expect(Set(movedToLoop) == Set([main.id, child.id, siblingChild.id, grandchild.id, doc.id]))
        for id in [main.id, child.id, siblingChild.id, grandchild.id, doc.id] {
            #expect(layout.placement[id] == "loop")
        }
        #expect(layout.placement[detached.id] == "other")
        #expect(layout.placement[peer.id] == "week")
        let loopChildren = SessionHierarchy.children(in: sessions, layout: layout)
        let loopRows = Tree.rows(Tree.build(layout: layout, sessions: sessions, documents: loopChildren), documents: loopChildren)
        let loopSlice = loopRows.drop(while: { $0.id != "f:loop" }).prefix(5)
        #expect(loopSlice.map(\.id) == ["f:loop", "s:main", "s:child", "s:grandchild", "s:sibling-child"])
        #expect(loopSlice.map(\.depth) == [0, 1, 2, 3, 2])

        // 2. Move parent from loop -> root (nil)
        let toRootDescendants = SessionHierarchy.attachedDescendants(of: main.id, in: sessions, layout: layout).map(\.id)
        _ = layout.moveWithDescendants(
            main.id, kind: .session, to: nil, index: 0,
            sessions: ordered, attachedDescendants: toRootDescendants
        )
        for id in [main.id, child.id, siblingChild.id, grandchild.id, doc.id] {
            #expect(layout.placement[id] == nil)
            #expect(!layout.isTemporary(id))
        }
        let rootChildren = SessionHierarchy.children(in: sessions, layout: layout)
        #expect(rootChildren[main.id]?.map(\.id) == [child.id, siblingChild.id])
        #expect(rootChildren[child.id]?.map(\.id) == [grandchild.id])

        // 3. Move parent from root permanent -> Scratch (temporary: true) and back
        let toScratchDescendants = SessionHierarchy.attachedDescendants(of: main.id, in: sessions, layout: layout).map(\.id)
        _ = layout.moveWithDescendants(
            main.id, kind: .session, to: nil, index: 0,
            sessions: ordered, attachedDescendants: toScratchDescendants, temporary: true
        )
        for id in [main.id, child.id, siblingChild.id, grandchild.id, doc.id] {
            #expect(layout.placement[id] == nil)
            #expect(layout.isTemporary(id))
        }
        let fromScratchDescendants = SessionHierarchy.attachedDescendants(of: main.id, in: sessions, layout: layout).map(\.id)
        _ = layout.moveWithDescendants(
            main.id, kind: .session, to: nil, index: 0,
            sessions: ordered, attachedDescendants: fromScratchDescendants, temporary: false
        )
        for id in [main.id, child.id, siblingChild.id, grandchild.id, doc.id] {
            #expect(layout.placement[id] == nil)
            #expect(!layout.isTemporary(id))
        }

        // 4. Move parent from root -> week and reorder within week
        let toWeekDescendants = SessionHierarchy.attachedDescendants(of: main.id, in: sessions, layout: layout).map(\.id)
        _ = layout.moveWithDescendants(
            main.id, kind: .session, to: "week", index: 0,
            sessions: ordered, attachedDescendants: toWeekDescendants
        )
        let reorderMoved = layout.moveWithDescendants(
            main.id, kind: .session, to: "week", index: 1,
            sessions: ordered, attachedDescendants: toWeekDescendants
        )
        #expect(reorderMoved == [main.id])
        #expect(SessionHierarchy.children(in: sessions, layout: layout)[main.id]?.map(\.id) == [child.id, siblingChild.id])

        // 5. Move only child out of week -> other: brings grandchild, leaves main and siblingChild in week
        let childBranch = SessionHierarchy.attachedDescendants(of: child.id, in: sessions, layout: layout).map(\.id)
        let movedBranch = layout.moveWithDescendants(
            child.id, kind: .session, to: "other", index: 0,
            sessions: ordered, attachedDescendants: childBranch
        )
        #expect(movedBranch == [child.id, grandchild.id])
        #expect(layout.placement[child.id] == "other")
        #expect(layout.placement[grandchild.id] == "other")
        #expect(layout.placement[main.id] == "week")
        #expect(layout.placement[siblingChild.id] == "week")
        let afterSplit = SessionHierarchy.children(in: sessions, layout: layout)
        #expect(afterSplit[main.id]?.map(\.id) == [siblingChild.id])
        #expect(afterSplit[child.id]?.map(\.id) == [grandchild.id])
    }

    @Test func archivableSubsessionsOrdersBottomUpAndExcludesDocsTUIHelpersAndDetached() {
        let origin = RemoteOrigin(name: "worker", socket: "/tmp/unused")
        let main = agent("main")
        let child1 = agent("child-1", parent: main.id)
        let grandchild = agent("grandchild", parent: child1.id)
        let remoteChild = agent("remote-child", parent: "local/main").tagged(origin: origin)
        let doc = web("doc", parent: main.id)
        let detached = agent("detached", parent: main.id)
        let archived = agent("archived", parent: main.id, archived: true)
        let tuiHelper = Session(
            id: "tui-helper",
            kind: .terminal(command: ["texo", "claude-tmux-app", "--attach", main.id], cwd: "/task", env: [], login: false),
            title: "tui", renamed: false, contentTitle: nil, task: nil, foreground: nil,
            state: .idle, liveness: .restorable, createdAt: 0, parent: main.id, agent: nil
        )
        let cycA = agent("cyc-a", parent: "cyc-b")
        let cycB = agent("cyc-b", parent: "cyc-a")
        let sessions = [main, child1, grandchild, remoteChild, doc, detached, archived, tuiHelper, cycA, cycB]

        var layout = SidebarLayout()
        layout.addFolder(name: "Week", id: "week")
        layout.addFolder(name: "Other", id: "other")
        layout.placement = [main.id: "week", child1.id: "week", detached.id: "other"]

        let preOrder = SessionHierarchy.attachedSubsessions(of: main.id, in: sessions, layout: layout)
        #expect(preOrder.map(\.id) == [child1.id, grandchild.id, remoteChild.id])

        let bottomUp = SessionHierarchy.archivableSubsessionsBottomUp(of: main.id, in: sessions, layout: layout)
        #expect(bottomUp.map(\.id) == [grandchild.id, child1.id, remoteChild.id])

        #expect(SessionHierarchy.archivableSubsessionsBottomUp(of: cycA.id, in: sessions, layout: layout).isEmpty)
    }
}
