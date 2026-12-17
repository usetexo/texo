import AppKit
import Foundation
import Testing
@testable import TexoCore
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct ArchiveWithChildrenTests {
    private let remote = RemoteOrigin(name: "worker", socket: "/tmp/offline-archive-children.sock")

    private func remoteAgent(
        _ id: String,
        parent: String? = nil,
        state: SessionState = .idle,
        createdAt: UInt64 = 1,
        archived: Bool = false
    ) -> Session {
        var session = Session(
            id: id,
            kind: .agentStream(command: ["texo-agent", "--stdio"], cwd: "/task/\(id)", env: [], login: true),
            title: id,
            renamed: false,
            contentTitle: nil,
            task: nil,
            foreground: nil,
            state: state,
            liveness: .restorable,
            createdAt: createdAt,
            parent: parent,
            agent: nil
        )
        session.archived = archived
        return session.tagged(origin: remote)
    }

    private func waitUntil(timeoutSeconds: Double = 5, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    private func makeModel(prefix: String = String(UUID().uuidString.prefix(8))) throws -> (
        model: WorkspaceModel,
        parent: Session,
        child1: Session,
        grandchild: Session,
        child2: Session,
        detached: Session,
        archivedChild: Session
    ) {
        let parent = remoteAgent("\(prefix)-p1", state: .idle, createdAt: 10)
        let child1 = remoteAgent("\(prefix)-c1", parent: "\(prefix)-p1", state: .busy(what: "running"), createdAt: 20)
        let grandchild = remoteAgent("\(prefix)-g1", parent: "\(prefix)-c1", state: .idle, createdAt: 25)
        let child2 = remoteAgent("\(prefix)-c2", parent: "\(prefix)-p1", state: .idle, createdAt: 30)
        let detached = remoteAgent("\(prefix)-d1", parent: "\(prefix)-p1", state: .idle, createdAt: 35)
        let archivedChild = remoteAgent("\(prefix)-a1", parent: "\(prefix)-p1", state: .exited(code: 0), createdAt: 40, archived: true)

        var layout = SidebarLayout()
        layout.addFolder(name: "Week", id: "week")
        layout.addFolder(name: "Other", id: "other")
        layout.placement = [
            parent.id: "week",
            child1.id: "week",
            grandchild.id: "week",
            child2.id: "week",
            detached.id: "other",
        ]
        let ws = Workspace(
            id: "ws-main",
            name: "Main",
            layout: layout,
            members: [parent.id, child1.id, grandchild.id, child2.id, detached.id]
        )
        let seed = Workspaces(list: [ws], currentID: "ws-main")
        try #require(WorkspacesStore.save(seed.businessCache))
        try #require(SidebarViewStateStore.save(.init(layout: WorkspaceLocalViewState(seed))))

        let model = WorkspaceModel(initialWorkspaces: { WorkspacesStore.load() })
        model.ignoreSyncedWorkspaceLayoutForProbe = true
        model.ingestForProbe([parent, child1, grandchild, child2, detached, archivedChild])
        return (model, parent, child1, grandchild, child2, detached, archivedChild)
    }

    @Test func idleParentWithChildrenOpensConfirmationAndDefaultsOptionOff() throws {
        let f = try makeModel()
        defer { f.model.stop() }

        f.model.requestArchive(f.parent)
        let confirmation = try #require(f.model.sessionConfirmation)
        #expect(confirmation.action == .archive)
        #expect(confirmation.session.id == f.parent.id)
        #expect(confirmation.childSessions.map(\.id) == [f.child1.id, f.grandchild.id, f.child2.id])
        #expect(confirmation.archiveChildren == false)
        #expect(confirmation.runningChildCount == 1)
        #expect(confirmation.isDestructive == false)

        var toggled = confirmation
        toggled.archiveChildren = true
        #expect(toggled.isDestructive == true)

        toggled.childrenWithUncommittedCount = 1
        #expect(toggled.confirmLabel == L10n.tr("Archive anyway"))
    }

    @Test func confirmWithoutArchiveChildrenKeepsChildrenActive() async throws {
        let f = try makeModel()
        defer { f.model.stop() }

        f.model.requestArchive(f.parent)
        let confirmation = try #require(f.model.sessionConfirmation)
        #expect(confirmation.archiveChildren == false)
        f.model.confirmSessionAction()

        let parentArchived = await waitUntil {
            f.model.session(withID: f.parent.id)?.archived == true
        }
        #expect(parentArchived)
        #expect(f.model.session(withID: f.child1.id)?.archived == false)
        #expect(f.model.session(withID: f.grandchild.id)?.archived == false)
        #expect(f.model.session(withID: f.child2.id)?.archived == false)
        #expect(f.model.session(withID: f.detached.id)?.archived == false)
        #expect(await f.model.flushWorkspaceWrites())
    }

    @Test func confirmWithArchiveChildrenArchivesSubtreeAndUndoRestoresAll() async throws {
        let f = try makeModel()
        defer { f.model.stop() }

        f.model.requestArchive(f.parent)
        f.model.sessionConfirmation?.archiveChildren = true
        f.model.confirmSessionAction()

        let allArchived = await waitUntil {
            f.model.session(withID: f.parent.id)?.archived == true
                && f.model.session(withID: f.child1.id)?.archived == true
                && f.model.session(withID: f.grandchild.id)?.archived == true
                && f.model.session(withID: f.child2.id)?.archived == true
        }
        #expect(allArchived)
        #expect(f.model.session(withID: f.detached.id)?.archived == false)
        let notice = try #require(f.model.undoNotice)
        #expect(notice.message.contains("3"))

        f.model.performUndo()
        let allRestored = await waitUntil {
            f.model.session(withID: f.parent.id)?.archived == false
                && f.model.session(withID: f.child1.id)?.archived == false
                && f.model.session(withID: f.grandchild.id)?.archived == false
                && f.model.session(withID: f.child2.id)?.archived == false
        }
        #expect(allRestored)
        #expect(await f.model.flushWorkspaceWrites())
    }

    @Test func leafIdleSessionStillArchivesImmediatelyWithoutConfirmation() async throws {
        let f = try makeModel()
        defer { f.model.stop() }

        f.model.requestArchive(f.child2)
        #expect(f.model.sessionConfirmation == nil)
        let archived = await waitUntil {
            f.model.session(withID: f.child2.id)?.archived == true
        }
        #expect(archived)
        #expect(await f.model.flushWorkspaceWrites())
    }

    private func web(_ id: String, parent: String) -> Session {
        Session(id: id, kind: .web(url: "about:blank", profile: nil, onHost: false),
            title: id, renamed: false, contentTitle: nil, task: nil, foreground: nil,
            state: .idle, liveness: .restorable, createdAt: 1, parent: parent, agent: nil)
    }

    @Test func nestedPagesAreOptionalAndNotCountedAsAgents() async throws {
        let f = try makeModel()
        defer { f.model.stop() }
        let page = web("nested-web", parent: f.grandchild.id)
        let excluded = web("detached-web", parent: f.detached.id)
        let old = web("old-web", parent: f.archivedChild.id)
        f.model.ingestForProbe([page, excluded, old])
        f.model.requestArchive(f.parent)
        let pending = try #require(f.model.sessionConfirmation)
        #expect(pending.pages.saved.map(\.id) == [page.id])
        #expect(pending.documents.isEmpty)
        #expect(!pending.releasePages)
        #expect(pending.childSessions.count == 3)
        #expect(pending.runningChildCount == 1)
        f.model.sessionConfirmation?.archiveChildren = true
        f.model.confirmSessionAction()
        #expect(await waitUntil { f.model.session(withID: f.parent.id)?.archived == true })
        #expect(f.model.session(withID: page.id)?.archived == false)
        #expect(await f.model.flushWorkspaceWrites())
    }

    @Test func webOptionIsIndependentAndDisablesMovingReleasedDocuments() throws {
        let f = try makeModel()
        defer { f.model.stop() }
        let direct = web("direct", parent: f.parent.id)
        f.model.ingestForProbe([direct, web("nested", parent: f.child1.id)])
        f.model.requestArchive(f.parent)
        var pending = try #require(f.model.sessionConfirmation)
        #expect(pending.pages.count == 2)
        #expect(pending.documents.map(\.id) == [direct.id])
        pending.pages.agentTabs = [f.child1.id: ["temporary"]]
        let extra = try #require(ArchiveConfirmationExtraView(pending: pending,
            onToggleReleasePages: { pending.releasePages = $0 }))
        let checkbox = try #require(extra.descendants(NSButton.self).first {
            $0.accessibilityIdentifier() == "confirm-sheet-release-pages"
        })
        let move = try #require(extra.descendants(NativeCustomButton.self).first {
            $0.accessibilityIdentifier() == "confirm-sheet-document-destination"
        })
        #expect(checkbox.state == .off && move.isEnabled)
        checkbox.performClick(nil)
        #expect(pending.releasePages && !pending.archiveChildren && pending.isDestructive)
        #expect(!move.isEnabled)
        let late = web("new", parent: f.parent.id)
        let offered = pending.selectedPages(stillAttached: [direct, late])
        #expect(offered.saved.map(\.id) == [direct.id])
        #expect(offered.agentTabs.isEmpty)
        checkbox.performClick(nil)
        #expect(!pending.releasePages && move.isEnabled)
    }

    @Test func archiveBroadcastRetiresOnlyTheArchivedPage() throws {
        let f = try makeModel()
        defer { f.model.stop() }
        let page = web("retire", parent: f.child1.id)
        let other = web("keep", parent: f.detached.id)
        f.model.ingestForProbe([page, other])
        let pane = WebPane(session: page)
        let sibling = WebPane(session: other)
        f.model.paneCoordinator.web[page.id] = pane
        f.model.paneCoordinator.web[other.id] = sibling
        var archived = page
        archived.archived = true
        f.model.updateForProbe(archived)
        #expect(pane.profileRetired && pane.chromiumView == nil)
        f.model.prepareWebPane(for: page)
        #expect(f.model.webPane(for: page) == nil)
        #expect(f.model.webPane(for: other) === sibling && !sibling.profileRetired)
    }

    @Test func pureAppKitExtraViewTogglesCheckboxAndUpdatesConfirmButton() throws {
        let f = try makeModel()
        defer { f.model.stop() }

        f.model.requestArchive(f.parent)
        var pending = try #require(f.model.sessionConfirmation)
        pending.childrenWithUncommittedCount = 1

        var sheetRef: ConfirmSheetContentView?
        var toggledStates: [Bool] = []
        let extra = try #require(ArchiveConfirmationExtraView(
            pending: pending,
            onToggleArchiveChildren: { on in
                toggledStates.append(on)
                pending.archiveChildren = on
                sheetRef?.updateConfirm(action: pending.confirmLabel, destructive: pending.isDestructive)
            }
        ))
        let sheet = ConfirmSheetContentView(
            title: pending.title,
            message: pending.message,
            action: pending.confirmLabel,
            destructive: pending.isDestructive,
            extra: extra,
            onCancel: {},
            onConfirm: {}
        )
        sheetRef = sheet

        let checkbox = try #require(extra.descendants(NSButton.self).first {
            $0.accessibilityIdentifier() == "confirm-sheet-archive-children"
        })
        let confirmButton = try #require(sheet.descendants(NativeCustomButton.self).first {
            $0.accessibilityIdentifier() == "confirm-sheet-action"
        })
        #expect(checkbox.state == .off)
        #expect(confirmButton.titleText == WorkspaceModel.SessionAction.archive.buttonLabel)

        checkbox.performClick(nil)
        #expect(toggledStates == [true])
        #expect(checkbox.state == .on)
        #expect(confirmButton.titleText == L10n.tr("Archive anyway"))
    }
}
