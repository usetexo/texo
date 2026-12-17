import Foundation
import Testing
@testable import TexoCore
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope(), WorkspaceStoreTestScope())
struct SubsessionGroupMoveTests {
    private func agent(_ id: String, parent: String? = nil, createdAt: UInt64 = 1, archived: Bool = false) -> Session {
        var session = Session(
            id: id,
            kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: "/task/\(id)", env: [], login: true),
            title: id,
            renamed: false,
            contentTitle: nil,
            task: nil,
            foreground: nil,
            state: .idle,
            liveness: .restorable,
            createdAt: createdAt,
            parent: parent,
            agent: nil
        )
        session.archived = archived
        return session
    }

    private func web(_ id: String, parent: String? = nil, createdAt: UInt64 = 1) -> Session {
        Session(
            id: id,
            kind: .web(url: "https://example.invalid/\(id)", profile: nil, onHost: false),
            title: id,
            renamed: false,
            contentTitle: nil,
            task: nil,
            foreground: nil,
            state: .idle,
            liveness: .restorable,
            createdAt: createdAt,
            parent: parent,
            agent: nil
        )
    }

    private func makeFixture() throws -> (
        model: WorkspaceModel,
        parent: Session,
        child1: Session,
        child2: Session,
        grandchild: Session,
        doc: Session,
        detached: Session,
        archivedChild: Session
    ) {
        let parent = agent("wf-parent", createdAt: 10)
        let child1 = agent("wf-child-1", parent: parent.id, createdAt: 20)
        let grandchild = agent("wf-grandchild", parent: child1.id, createdAt: 25)
        let child2 = agent("wf-child-2", parent: parent.id, createdAt: 30)
        let doc = web("wf-doc", parent: parent.id, createdAt: 35)
        let detached = agent("wf-detached", parent: parent.id, createdAt: 40)
        let archivedChild = agent("wf-archived", parent: parent.id, createdAt: 50, archived: true)

        var layout = SidebarLayout()
        layout.addFolder(name: "本周", id: "week")
        layout.addFolder(name: "LOOP", id: "loop")
        layout.addFolder(name: "其他", id: "other")
        layout.placement = [
            parent.id: "week",
            child1.id: "week",
            grandchild.id: "week",
            child2.id: "week",
            doc.id: "week",
            detached.id: "other",
        ]
        let mainWS = Workspace(
            id: "ws-main",
            name: "Alpha",
            layout: layout,
            members: [parent.id, child1.id, grandchild.id, child2.id, doc.id, detached.id]
        )
        let otherWS = Workspace(id: "ws-other", name: "Other", layout: SidebarLayout(), members: [])
        let seed = Workspaces(list: [mainWS, otherWS], currentID: "ws-main")
        try #require(WorkspacesStore.save(seed.businessCache))
        try #require(SidebarViewStateStore.save(.init(layout: WorkspaceLocalViewState(seed))))

        let model = WorkspaceModel(initialWorkspaces: { WorkspacesStore.load() })
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.ingestForProbe([parent, child1, grandchild, child2, doc, detached, archivedChild])
        return (model, parent, child1, child2, grandchild, doc, detached, archivedChild)
    }

    private func runCommand(_ model: WorkspaceModel, _ payload: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: payload)
        let reply = await model.applyWorkspaceCommand(data)
        return try #require(JSONSerialization.jsonObject(with: reply) as? [String: Any])
    }

    @Test func draggingParentIntoNewGroupCarriesAttachedSubsessionsAndSavedDocuments() async throws {
        let f = try makeFixture()
        defer { f.model.stop() }
        let loopFolder = try #require(f.model.layout.folder("loop"))

        f.model.drop(.session(f.parent.id), onto: .folder(loopFolder, children: []), slot: .into)

        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.layout.placement[id] == "loop")
        }
        #expect(f.model.layout.placement[f.detached.id] == "other")
        #expect(f.model.layout.placement[f.archivedChild.id] == nil)
        #expect(f.model.workspaces["ws-main"]?.members.contains(f.archivedChild.id) == false)

        let rows = f.model.rows
        let loopStart = try #require(rows.firstIndex { $0.id == "f:loop" })
        let loopSubtree = Array(rows[loopStart...].prefix(6))
        #expect(loopSubtree.map(\.id) == [
            "f:loop",
            "s:\(f.parent.id)",
            "s:\(f.doc.id)",
            "s:\(f.child1.id)",
            "s:\(f.grandchild.id)",
            "s:\(f.child2.id)",
        ])
        #expect(loopSubtree.map(\.depth) == [0, 1, 2, 2, 3, 2])
        #expect(await f.model.flushWorkspaceWrites())
    }

    @Test func moveMenuAndTemporaryMovesCarryAttachedSubsessions() async throws {
        let f = try makeFixture()
        defer { f.model.stop() }

        f.model.move(.session(f.parent.id), intoFolder: "loop")
        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.layout.placement[id] == "loop")
        }
        #expect(f.model.layout.placement[f.detached.id] == "other")

        f.model.move(.session(f.parent.id), intoFolder: nil)
        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.layout.placement[id] == nil)
            #expect(!f.model.layout.isTemporary(id))
        }

        f.model.setTemporary(true, session: f.parent.id)
        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.layout.placement[id] == nil)
            #expect(f.model.layout.isTemporary(id))
        }

        f.model.setTemporary(false, session: f.parent.id)
        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.layout.placement[id] == nil)
            #expect(!f.model.layout.isTemporary(id))
        }
        #expect(await f.model.flushWorkspaceWrites())
    }

    @Test func movingParentToAnotherWorkspaceCarriesAttachedSubsessionsAndClearsDescendantSelection() async throws {
        let f = try makeFixture()
        defer { f.model.stop() }
        f.model.selection = DragPayload.session(f.child1.id).text

        f.model.move(session: f.parent.id, toWorkspace: "ws-other")

        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.workspaces.owner(of: id) == "ws-other")
        }
        #expect(f.model.workspaces.owner(of: f.detached.id) == "ws-main")
        #expect(f.model.workspaces["ws-main"]?.layout.placement[f.detached.id] == "other")
        #expect(f.model.selection == nil)
        #expect(await f.model.flushWorkspaceWrites())
    }

    @Test func droppingParentOntoOwnAttachedDescendantIsNoOp() async throws {
        let f = try makeFixture()
        defer { f.model.stop() }
        let before = f.model.layout

        f.model.drop(.session(f.parent.id), onto: .session(f.child1), slot: .after)

        #expect(f.model.layout == before)
        #expect(await f.model.flushWorkspaceWrites())
    }

    @Test func workspaceCommandsPropagateAttachedSubsessionsAtomically() async throws {
        let f = try makeFixture()
        defer { f.model.stop() }
        try #require(f.model.layoutReliabilityOwnsReplica, "fixture must own its workspace store")

        let manageMove = try await runCommand(f.model, [
            "op": "manage_session",
            "session": f.parent.id,
            "expected_workspace": "ws-main",
            "action": ["kind": "move", "workspace": "ws-main", "folder": "loop"],
        ])
        #expect(manageMove["error"] == nil)
        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.layout.placement[id] == "loop")
        }
        #expect(f.model.layout.placement[f.detached.id] == "other")

        let moveToFolder = try await runCommand(f.model, [
            "op": "move_to_folder",
            "workspace": "ws-main",
            "session": f.parent.id,
            "folder": "week",
        ])
        #expect(moveToFolder["error"] == nil)
        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.layout.placement[id] == "week")
        }

        let setTemp = try await runCommand(f.model, [
            "op": "set_temporary",
            "workspace": "ws-main",
            "session": f.parent.id,
            "temporary": true,
        ])
        #expect(setTemp["error"] == nil)
        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.layout.placement[id] == nil)
            #expect(f.model.layout.isTemporary(id))
        }

        let moveWS = try await runCommand(f.model, [
            "op": "move_to_workspace",
            "session": f.parent.id,
            "from": "ws-main",
            "to": "ws-other",
        ])
        #expect(moveWS["error"] == nil)
        for id in [f.parent.id, f.child1.id, f.grandchild.id, f.child2.id, f.doc.id] {
            #expect(f.model.workspaces.owner(of: id) == "ws-other")
        }
        #expect(f.model.workspaces.owner(of: f.detached.id) == "ws-main")
        #expect(await f.model.flushWorkspaceWrites())
    }
}
