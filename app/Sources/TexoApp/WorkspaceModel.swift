import AppKit
import Combine
import TexoCore
import Foundation
import OSLog
import SwiftUI
import UserNotifications

///
enum BrokerLink: Equatable {
    case connecting
    case connected
    case lost(String)

    var isConnected: Bool { self == .connected }
}

///
///

@MainActor
final class WorkspaceModel: ObservableObject {
    let controlPlaneChanges = PassthroughSubject<Void, Never>()
    private(set) var controlPlaneTasks: [ControlPlaneTask] = []
    private var controlPlaneTasksBySession: [String: ControlPlaneTask] = [:]
    private var controlPlaneTasksLoaded = false
    private var controlPlaneRefreshTask: Task<Void, Never>?

    func openControlPlane(from source: WindowState? = nil, selectingTaskID: String? = nil) {
        guard BuildEdition.current.showsTasksAndApprovals else { return }
        ControlPlaneWindow.show(model: self, from: source ?? activeWindow, selectingTaskID: selectingTaskID)
    }

    func openCreateControlPlaneTask(
        folder: String? = nil,
        initialTitle: String? = nil,
        initialPrompt: String? = nil,
        from source: WindowState? = nil
    ) {
        guard BuildEdition.current.showsTasksAndApprovals else { return }
        ControlPlaneWindow.presentCreateSheet(
            model: self,
            from: source ?? activeWindow,
            folder: folder,
            initialTitle: initialTitle,
            initialPrompt: initialPrompt
        )
    }

    func controlPlaneClient() -> ControlPlaneClient {
        ControlPlaneClient { [weak self] request in
            guard let client = await self?.client else { throw ControlPlaneError.unavailable(L10n.tr("Core is disconnected. Connect and refresh.")) }
            return try await client.request(request, timeout: 20)
        }
    }

    func ensureControlPlaneTasksLoaded() {
        guard !controlPlaneTasksLoaded else { return }
        controlPlaneTasksLoaded = true
        refreshControlPlaneTasks()
    }

    func refreshControlPlaneTasks() {
        guard BuildEdition.current.showsTasksAndApprovals else { return }
        controlPlaneRefreshTask?.cancel()
        controlPlaneRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let cpClient: ControlPlaneClient = self.brokerLink.isConnected
                ? self.controlPlaneClient()
                : .localReadOnly(root: Paths.root())
            do {
                let fetched = try await cpClient.listTasks()
                guard !Task.isCancelled else { return }
                self.applyControlPlaneTasks(fetched)
            } catch {
                // Older Cores or offline uninitialized DBs stay silently empty without polling.
            }
        }
    }

    func applyControlPlaneTasks(_ tasks: [ControlPlaneTask]) {
        guard tasks != controlPlaneTasks else { return }
        controlPlaneTasks = tasks
        controlPlaneTasksBySession = ControlPlaneSidebarProjection.activeTaskBySession(from: tasks)

        // If a window is viewing an unattached task that has now bound to a live session, follow it smoothly.
        for host in windows + [defaultWindow] {
            guard let taskID = ControlPlaneSidebarProjection.taskID(from: host.selection),
                  let task = tasks.first(where: { $0.entityId == taskID }) else { continue }
            if let sid = task.sessionId, let live = session(withID: sid), !live.archived {
                open(live, in: host)
            } else if !ControlPlaneSidebarProjection.isActive(task.status) {
                select(nil, in: host)
            }
        }

        sidebarChanges.send()
        compositionChanges.send()
    }

    func controlPlaneTask(for sessionID: String) -> ControlPlaneTask? {
        ensureControlPlaneTasksLoaded()
        return controlPlaneTasksBySession[sessionID]
    }

    func controlPlaneTask(withID id: String) -> ControlPlaneTask? {
        ensureControlPlaneTasksLoaded()
        return controlPlaneTasks.first { $0.entityId == id }
    }

    func selectedControlPlaneTask(in window: WindowState) -> ControlPlaneTask? {
        guard let taskID = ControlPlaneSidebarProjection.taskID(from: window.selection) else { return nil }
        return controlPlaneTask(withID: taskID)
    }

    func selectControlPlaneTask(_ id: String, in window: WindowState) {
        window.focusedColumn = .left
        select(ControlPlaneSidebarProjection.selectionID(for: id), in: window)
    }

    func unattachedControlPlaneTasks(in workspace: String, visibleSessionIDs: Set<String>) -> [ControlPlaneTask] {
        ensureControlPlaneTasksLoaded()
        return ControlPlaneSidebarProjection.unattachedTasks(
            in: workspace,
            from: controlPlaneTasks,
            visibleSessionIDs: visibleSessionIDs
        )
    }

    func approveControlPlaneTask(_ task: ControlPlaneTask, archiveLinkedSession: Bool, in window: WindowState? = nil) {
        let requestID = UUID().uuidString.lowercased()
        let taskID = task.entityId
        let linkedSessionID = task.sessionId
        let targetWindow = window ?? activeWindow
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.controlPlaneClient().approveTask(requestId: requestID, id: taskID)
                self.controlPlaneChanges.send()
                self.refreshControlPlaneTasks()
                if archiveLinkedSession, let sid = linkedSessionID,
                   let linked = self.session(withID: sid), !linked.archived {
                    _ = await self.archiveOfferingUndo(linked)
                } else if ControlPlaneSidebarProjection.taskID(from: targetWindow.selection) == taskID {
                    self.select(nil, in: targetWindow)
                }
            } catch {
                self.fail(L10n.tr("Could not approve the task: %@", error.localizedDescription), source: "cp-approve:\(taskID)")
            }
        }
    }

    func rejectControlPlaneTask(_ task: ControlPlaneTask, note: String) {
        let requestID = UUID().uuidString.lowercased()
        let taskID = task.entityId
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.controlPlaneClient().rejectTask(requestId: requestID, id: taskID, note: note)
                self.controlPlaneChanges.send()
                self.refreshControlPlaneTasks()
            } catch {
                self.fail(L10n.tr("Could not return the task for changes: %@", error.localizedDescription), source: "cp-reject:\(taskID)")
            }
        }
    }

    func cancelControlPlaneTask(_ task: ControlPlaneTask) {
        let requestID = UUID().uuidString.lowercased()
        let taskID = task.entityId
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.controlPlaneClient().cancelTask(requestId: requestID, id: taskID)
                self.controlPlaneChanges.send()
                self.refreshControlPlaneTasks()
            } catch {
                self.fail(L10n.tr("Could not cancel the task: %@", error.localizedDescription), source: "cp-cancel:\(taskID)")
            }
        }
    }

    func triggerControlPlaneDispatchTick() {
        let requestID = UUID().uuidString.lowercased()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.controlPlaneClient().dispatchTick(requestId: requestID)
                self.controlPlaneChanges.send()
                self.refreshControlPlaneTasks()
            } catch {
                self.fail(L10n.tr("Could not trigger dispatch: %@", error.localizedDescription), source: "cp-tick")
            }
        }
    }

    func selectSession(_ id: String, in source: WindowState? = nil) {
        guard let session = session(withID: id) else { return }
        let target = source ?? activeWindow
        if let workspace = workspaces.owner(of: id), workspace != workspaceID(of: target) {
            switchTo(workspace: workspace, in: target)
        }
        open(session, in: target)
    }

    lazy var quotaModel = SharedQuotaModel(workspace: self)
    lazy var scheduledTasksModel = ScheduledTasksModel()
    lazy var scheduledTasksPresentation = ScheduledTasksViewModel(model: scheduledTasksModel)
    private var scheduledTasksLoadedOnce = false

    func loopTask(for sessionID: String) -> ScheduledTaskRow? {
        if !scheduledTasksLoadedOnce {
            scheduledTasksLoadedOnce = true
            Task { await scheduledTasksPresentation.refresh() }
        }
        let matching = scheduledTasksPresentation.loopRows.filter {
            $0.lastSession == sessionID && !$0.completed
        }
        return matching.first(where: \.enabled) ?? matching.first
    }

    func openScheduledTasks(from source: WindowState? = nil) {
        ScheduledTasksWindow.show(model: self, from: source ?? activeWindow)
    }

    //

    func openFleetQuota() {
        FleetQuotaWindow.show(model: self)
    }

    lazy var attentionInbox = AttentionInboxPanelController()

    func toggleAttentionInbox() {
        attentionInbox.toggle(model: self)
    }

    func showCommandPalette() {
        let folder = selection.flatMap { layout.placement[$0] }
        omnibar.show(model: self, in: folder, creation: .web, palette: true)
    }

    func openSettingsWindow() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        guard let index = appMenu.items.firstIndex(where: { (item: NSMenuItem) -> Bool in
            item.keyEquivalent == "," && item.keyEquivalentModifierMask.contains(.command)
        }) else { return }
        appMenu.performActionForItem(at: index)
    }


    ///
    func newDocument(in folder: String? = nil) {
        let directory = DocumentFiles.directory()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = DocumentFiles.uniqueURL(in: directory, base: L10n.tr("Untitled"))
            try Data().write(to: url, options: .withoutOverwriting)
            let target = folder ?? focusedFolder
            Task { await openFileSession(at: url.path, in: target) }
        } catch {
            fail(L10n.tr("Could not create document: %@", error.localizedDescription), source: "new-document")
        }
    }

    func openTextFileAsTab(in folder: String?, directory: String? = nil) {
        let panel = NSOpenPanel()
        panel.title = L10n.tr("Open a text or Markdown file")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let directory { panel.directoryURL = URL(fileURLWithPath: directory, isDirectory: true) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await openFileSession(at: url.path, in: folder) }
    }

    private func migrateFloatingEditorDrafts() {
        let outcome = EditorDraftMigration.run()
        if let error = outcome.error {
            fail(L10n.tr("Could not convert the editor draft to a document: %@", String(describing: error)), source: "editor-draft-migration",
                 title: L10n.tr("Draft preserved"), guidance: L10n.tr("Your draft is still in editor-documents.json. Texo will try again at next launch."))
            return
        }
        for path in outcome.written {
            Task { await openFileSession(at: path, in: nil) }
        }
    }

    func go(to place: Omnibar.Destination, from window: WindowState? = nil) {
        switch place {
        case .inbox: attentionInbox.show(model: self)
        case .scheduledTasks: openScheduledTasks(from: window)
        case .fleet: openFleetQuota()
        case .controlPlane: openControlPlane(from: window)
        case .restore: Task { await restoreAllAgentSessions() }
        case .settings: openSettingsWindow()
        case .newDocument: newDocument()
        case .browseFolder: Task { await openFolder(in: nil) }
        }
    }

    private static let logger = Logger(
        subsystem: "com.usetexo.app", category: "WorkspaceModel"
    )

    private static let attachAttempts = 3

    /// Sidebar consumers subscribe to their actual source domains, never the
    /// application-wide invalidation channel (pane readiness, inbox, launch etc.).
    let sidebarChanges = PassthroughSubject<Void, Never>()
    let sidebarChromeChanges = PassthroughSubject<Void, Never>()
    let compositionChanges = PassthroughSubject<Void, Never>()
    @Published private(set) var pendingSessionTabs: [String: PendingSessionTab] = [:]
    // In-flight insertion reservations, oldest first. Completed IDs only remain
    // while another tab in that container is pending; layout owns the final order.
    private struct CreationSlot {
        let tab: PendingSessionTab
        var requestSent = false
        var sessionID: String?
        // A group can be created synchronously while this request is pending.
        var followingGroup: String?
    }
    private var creationSlots: [CreationSlot] = []

    func pendingTabPlacements(in workspace: String, layout: SidebarLayout)
        -> [(tab: PendingSessionTab, before: String?)] {
        creationSlots.indices.compactMap { index in
            let tab = creationSlots[index].tab
            guard tab.workspace == workspace, pendingSessionTabs[tab.id] != nil else { return nil }
            return (tab, creationSuccessor(at: index, layout: layout)?.text)
        }
    }

    // Append unless a later sibling has already landed. Both the pending row
    // and the durable layout use that same sibling, regardless of reply order.
    private func creationSuccessor(at index: Int, layout: SidebarLayout) -> DragPayload? {
        let slot = creationSlots[index]
        let tab = slot.tab
        let folder = tab.folder.flatMap { layout.folder($0)?.id }
        let group = slot.followingGroup.flatMap { layout.folder($0) }
        let boundary = group?.parent == folder && folder != nil ? group?.id : nil
        for next in creationSlots.dropFirst(index + 1) where next.tab.workspace == tab.workspace {
            guard let session = next.sessionID,
                  workspaces[tab.workspace]?.members.contains(session) == true,
                  layout.placement[session] == folder,
                  layout.isTemporary(session) == (folder == nil) else { continue }
            if let boundary, next.followingGroup != boundary { break }
            return .session(session)
        }
        return boundary.map(DragPayload.folder)
    }

    private func recordAppendedGroup(_ id: String, under parent: String?, in workspace: String) {
        // Root groups and temporary tabs belong to separate sections.
        guard let parent else { return }
        for index in creationSlots.indices {
            let slot = creationSlots[index]
            if slot.tab.workspace == workspace, slot.tab.folder == parent, slot.followingGroup == nil {
                creationSlots[index].followingGroup = id
            }
        }
    }

    private func finishCreationSlot(_ id: String) {
        if let index = creationSlots.firstIndex(where: { $0.tab.id == id }), creationSlots[index].sessionID == nil {
            creationSlots.remove(at: index)
        }
        let unresolved = creationSlots.filter { $0.sessionID == nil }
        creationSlots.removeAll { slot in
            slot.sessionID != nil && !unresolved.contains {
                $0.tab.workspace == slot.tab.workspace && $0.tab.folder == slot.tab.folder
            }
        }
    }

    func selectPendingTab(_ id: String, in window: WindowState) {
        guard let tab = pendingSessionTabs[id], tab.workspace == workspaceID(of: window) else { return }
        window.focusedColumn = .left
        select(id, in: window)
    }

    func closePendingTab(_ id: String) {
        guard let tab = pendingSessionTabs.removeValue(forKey: id) else { return }
        let requestSent = creationSlots.first { $0.tab.id == id }?.requestSent == true
        tab.close()
        // An already-sent request may still complete after its local tab closes.
        // Keep its reservation until the response has established final placement.
        if !requestSent { finishCreationSlot(id) }
        for window in windows + [defaultWindow] where window.selection == id { select(nil, in: window) }
    }

    private func beginSessionCreation(_ request: BrokerRequest, at destination: SessionCreationDestination,
                                      what: String) -> PendingSessionTab {
        let acceptsDraft: Bool
        if case let .createSession(_, _, _, _, stream, _, _, _) = request { acceptsDraft = stream }
        else { acceptsDraft = false }
        let title = L10n.tr("New %@", request.agentToolToInstall.map { AgentToolRow.fallbackName($0) } ?? L10n.tr(what))
        let tab = PendingSessionTab(workspace: destination.workspace, folder: destination.folder,
                                    title: title, acceptsDraft: acceptsDraft)
        if let folder = destination.folder {
            workspaces.updateLayout(of: destination.workspace) { $0.reveal(folder) }
        }
        creationSlots.append(CreationSlot(tab: tab))
        pendingSessionTabs[tab.id] = tab
        if let window = destination.window, workspaceID(of: window) == destination.workspace {
            window.focusedColumn = .left
            select(tab.id, in: window)
            if window === activeWindow { scrollTarget = tab.id }
        }
        return tab
    }

    private var sidebarSubscriptions: [AnyCancellable] = []

    private func observeSidebar<Value>(_ publisher: Published<Value>.Publisher) {
        publisher.dropFirst().sink { [weak self] _ in self?.sidebarChanges.send() }
            .store(in: &sidebarSubscriptions)
    }

    private func observeComposition<Value>(_ publisher: Published<Value>.Publisher) {
        publisher.dropFirst().sink { [weak self] _ in self?.compositionChanges.send() }
            .store(in: &sidebarSubscriptions)
    }

    private func bindSidebarSources() {
        sidebarChanges.sink { [weak self] in self?.compositionChanges.send() }.store(in: &sidebarSubscriptions)
        sidebarChanges.sink { [weak self] in self?.sidebarChromeChanges.send() }.store(in: &sidebarSubscriptions)
        for publisher in [$renamingWorkspace.map { _ in () }.eraseToAnyPublisher(),
                          $searchFocusRequests.map { _ in () }.eraseToAnyPublisher(),
                          $taggingSession.map { _ in () }.eraseToAnyPublisher()] {
            publisher.dropFirst().sink { [weak self] in self?.sidebarChromeChanges.send() }.store(in: &sidebarSubscriptions)
        }
        observeSidebar($restartingSessions); observeComposition($paneFocusRequests)
        observeComposition($sessionConfirmation); observeComposition($folderConfirmation)
        observeComposition($remoteCwdPick); observeComposition($diffModels)
        observeComposition($browsers); observeComposition($draggingRightFraction)
        scheduledTasksModel.changes.sink { [weak self] in self?.compositionChanges.send() }
            .store(in: &sidebarSubscriptions)
        observeSidebar($workspaces); observeSidebar($settings); observeSidebar($pendingSessionTabs)
        observeSidebar($scrollTarget); observeSidebar($renaming)
        observeSidebar($renamingSession); observeSidebar($notingSession)
        observeSidebar($attention); observeSidebar($remotes)
        observeSidebar($offlineRemotes); observeSidebar($remoteLabels)
        observeSidebar($directoryRemotes)
        observeSidebar($remoteBuildMismatch); observeSidebar($sorts); observeSidebar($filters)
        observeSidebar($expandedSessions); observeSidebar($documentExpansion)
        observeSidebar($openedChange); observeSidebar($openedSubagent)
        observeSidebar($subagentsBySession); observeSidebar($repoRootOfDir)
        observeSidebar($statusByRepo); observeSidebar($missingDirs)
        observeSidebar($committedByRepo); observeSidebar($featuresByMachine)
    }

    private var localSessionsLoaded = false
    private var sidebarPresentationReadiness = SidebarPresentationReadiness()
    private var sidebarPresentationCache: (revision: UInt64, source: String, values: [String: [String: Any]])?
    var sidebarPresentationMarker: [String: String] {
        ["state": sidebarPresentationReadiness.state.rawValue,
         "revision": String(sidebarPresentationReadiness.revision)]
    }
    let sessionOperationFeedback = SessionOperationFeedback()
    private var sessionVisibilityChanges: AnyCancellable?

    /// Sessions whose early `session_added` broadcast arrived before the create
    /// RPC completed are already represented in-place by their `PendingSessionTab`.
    /// Hide them from presentation until handoff so no duplicate row flashes at the
    /// bottom of the sidebar before replacing the pending tab.
    private var inFlightCreationHiddenSessionIDs: Set<String> {
        guard !pendingSessionTabs.isEmpty else { return [] }
        var activeRequestIDs: Set<String> = []
        for tab in pendingSessionTabs.values where !tab.hasFailed {
            activeRequestIDs.insert(tab.requestID)
        }
        guard !activeRequestIDs.isEmpty else { return [] }
        var hidden: Set<String> = []
        for session in sidebarSessions {
            if let requestID = session.creation?.requestID.lowercased(),
               activeRequestIDs.contains(requestID) {
                hidden.insert(session.id)
            }
        }
        return hidden
    }

    var presentedHiddenSessionIDs: Set<String> {
        let pending = inFlightCreationHiddenSessionIDs
        return pending.isEmpty ? sessionOperationFeedback.hiddenSessionIDs
            : sessionOperationFeedback.hiddenSessionIDs.union(pending)
    }

    func isSessionPresented(_ id: String) -> Bool {
        if sessionOperationFeedback.hiddenSessionIDs.contains(id) { return false }
        guard !pendingSessionTabs.isEmpty else { return true }
        return !inFlightCreationHiddenSessionIDs.contains(id)
    }

    /// `isSessionPresented` for loops: the hidden sets are read once. Each
    /// `isSessionPresented` call goes through `@Published` getters and, while a
    /// creation is pending, rescans the whole inventory — per session in a loop
    /// that made every list pass quadratic.
    struct SessionPresence {
        let hidden: Set<String>
        let inFlight: Set<String>
        func contains(_ id: String) -> Bool { !hidden.contains(id) && !inFlight.contains(id) }
    }

    var sessionPresence: SessionPresence {
        SessionPresence(hidden: sessionOperationFeedback.hiddenSessionIDs, inFlight: inFlightCreationHiddenSessionIDs)
    }

    func presentedSession(_ session: Session) -> Session {
        let overrides = sessionOperationFeedback.sessionOverrides
        guard !overrides.isEmpty else { return session }
        var updated = session
        if let titleOverride = overrides.titles[session.id] {
            switch titleOverride {
            case let .manual(title): updated = updated.applyingRename(title)
            case .automatic: updated = updated.applyingRename(nil)
            }
        }
        if overrides.clearedTouched.contains(session.id), !updated.touched.isEmpty {
            updated.touched = []
        }
        return updated
    }
    /// Full broker inventory, independent of intermediate mutations of the display array.
    /// Nil until the first successful list; an unavailable snapshot cannot prove deletion.
    private var sourceSessionIDs: Set<String>?
    // Deletion belongs to the source broker. A stale broadcast or account
    // projection cannot restore ownership before a fresh source inventory.
    private var removedSessionIDs: Set<String> = []
    private var localArchivedIDs = ArchiveSessions.ids()
    private var archivedLayoutIDs: Set<String> = []
    private let archivedSidebar = ArchiveSessions.SidebarLocations()
    private var sessionIndex = ActiveSessionIndex()
    private var pendingSessionDelta: (session: Session, position: Int, previous: Session?)?

    // MARK: Session change journal (incremental projections)

    /// Monotonic revision of the session inventory. Every mutation advances it;
    /// in-place updates of one active session are logged with that session's id,
    /// anything that can change membership or order is logged as structural.
    private(set) var sessionJournalRevision: UInt64 = 0
    private var sessionJournal: [(revision: UInt64, id: String?)] = []

    private func journalSessionChange(_ id: String?) {
        sessionJournalRevision &+= 1
        sessionJournal.append((sessionJournalRevision, id))
        if sessionJournal.count > 512 { sessionJournal.removeFirst(sessionJournal.count - 256) }
    }

    /// Sessions changed in place since `revision` (empty = nothing changed).
    /// `nil` when a structural change happened in between or the journal no
    /// longer reaches back that far — the caller must do a full pass.
    func changedSessionIDs(since revision: UInt64) -> Set<String>? {
        if revision == sessionJournalRevision { return [] }
        guard revision < sessionJournalRevision,
              let oldest = sessionJournal.first?.revision, oldest <= revision &+ 1 else { return nil }
        var ids = Set<String>()
        for entry in sessionJournal.reversed() {
            guard entry.revision > revision else { break }
            guard let id = entry.id else { return nil }
            ids.insert(id)
        }
        return ids
    }
    var sidebarSessions: [Session] { sessionIndex.sessions }
    var tuiViewHelperIDs: Set<String> { sessionIndex.tuiViewHelperIDs }
    var sidebarInventoryWork: Int { sessionIndex.inspectedRecords }
    var archiveInventoryRevision: Int { sessionIndex.archiveRevision }
    var archivedSessionIDs: Set<String> { sessionIndex.archivedIDs }
    var archiveConnectedSources: Set<String> {
        Set(remoteClients.keys).subtracting(offlineRemotes).union(brokerLink.isConnected ? [""] : [])
    }
    var archivedSessions: [Session] {
        let presence = sessionPresence
        return sessionIndex.archives.values.filter { presence.contains($0.id) }
            .sorted { $0.createdAt > $1.createdAt }
    }
    func openArchive() { ArchiveWindow.show(model: self) }

    func archivedTranscript(_ id: String) async throws -> [ArchiveTurn] {
        guard let route = route(id) else { throw ArchiveHistoryError.disconnected }
        guard case let .transcript(turns) = try await route.client.request(.transcript(session: route.id, limit: 200))
        else { throw ArchiveHistoryError.disconnected }
        return turns
    }


    // The inventory is business storage, not a published array snapshot. A
    // point update must not copy archived history through @Published's setter.
    private var inventory: [Session] = []
    private(set) var sessions: [Session] {
        get { inventory }
        set {
            guard inventory != newValue else { return }
            journalSessionChange(nil)
            objectWillChange.send()
            sidebarChanges.send()
            inventory = newValue
            sessionInventoryChanged()
        }
    }

    func session(withID id: String) -> Session? {
        guard let position = sessionIndex.positions[id] else { return nil }
        return inventory[position]
    }

    private func sessionInventoryChanged() {
        sidebarPresentationReadiness.invalidate()
        let previousLocalArchives = localArchivedIDs
        if let delta = pendingSessionDelta { syncSessionRevisions.update(delta.session) }
        else { syncSessionRevisions.replace(sessions) }
        if let delta = pendingSessionDelta {
            sessionIndex.update(delta.session, position: delta.position)
            if delta.session.archived { retireArchivedPage(delta.session.id) }
            if delta.session.archived { archivedLayoutIDs.insert(delta.session.id) }
            else if archivedLayoutIDs.contains(delta.session.id) { archivedLayoutIDs.remove(delta.session.id) }
            if delta.session.origin == nil {
                if delta.session.archived { localArchivedIDs.insert(delta.session.id) }
                else if localArchivedIDs.contains(delta.session.id) { localArchivedIDs.remove(delta.session.id) }
            }
            reconcileArchiveLocation(delta.session.id, archived: delta.session.archived)
        } else {
            sessionIndex.replace(sessions)
            for id in paneCoordinator.web.keys where sessionIndex.archivedIDs.contains(id) {
                retireArchivedPage(id)
            }
            if localSessionsLoaded { localArchivedIDs = sessionIndex.localArchivedIDs }
            archivedLayoutIDs = localArchivedIDs.union(sessionIndex.archivedIDs)
            for session in sessions where session.archived || archivedSidebar.ids.contains(session.id) {
                reconcileArchiveLocation(session.id, archived: session.archived)
            }
        }
        if previousLocalArchives != localArchivedIDs { publishWorkspaceLayout() }
        // An in-place update can only bring this session's own page; the rest
        // were prefetched when they arrived.
        if let delta = pendingSessionDelta, let previous = delta.previous {
            if let url = delta.session.url, url != previous.url || previous.url == nil {
                favicons.prefetch(sessions: [(id: delta.session.id, url: url)])
            }
        } else {
            favicons.prefetch(sessions: sidebarSessions.compactMap { s in s.url.map { (id: s.id, url: $0) } })
        }
        claimUnownedSessions()
        //
        if let session = rightSession, !session.archived { preparePanel(for: session) }

    }
    /// Broker mutations announce their changed ID so ordinary updates never
    /// rebuild an index from the combined active/archive inventory.
    private func storeSession(_ session: Session) {
        let pinned = session.archived ? (windows + [activeWindow]).filter { rightSessionID(in: $0) == session.id } : []
        let position = sessionIndex.positions[session.id] ?? inventory.count
        if position < inventory.count, inventory[position] == session { return }
        let previous = position < inventory.count ? inventory[position] : nil
        pendingSessionDelta = (session, position, previous)
        defer { pendingSessionDelta = nil }
        // Same archived flag = the active list keeps its shape (in-place update).
        journalSessionChange(previous.map { $0.archived == session.archived } == true ? session.id : nil)
        objectWillChange.send()
        sidebarChanges.send()
        if position < inventory.count { inventory[position] = session }
        else { inventory.append(session) }
        sessionInventoryChanged()
        for window in pinned where window.focusedColumn == .right && rightSessionID(in: window) == nil {
            window.focusedColumn = .left
        }
    }

    private var normalizingArchiveLayout = false
    private func normalizeArchivedSidebar() {
        guard !normalizingArchiveLayout else { return }
        normalizingArchiveLayout = true
        defer { normalizingArchiveLayout = false }
        let candidates = workspaces.list.reduce(into: Set<String>()) { result, workspace in
            result.formUnion(workspace.members)
            result.formUnion(workspace.layout.placement.keys)
            result.formUnion(workspace.layout.rootExternals ?? [])
            result.formUnion(workspace.layout.temporary ?? [])
            result.formUnion(workspace.layout.suspended ?? [])
            result.formUnion(workspace.layout.order.keys)
            result.formUnion(workspace.layout.notes?.keys.map { $0 } ?? [])
            result.formUnion(workspace.layout.tags?.keys.map { $0 } ?? [])
            result.formUnion(workspace.layout.priority.keys)
            result.formUnion(workspace.layout.status?.keys.map { $0 } ?? [])
        }
        var updated = workspaces
        for id in candidates where archivedLayoutIDs.contains(id) {
            do { updated = try archivedSidebar.archiving(id, in: updated) }
            catch { archiveLocationFailed(id, error: error) }
        }
        if updated != workspaces { workspaces = updated }
    }

    private func reconcileArchiveLocation(_ id: String, archived: Bool) {
        do {
            if archived {
                let updated = try archivedSidebar.archiving(id, in: workspaces)
                if updated != workspaces { workspaces = updated }
            } else if let record = try archivedSidebar.record(for: id) {
                let updated = record.restoring(in: workspaces)
                if updated != workspaces { workspaces = updated }
                guard workspaces == updated else { throw CocoaError(.fileWriteUnknown) }
                // A crash between the two writes leaves a recoverable record.
                // Never discard it on a failed or rejected workspace save.
                Task { [weak self] in
                    guard let self, await self.flushWorkspaceWrites(),
                          !self.archivedLayoutIDs.contains(id) else { return }
                    do { try self.archivedSidebar.forget(id) }
                    catch { self.archiveLocationFailed(id, error: error) }
                }
            }
            feedback.resolve(source: "archive-location:\(id)")
        } catch { archiveLocationFailed(id, error: error) }
    }

    private func archiveLocationScope(_ id: String) -> FeedbackScope {
        let owner = workspaces.owner(of: id) ?? (try? archivedSidebar.record(for: id))?.locations.first?.workspace
        return FeedbackScope(workspace: owner, session: id)
    }

    private func archiveLocationFailed(_ id: String, error: Error) {
        fail(L10n.tr("Could not save the archive location: %@", String(describing: error)), source: "archive-location:\(id)", scope: archiveLocationScope(id),
            title: L10n.tr("Group location was not saved"), guidance: L10n.tr("The session record and recoverable location are preserved. Try again."),
            recoveryTitle: "Retry", recovery: { [weak self] in
                guard let self else { return }
                self.reconcileArchiveLocation(id, archived: self.archivedLayoutIDs.contains(id))
            })
    }

    func archivedWorkspaceName(_ id: String) -> String? {
        guard let record = try? archivedSidebar.record(for: id), let location = record.locations.first else { return nil }
        return workspaces[location.workspace]?.name
    }

    func archivedNoteText(_ id: String) -> String {
        (try? archivedSidebar.record(for: id))?.locations.first?.note?.text ?? ""
    }

    let feedback = FeedbackCenter()
    /// Diagnostic compatibility for probes; UI consumes a scoped FeedbackViewModel.
    var connectionError: String? { feedback.items.last?.diagnostics }
    @Published private(set) var brokerLink: BrokerLink = .connecting {
        didSet {
            if brokerLink.isConnected { feedback.resolve(source: "broker") }
            else if case let .lost(reason) = brokerLink {
                feedback.report(source: "broker", scope: .init(), title: L10n.tr("Local connection lost"),
                    message: L10n.tr("Reconnecting in the background. Sessions and drafts are preserved."), diagnostics: reason)
            }
        }
    }
    @Published private(set) var brokerBuild: String?
    var selection: String? {
        get { activeWindow.selection }
        set { select(newValue, in: activeWindow) }
    }

    func select(_ text: String?, in window: WindowState) {
        window.selection = text
        let context: String
        switch text.flatMap(DragPayload.init(text:)) {
        case let .session(id)?: context = "session:\(id)"
        case let .folder(id)?: context = "folder:\(id)"
        case let .external(id)?: context = "external:\(id)"
        case nil: context = "none"
        }
        MainThreadStallMonitor.shared.noteContext(context)
        Breadcrumb.note("select \(context) win=\(window.id.uuidString.prefix(4)) windows=\(windows.count)")
        followSelectionIntoLeftColumn(in: window)
        if window === activeWindow { scheduleIsolationWarmup() }
    }

    ///
    ///
    var leftSessionID: String? { activeWindow.leftSessionID }

    ///
    private(set) var focusedColumn: PaneColumn {
        get { activeWindow.focusedColumn }
        set { activeWindow.focusedColumn = newValue }
    }

    enum PaneColumn: Equatable, Sendable {
        case left
        case right
    }

    var rightSessionID: String? { rightSessionID(in: activeWindow) }

    func rightSessionID(in window: WindowState) -> String? {
        layout(in: window).rightPane.flatMap { isSessionPresented($0) ? $0 : nil }
    }

    var leftSession: Session? { leftSession(in: activeWindow) }

    func leftSession(in window: WindowState) -> Session? {
        guard let id = window.leftSessionID, id != rightSessionID(in: window),
              isSessionPresented(id), workspaces.owns(id, in: workspaceID(of: window))
        else { return nil }
        return self.session(withID: id)
    }

    var rightSession: Session? { rightSession(in: activeWindow) }

    func rightSession(in window: WindowState) -> Session? {
        guard let id = rightSessionID(in: window), workspaces.owns(id, in: workspaceID(of: window))
        else { return nil }
        return self.session(withID: id)
    }

    ///
    var visibleSessionIDs: Set<String> {
        var ids = Set<String>()
        for window in windows.isEmpty ? [activeWindow] : windows {
            if let id = leftSession(in: window)?.id { ids.insert(id) }
            if let id = rightSession(in: window)?.id { ids.insert(id) }
        }
        return ids
    }

    private func followSelectionIntoLeftColumn(in window: WindowState) {
        guard let id = selectedSessionID(in: window) else {
            window.leftSessionID = nil
            return
        }
        guard id != rightSessionID(in: window) else { return }
        window.leftSessionID = id
    }
    @Published private(set) var restartingSessions: Set<String> = []
    ///
    ///
    @Published var scrollTarget: String?
    @Published var renaming: String?
    @Published var renamingSession: String?
    ///
    @Published var notingSession: String?

    @Published private(set) var attention = Attention()

    /// In-memory interaction commits first. Ordered journal/file writes belong to
    /// WorkspacePersistence and never run on the UI executor.
    // A losing Model is permanently standby. Unified startup passes its already
    // acquired lease; ordinary/probe construction acquires before reading state.
    private let workspaceCommandOwner:WorkspaceCommandServer.OwnerLease? = {
        if let runtime=NativeBusinessHost.current {return runtime.claimModelLease()}
        return try? WorkspaceCommandServer.OwnerLease()
    }()
    @Published var workspaces: Workspaces {
        didSet {
            guard !normalizingArchiveLayout else { return }
            // An explicit native assignment is also an ordering event when its
            // value is unchanged. A later no-op Set(A) must fence older Set(B).
            layoutCommandGeneration &+= 1
            normalizeArchivedSidebar()
            guard workspaces != oldValue else { return }
            workspaceLayoutGeneration &+= 1
            guard !loadingWorkspacesFromDisk else { return }
            persistWorkspaceChange(from: oldValue)
        }
    }

    private let creationIntents=SessionCreationIntentStore()
    private var creationAccount:String {settings.syncServer+"\n"+(sync.account ?? "local")}
    private let persistenceRoot = Paths.root()
    private let persistenceRootBinding = try? LayoutRootBinding(root:Paths.root(),create:true)
    private lazy var workspacePersistence:WorkspacePersistence = {
        let binding=persistenceRootBinding
        let owner=workspaceCommandOwner
        let persistence=WorkspacePersistence(localPresentation:localPresentationReady,validateRoot:{
            guard let owner,let binding else {throw CocoaError(.fileReadUnknown)}
            try owner.check();try binding.check()
        })
        if let owner {persistence.retainOwner(owner)}
        return persistence
    }()
    private var localPresentationReady = false
    private var localLayoutState:WorkspaceLocalViewState?
    private var persistedWorkspaceGeneration: UInt64 = 0
    private var pendingWorkspacePublications = 0
    private var workspaceCommandFeedbackScope: FeedbackScope?
    private var loadingWorkspacesFromDisk = false
    private var initialWorkspaceLoadComplete = false
    private(set) var initialWorkspaceLoadTask: Task<Void, Never>?
    private let reloadInitialWorkspaces: @Sendable () -> Workspaces?
    private let storedInitialLayoutHasContent: @Sendable () -> Bool?
    // Scheduling injection lets tests prove the deadline without measuring a busy host.
    private let initialWorkspaceNow: @MainActor () -> ContinuousClock.Instant
    private let waitForInitialWorkspaceLoad: @MainActor () async throws -> Void
    var hasPendingWorkspaceWrites: Bool { persistedWorkspaceGeneration != workspaceLayoutGeneration }

    private func persistWorkspaceChange(from oldValue: Workspaces, normalizingStartupArchives: Bool = false) {
        if oldValue.hasLayoutContent, !workspaces.hasLayoutContent, !normalizingStartupArchives,
           !workspaces.matchesLastFolderRemoval(from: oldValue, removed: intentionallyRemovedFolders) {
            initialWorkspaceLoadComplete = false
        }
        guard initialWorkspaceLoadComplete else { return }
        if localPresentationReady {
            let view=WorkspaceLocalViewState(workspaces)
            if view != localLayoutState {localLayoutState=view;saveViewState(ordered:true)}
        }
        let revision = workspaceLayoutGeneration
        let scope = workspaceCommandFeedbackScope ?? feedbackScope()
        let edit = WorkspacePersistence.Edit(before: oldValue, after: workspaces,
            identity: !applyingSyncedWorkspaces ? workspaceSyncIdentity : nil,
            excluded: archivedLayoutIDs, writer: MachineIdentity.relayName(),
            automatic: !automaticWorkspaceClaims.isEmpty, moving: workspaceMoveTargets,
            removedFolders: intentionallyRemovedFolders)
        workspacePersistence.enqueue(edit, revision: revision) { [weak self] receipt in
            DispatchQueue.main.async {
                guard let self, Paths.root() == self.persistenceRoot else { return }
                if let error = receipt.error {
                    self.fail(error, source: "workspace-save", scope: scope,
                        title: L10n.tr("Layout not saved"), guidance: L10n.tr("Your local changes are preserved. Try saving again."),
                        recoveryTitle: "Retry Save", recovery: { [weak self] in self?.workspacePersistence.retry() })
                } else {
                    guard receipt.revision >= self.persistedWorkspaceGeneration else { return }
                    self.persistedWorkspaceGeneration = receipt.revision
                    if !self.hasPendingWorkspaceWrites {
                        self.lastWorkspacesStamp = receipt.stamp
                        self.feedback.resolve(source: "workspace-save")
                        self.adoptSyncedWorkspaces()
                    }
                }
            }
        }
    }

    func flushWorkspaceWrites() async -> Bool {
        // Completion on the UI executor can enqueue a sync publication. Include
        // those follow-up writes instead of terminating after the first drain.
        let expectedRoot = Paths.root()
        let deadline = Date().addingTimeInterval(Self.workspaceFlushDeadline)
        if workspacePersistence.blockedFailure != nil { return false }
        while !Task.isCancelled && expectedRoot == persistenceRoot {
            let generationBeforeFlush = workspaceLayoutGeneration
            guard await workspacePersistence.flush() else { return false }
            if persistedWorkspaceGeneration < generationBeforeFlush {
                persistedWorkspaceGeneration = generationBeforeFlush
            }
            if !hasPendingWorkspaceWrites && pendingWorkspacePublications == 0 { return true }
            if Date() >= deadline || workspacePersistence.blockedFailure != nil { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Wait for a successful initial read, never for persistence or sync. Polling
    /// the shared task's completion bounds the caller even if SQLite itself blocks.
    func ensureLayoutHydrated(timeout: TimeInterval = 2) async -> Bool {
        // A successful empty read is not permanent proof of an empty database:
        // another startup participant may have populated it since that read.
        let cachedEmpty = initialWorkspaceLoadComplete && !workspaces.hasLayoutContent ? workspaces : nil
        if cachedEmpty != nil { initialWorkspaceLoadComplete = false }
        let deadline = initialWorkspaceNow().advanced(by: .seconds(timeout))
        while !Task.isCancelled, Paths.root() == persistenceRoot {
            if initialWorkspaceLoadComplete { return true }
            guard initialWorkspaceNow() < deadline else { return false }
            if initialWorkspaceLoadTask == nil {
                let load = reloadInitialWorkspaces
                let diskContent = storedInitialLayoutHasContent
                initialWorkspaceLoadTask = Task { [weak self] in
                    let (loaded, stamp) = await Task.detached(priority: .userInitiated) {
                        let loaded: Workspaces?
                        if let cachedEmpty, diskContent() == false { loaded = cachedEmpty }
                        else {
                            loaded = load().flatMap { candidate in
                                candidate.hasLayoutContent || diskContent() == false ? candidate : nil
                            }
                        }
                        return (loaded, WorkspacesStore.stamp())
                    }.value
                    guard let self else { return }
                    defer { self.initialWorkspaceLoadTask = nil }
                    if loaded == nil { try? await Task.sleep(for: .milliseconds(200)) }
                    guard !Task.isCancelled, Paths.root() == self.persistenceRoot,
                          !self.initialWorkspaceLoadComplete, let loaded else { return }
                    self.restorePersistedWorkspaces(loaded, stamp: stamp)
                    self.initialWorkspaceLoadComplete = true
                }
            }
            do { try await waitForInitialWorkspaceLoad() }
            catch { return false }
        }
        return false
    }

    /// Both startup and broker reloads read the business cache. Overlay this
    /// device's presentation before publishing, without queuing another save.
    func restorePersistedWorkspaces(_ loaded: Workspaces, stamp: WorkspacesStore.Stamp?) {
        let restored = localLayoutState?.applying(to: loaded) ?? loaded
        loadingWorkspacesFromDisk = true
        if restored != workspaces { workspaces = restored }
        loadingWorkspacesFromDisk = false
        persistedWorkspaceGeneration = workspaceLayoutGeneration
        lastWorkspacesStamp = stamp
    }

    private func layoutNotHydratedFailure() -> NSError {
        NSError(domain: "ctx.workspace-loading", code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "布局正在加载：2 秒内尚未完成首次读取；本次未读取布局、未写入，请稍后重试。"])
    }

    ///
    func layoutWriteFailure() -> NSError {
        let reason = workspacePersistence.blockedFailure
            ?? "布局写入尚未确认（\(layoutWriteDiagnostics())）"
        return NSError(domain: CocoaError.errorDomain, code: CocoaError.fileWriteUnknown.rawValue,
                       userInfo: [NSLocalizedFailureReasonErrorKey: reason])
    }

    private func layoutWriteDiagnostics() -> String {
        "layout=\(workspaceLayoutGeneration) persisted=\(persistedWorkspaceGeneration) "
            + "jobs=\(workspacePersistence.pendingJobCount) "
            + "root=\(Paths.root() == persistenceRoot ? "ok" : "mismatch") "
            + "blocked=\(workspacePersistence.blockedFailure ?? "nil")"
    }

    ///
    func flushWorkspaceLayout(timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let expectedRoot = Paths.root()
        while !Task.isCancelled && expectedRoot == persistenceRoot {
            if !hasPendingWorkspaceWrites { return true }
            if workspacePersistence.blockedFailure != nil { return false }
            let generationBeforeFlush = workspaceLayoutGeneration
            if await workspacePersistence.flush() {
                if persistedWorkspaceGeneration < generationBeforeFlush {
                    persistedWorkspaceGeneration = generationBeforeFlush
                }
                if !hasPendingWorkspaceWrites { return true }
            }
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return !hasPendingWorkspaceWrites
    }

    private static let workspaceFlushDeadline: TimeInterval = 10

    /// Account profile adoption also queues the existing settings CAS writer.
    /// Handoff must drain both domains and their MainActor completion effects.
    func flushBusinessWrites() async -> Bool {
        guard await flushWorkspaceWrites() else {return false}
        guard await Task.detached(operation:{SettingsPersistence.waitForPendingIO(timeout:8)}).value else {return false}
        let until=Date().addingTimeInterval(8)
        while settingsGeneration != persistedSettingsGeneration,settingsSaveError == nil,Date()<until {try? await Task.sleep(for:.milliseconds(20))}
        guard settingsGeneration==persistedSettingsGeneration,settingsSaveError == nil else {return false}
        return await flushWorkspaceWrites()
    }

    ///
    /// The account host is the only business writer. This stamp recognizes its
    /// compatibility cache; external commands enter through layout.sock.
    private var lastWorkspacesStamp: WorkspacesStore.Stamp? = WorkspacesStore.stamp()
    private var workspacesWatcher: Task<Void, Never>?
    private var applyingSyncedWorkspaces = false
    private var workspaceLayoutGeneration: UInt64 = 0
    private var layoutCommandGeneration: UInt64 = 0
    private struct LayoutInputs: Equatable {
        var generation: UInt64
        var identity: WorkspaceSyncIdentity
        var excluded: Set<String>
    }
    private struct CollectionInputs: Equatable {
        var layout: LayoutInputs
        var vault: UInt64
        var source: Set<String>?
        var archived: Set<String>
    }
    private struct AdoptionInputs: Equatable {
        var collection: CollectionInputs
        var sessions: Set<String>
        var localLive: Set<String>
        var connected: Set<String>
    }
    // Derived projections only; Workspaces and the vault remain the authorities.
    private var collectedLayoutInputs: CollectionInputs?
    private var adoptedLayoutInputs: AdoptionInputs?
    private(set) var syncLayoutProjectionBuilds = 0
    private(set) var syncLayoutAdoptions = 0
    private var lastReadVaultGeneration: UInt64 = 0
    private func collectionInputs() -> CollectionInputs {
        // Own pending writes can hold the vault's locks. Their completion will
        // refresh this token; UI interactions never wait for that persistence.
        if !hasPendingWorkspaceWrites && pendingWorkspacePublications == 0 {
            lastReadVaultGeneration = WebCredentialVault.shared.workspaceSyncGeneration
        }
        return CollectionInputs(layout: LayoutInputs(generation: workspaceLayoutGeneration,
            identity: workspaceSyncIdentity, excluded: archivedLayoutIDs),
            vault: lastReadVaultGeneration,
            source: sourceSessionIDs, archived: localArchivedIDs)
    }
    private func adoptionInputs() -> AdoptionInputs {
        AdoptionInputs(collection: collectionInputs(), sessions: Set(sessions.map(\.id)),
            localLive: Set(sidebarSessions.filter { $0.origin == nil }.map(\.id)),
            connected: Set(remoteClients.keys))
    }
    /// Only scoped to the synchronous broadcast adoption write. Other edits retain normal time.
    private var automaticWorkspaceClaims: Set<String> = []
    private var workspaceMoveTargets: Set<[String]> = []
    private var creationPlacementOverrides:Set<String> = []
    private func operationTarget(_ payload: DragPayload) -> [String]? {
        switch payload {
        case .folder(let id): return ["folder",id]
        case .session(let id): return workspaceSyncIdentity.canonical(id).map { ["session",$0] }
        case .external: return nil
        }
    }

    ///
    private var lastSettingsStamp: WorkspacesStore.Stamp? = AppSettingsStore.stamp()

    private let settingsPersistence = SettingsPersistence()
    @Published private(set) var settingsSaveError:String?
    @Published private(set) var settingsSaveCanFence=false
    func fenceSettingsRequest(){settingsPersistence.fence()}
    func reapplySettingsDraft(){settingsPersistence.reapply()}
    private var updatingSettingsReceipt = false
    /// Only the telemetry adapter awaits its one explicit original service call.
    private var applyingWebTelemetryPreferenceReceipt = false
    private var settingsGeneration: UInt64 = 0
    private var persistedSettingsGeneration: UInt64 = 0
    private var loadingSettingsFromDisk = false

    private func reloadSettingsIfChangedOutside() async {
        guard settingsGeneration == persistedSettingsGeneration else { return }
        let generation = settingsGeneration
        let previous = lastSettingsStamp
        let url = AppSettingsStore.defaultURL()
        let loaded = await Task.detached(priority: .utility) {
            let stamp = AppSettingsStore.stamp(for: url)
            return (stamp, stamp != previous ? AppSettingsStore.load(from: url) : nil)
        }.value
        guard !Task.isCancelled, Paths.root() == persistenceRoot,
              generation == settingsGeneration, let fresh = loaded.1 else { return }
        lastSettingsStamp = loaded.0
        guard fresh != settings || fresh.storageVersion != settings.storageVersion else { return }
        loadingSettingsFromDisk = true
        settings = fresh
        loadingSettingsFromDisk = false
    }

    /// Shared native invalidation, with a 30-second missed-event recovery pass.
    /// Stamps suppress our own writes before decoding or publishing UI changes.
    private func startWatchingWorkspaces() {
        workspacesWatcher?.cancel()
        workspacesWatcher = Task { [weak self] in
            for await _ in FileActivity.shared.changes(files: [AppSettingsStore.defaultURL()]) {
                guard !Task.isCancelled, let self else { return }
                // workspaces.json is a Core-produced cache. External edits cannot
                // become business facts; CLI/mobile commands use layout.sock.
                await self.reloadSettingsIfChangedOutside()
            }
        }
    }

    ///
    var layout: SidebarLayout {
        get { workspaces.currentLayout }
        set { workspaces.currentLayout = newValue }
    }

    func workspaceID(of window: WindowState) -> String {
        window.workspaceID ?? workspaces.currentID
    }

    func layout(in window: WindowState) -> SidebarLayout {
        workspaces[workspaceID(of: window)]?.layout ?? layout
    }

    func updateLayout(in window: WindowState? = nil, _ body: (inout SidebarLayout) -> Void) {
        workspaces.updateLayout(of: workspaceID(of: window ?? activeWindow), body)
    }

    func setLayout(_ newValue: SidebarLayout, in window: WindowState) {
        let id = workspaceID(of: window)
        if !workspaces.replaceLayout(newValue, of: id), workspaces.index(of: id) != nil {
            FileHandle.standardError.write(
                Data("[layout] 挡下一次「把工作区 \(id) 的树整份换成空树」的写入\n".utf8)
            )
        }
    }

    /// Probe/test-only escape hatch so synthetic fixtures sharing `WebCredentialVault.shared`
    /// don't adopt peer layouts while seeding local state. Production code never sets this.
    var ignoreSyncedWorkspaceLayoutForProbe = false {
        didSet {
            if !ignoreSyncedWorkspaceLayoutForProbe && oldValue {
                publishWorkspaceLayout()
                adoptSyncedWorkspaces()
            }
        }
    }

    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            guard let owner=workspaceCommandOwner,(try? owner.check()) != nil else {return}
            if settings.isolateNewSessionsByDefault != oldValue.isolateNewSessionsByDefault ||
                settings.isolationMode != oldValue.isolationMode {
                scheduleIsolationWarmup()
            }
            if settings.syncServer != oldValue.syncServer {
                layoutCommandGeneration &+= 1
                archiveCommands.invalidateAccountScope()
                browserAccountService?.invalidateAccountScope()
                sync.configure(server:settings.syncServerURL)
            }
            // Receipt adoption suppresses only persistence. Its snapshot may
            // include external fields that still need every service projection.
            if !loadingSettingsFromDisk && !updatingSettingsReceipt {
                settingsGeneration &+= 1
                let generation = settingsGeneration
                let scope = feedbackScope()
                settingsPersistence.enqueue(before:oldValue,after:settings) { [weak self] snapshot,error in
                    DispatchQueue.main.async {
                        guard let self, Paths.root()==self.persistenceRoot else{return}
                        if let error {
                            self.settingsSaveError=error.message
                            self.settingsSaveCanFence=error.canFence
                            self.fail(error.message,source:"settings-save",scope:scope,title:"Settings not saved yet",
                                guidance:L10n.tr("Your local draft is preserved. Review external changes before applying it again."),
                                recoveryTitle:error.canFence ? "Archive Original Request":"Reapply",recovery:{[weak self] in if error.canFence {self?.settingsPersistence.fence()} else {self?.settingsPersistence.reapply()}})
                        } else if let snapshot {
                            self.persistedSettingsGeneration = generation
                            if self.settingsGeneration == generation {
                                self.updatingSettingsReceipt=true
                                self.settings=snapshot.settings
                                self.updatingSettingsReceipt=false
                                self.lastSettingsStamp=snapshot.stamp
                                self.settingsSaveError=nil
                                self.settingsSaveCanFence=false
                                self.feedback.resolve(source:"settings-save")
                            }
                        }
                    }
                }
            }
            if settings.telemetryEnabled != oldValue.telemetryEnabled && !applyingWebTelemetryPreferenceReceipt {
                ProductTelemetry.shared.configure(enabled: settings.telemetryEnabled == true)
            }
            if settings.onboardingCompleted != oldValue.onboardingCompleted {
                compositionChanges.send()
            }
            if settings.preventSystemSleep != oldValue.preventSystemSleep && telemetryStarted {
                SystemSleepAssertion.shared.set(settings.preventSystemSleep)
            }
            if settings.appearance != oldValue.appearance && telemetryStarted {
                AppAppearanceApplier.apply(settings.appearance)
            }
            floatingBrowser.updateSettings(settings)
            if settings.webAutoPictureInPicture != oldValue.webAutoPictureInPicture {
                for pane in paneCoordinator.web.values {
                    pane.autoPictureInPicture.enabled = settings.webAutoPictureInPicture
                }
            }
        }
    }

    let sync = SyncCoordinator()
    func webTelemetryCollection(_ binding:WebTelemetryCollection.Binding,service:WebTelemetryCollection,
                                validating:@escaping @MainActor ()throws->Void)async throws->[String:Any] {
        guard let owner=workspaceCommandOwner,owner.resource==binding.resource else{throw CocoaError(.fileLocking)}
        @MainActor func check()throws {
            try owner.check();try validating()
            guard Paths.root()==persistenceRoot else{throw CocoaError(.fileReadUnknown)}
            try validateOfflineSource(source:binding.source,workspace:binding.workspace)
        }
        try check();await reloadSettingsIfChangedOutside();try check()
        let generation=settingsGeneration,consent=settings.telemetryEnabled
        let accountEpoch=sync.resolvedHistory.epoch,account=sync.account
        return try await service.renew(binding,enabled:consent,validate:{[weak self] in
            guard let self,self.settingsGeneration==generation,self.settings.telemetryEnabled==consent,
                  self.sync.resolvedHistory.epoch==accountEpoch,self.sync.account==account else{throw CocoaError(.fileReadUnknown)}
            try check()
        })
    }
    private var webTelemetryPreferencesService:WebTelemetryPreferences?
    func webTelemetryPreferences(_ binding:WebTelemetryPreferences.Binding,command:[String:Any],
                                 validating:@escaping @MainActor ()throws->Void)async throws->[String:Any] {
        guard let owner=workspaceCommandOwner,owner.resource==binding.resource else{throw CocoaError(.fileLocking)}
        @MainActor func check()throws {
            try owner.check();try validating()
            guard Paths.root()==persistenceRoot else{throw CocoaError(.fileReadUnknown)}
            try validateOfflineSource(source:binding.source,workspace:binding.workspace)
        }
        try check();await reloadSettingsIfChangedOutside();try check()
        if webTelemetryPreferencesService==nil {
            webTelemetryPreferencesService=WebTelemetryPreferences(root:URL(fileURLWithPath:persistenceRoot),settingsURL:AppSettingsStore.defaultURL(),
                snapshot:{[weak self] in
                    guard let self,let owner=self.workspaceCommandOwner,Paths.root()==self.persistenceRoot else{throw CocoaError(.fileReadUnknown)}
                    try owner.check()
                    return .init(settings:self.settings,generation:self.settingsGeneration,
                                 writable:self.settingsGeneration==self.persistedSettingsGeneration && self.settingsSaveError==nil,
                                 accountEpoch:self.sync.resolvedHistory.epoch,account:self.sync.account,collectionAllowed:ProductTelemetry.shared.collectionAllowed)
                },adopt:{[weak self] snapshot,generation in
                    guard let self,let owner=self.workspaceCommandOwner,Paths.root()==self.persistenceRoot else{throw CocoaError(.fileReadUnknown)}
                    try owner.check()
                    guard self.settingsGeneration==generation,self.persistedSettingsGeneration==generation else{return false}
                    // Suppress only this adapter's duplicate telemetry projection.
                    // Other receipt adoptions and Native edits retain didSet behavior.
                    self.applyingWebTelemetryPreferenceReceipt=true
                    self.updatingSettingsReceipt=true;self.settings=snapshot.settings;self.updatingSettingsReceipt=false
                    self.applyingWebTelemetryPreferenceReceipt=false
                    self.lastSettingsStamp=snapshot.stamp;self.settingsSaveError=nil;self.settingsSaveCanFence=false
                    self.feedback.resolve(source:"settings-save");return true
                },apply:{enabled in await ProductTelemetry.shared.configure(enabled:enabled,confirming:true).value},checkOwner:{[weak self] in
                    guard let self,let owner=self.workspaceCommandOwner,Paths.root()==self.persistenceRoot else{throw CocoaError(.fileReadUnknown)}
                    try owner.check()
                })
        }
        return try await webTelemetryPreferencesService!.handle(binding,command:command,validate:{try check()})
    }
    private var webSyncSettingsService:WebSyncSettings?
    private var webSavedPromptsService:WebSavedPrompts?
    private var webBrowserEnvironmentsService:WebBrowserEnvironments?
    var webBrowserEnvironments:WebBrowserEnvironments {
        if let service=webBrowserEnvironmentsService{return service}
        let service=WebBrowserEnvironments(model:self);webBrowserEnvironmentsService=service;return service
    }
    var browserEnvironmentAccountIdentity:WebBrowserEnvironments.AccountIdentity {
        .init(epoch:sync.resolvedHistory.epoch,account:sync.account,browserAuthority:browserAccountAuthority)
    }
    func validateBrowserEnvironmentSource(source:String,workspace:String)throws{try validateOfflineSource(source:source,workspace:workspace)}
    func webBrowserEnvironmentSession(_ scope:WebBrowserEnvironments.Scope,target:[String:Any])throws->Session {
        try validateOfflineSource(source:scope.source,workspace:scope.workspace)
        guard Set(target.keys)==["nativeID","created"],let id=target["nativeID"] as? String,
              let created=target["created"] as? UInt64,let session=session(withID:id),session.createdAt==created,
              !session.archived,workspaces.owner(of:id)==scope.workspace,
              session.isAgentSession || session.kind.tag=="web" else{throw CocoaError(.fileReadUnknown)}
        return session
    }
    func webBrowserEnvironmentCommand(_ scope:WebBrowserEnvironments.Scope,command:[String:Any],validate:()throws->Void)async throws->[String:Any] {
        guard let owner=workspaceCommandOwner,owner.resource==scope.resource,Paths.root()==persistenceRoot else{throw CocoaError(.fileLocking)}
        func check()throws{try owner.check();try validate();try validateOfflineSource(source:scope.source,workspace:scope.workspace)}
        return try await webBrowserEnvironments.handle(scope,command:command,validate:check)
    }
    func retireWebBrowserEnvironments(client:String){webBrowserEnvironmentsService?.retire(client:client)}
    func quiesceWebBrowserEnvironments(){webBrowserEnvironmentsService?.quiesce()}
    func webSavedPrompts(_ binding:WebSavedPrompts.Binding,command:[String:Any])throws->[String:Any] {
        guard let owner=workspaceCommandOwner,owner.resource==binding.resource,Paths.root()==persistenceRoot else{throw CocoaError(.fileLocking)}
        try owner.check();try validateOfflineSource(source:binding.source,workspace:binding.workspace)
        if webSavedPromptsService==nil {webSavedPromptsService=WebSavedPrompts()}
        return try webSavedPromptsService!.handle(binding,command:command)
    }


    /// The Web surface shares the original coordinator, settings document and
    /// queued Native writer. It never reads an auth file or builds an engine.
    func webSyncSettings(_ binding:WebSyncSettings.Binding,command:[String:Any],
                         validating:@escaping @MainActor ()throws->Void)async throws->[String:Any] {
        guard let owner=workspaceCommandOwner,owner.resource==binding.resource else{throw CocoaError(.fileLocking)}
        @MainActor func check()throws {
            try owner.check();try validating()
            try validateOfflineSource(source:binding.source,workspace:binding.workspace)
        }
        try check()
        await reloadSettingsIfChangedOutside()
        try check()
        if webSyncSettingsService==nil {
            webSyncSettingsService=WebSyncSettings(coordinator:sync,
                root:URL(fileURLWithPath:persistenceRoot),settingsURL:AppSettingsStore.defaultURL(),
                snapshot:{[weak self] in
                    guard let self,let owner=self.workspaceCommandOwner,Paths.root()==self.persistenceRoot else{throw CocoaError(.fileReadUnknown)}
                    try owner.check()
                    return .init(settings:self.settings,generation:self.settingsGeneration,
                                 writable:self.settingsGeneration==self.persistedSettingsGeneration && self.settingsSaveError==nil,
                                 accountEpoch:self.sync.resolvedHistory.epoch)
                },adopt:{[weak self] snapshot,generation in
                    guard let self,let owner=self.workspaceCommandOwner,Paths.root()==self.persistenceRoot else{throw CocoaError(.fileReadUnknown)}
                    try owner.check()
                    guard self.settingsGeneration==generation,self.persistedSettingsGeneration==generation else{return false}
                    self.updatingSettingsReceipt=true
                    self.settings=snapshot.settings
                    self.updatingSettingsReceipt=false
                    self.lastSettingsStamp=snapshot.stamp
                    self.settingsSaveError=nil;self.settingsSaveCanFence=false
                    self.feedback.resolve(source:"settings-save")
                    return true
                },checkOwner:{[weak self] in
                    guard let self,let owner=self.workspaceCommandOwner,Paths.root()==self.persistenceRoot else{throw CocoaError(.fileReadUnknown)}
                    try owner.check()
                },validateBinding:{[weak self] binding in
                    guard let self else{throw CocoaError(.fileReadUnknown)}
                    try self.validateOfflineSource(source:binding.source,workspace:binding.workspace)
                })
        }
        return try await webSyncSettingsService!.handle(binding,command:command,validate:{try check()})
    }
    func retireWebSyncSettings(client:String){webSyncSettingsService?.retire(client:client)}

    let favicons = FaviconStore()

    let omnibar = OmnibarController()

    private var client: BrokerClient?
    private var eventStream: BrokerEventStream?
    private var eventTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var brokerVersionMismatchBlocked = false

    ///
    @Published private(set) var remotes: [Remote] = []
    @Published private(set) var offlineRemotes: Set<String> = []
    private let remoteDirectory = RemoteSessionDirectory.load()
    private var remoteDirectoryDirty = false
    private var remoteArchives = RemoteArchiveStore.load() {
        willSet { objectWillChange.send() }
    }
    var pendingRemoteArchiveIDs: Set<String> { Set(remoteArchives.entries.filter { $0.value.pending }.keys) }
    private var syncedAgentPlaceholderIDs = Set<String>()
    private var remoteClients: [String: BrokerClient] = [:] {
        didSet {
            sidebarPresentationReadiness.invalidate()
            sidebarChanges.send()
        }
    }
    private var remoteStreams: [String: BrokerEventStream] = [:]
    private var remoteTasks: [String: Task<Void, Never>] = [:]
    private var remoteAttachments: [String: Task<Void, Never>] = [:]
    @Published private(set) var remoteBuildMismatch: [String: String] = [:]
    ///
    @Published private(set) var remoteLabels: [String: String] = [:]
    @Published private(set) var directoryRemotes: [DirectoryBindingPresentation.ActiveRemote] = []
    /// See [`RemoteCoreInstaller`].
    let remoteInstaller = RemoteCoreInstaller()
    let appUpdate = MacAppUpdate()
    @Published var requestedSettingsPage: SettingsPage?

    func dismissOnboarding() {
        if !settings.onboardingCompleted {
            settings.onboardingCompleted = true
        }
    }

    func copySanitizedDiagnostics() {
        let signedIn = sync.account != nil
        Task {
            await DiagnosticSummaryService.shared.copySanitizedSummary(syncSignedIn: signedIn)
        }
    }
    /// Native resources are owned by a View coordinator. The application facade
    /// supplies lifecycle actions; presentation receives scoped snapshots.
    let paneCoordinator = WorkspacePaneCoordinator()
    private var paneChanges: AnyCancellable?
    private var layoutIdentityChanges: AnyCancellable?

    var ctxAgentRemoteConfigurationTargets: [AgentStreamModel] {
        paneCoordinator.agents.values.filter { $0.agentRemote != nil && ($0.agentName == "texo-agent" || $0.agentTool == "texo-agent") }
            .sorted { ($0.agentRemote ?? "", $0.sessionID) < ($1.agentRemote ?? "", $1.sessionID) }
    }

    private var remoteAgentSettingsService: NativeRemoteAgentSettings?
    private var remoteAgentSettings: NativeRemoteAgentSettings {
        if let service=remoteAgentSettingsService {return service}
        let service=NativeRemoteAgentSettings(targets:{[weak self] scope in
        guard let self else {throw CocoaError(.fileReadUnknown)}
        try self.validateOnlineDraftSource(scope)
        let indexed=Dictionary(grouping:self.sessions,by:\.id)
        let local=self.paneCoordinator.agents.values.filter{$0.agentRemote==nil && ($0.agentName=="texo-agent" || $0.agentTool=="texo-agent")}
        return (self.ctxAgentRemoteConfigurationTargets+local).compactMap {stream in
            let matches=indexed[stream.sessionID] ?? []
            guard matches.count==1,let session=matches.first,!session.archived,
                  !session.isExternalReference,self.isSessionPresented(session.id) else {return nil}
            // Settings is global in Native: retain original opened targets
            // from every workspace; pin target ownership independently of the
            // Settings window's own source/workspace authority.
            let targetWorkspace=self.workspaces.owner(of:session.id) ?? "unowned",machine=session.origin?.name ?? "local"
            let history=self.sync.resolvedHistory
            let runtime=stream.remoteConfigurationRuntimeEpoch
            guard !self.isRemoteOffline(session),let core=self.brokerClient(forOrigin:session.origin?.name),
                  let host=session.hostIdentity,host==stream.hostIdentity,let witness=stream.nativeConnectionWitness() else {
                let unavailableParts: [String] = [
                    scope.nativeEpoch, scope.resource, scope.source, scope.workspace, self.creationAccount,
                    targetWorkspace, String(history.epoch), machine, session.rawID, String(session.createdAt),
                    String(describing: ObjectIdentifier(stream)), "unavailable",
                ]
                let id=RuntimeDraftRead.hash(unavailableParts.joined(separator:"\n"))
                return NativeRemoteAgentSettings.Target(id:id,recovery:id,machine:machine,session:session.rawID,cwd:stream.cwd ?? "",
                    created:session.createdAt,remote:session.origin != nil,runtimeEpoch:runtime,supportsReceipts:stream.supportsConfigurationReceipts,receipt:{_ in nil},query:{_ in},
                    configuration:stream.ctxAgentConfiguration,models:stream.models.map(\.id),connected:false,canSave:false,canFetch:false,loading:false,
                    source:{_ in throw CocoaError(.fileReadUnknown)},apply:{_,_ in false},refresh:{})
            }
            // Strong closures retain actual Model/Core/wire objects against
            // pointer ABA. Account/history epoch catches account A→B→A.
            let recoveryParts: [String] = [
                scope.nativeEpoch, scope.resource, scope.source, scope.workspace, self.creationAccount,
                targetWorkspace, String(history.epoch), history.state, String(describing: ObjectIdentifier(core)), machine,
                session.rawID, String(session.createdAt), host, witness.modelToken, runtime ?? "legacy",
            ]
            let recovery=RuntimeDraftRead.lengthPrefixedHash(recoveryParts)
            let id=RuntimeDraftRead.hash("\(recovery)\n\(witness.connectionToken)\n\(witness.generation)")
            return NativeRemoteAgentSettings.Target(id:id,recovery:recovery,machine:machine,session:session.rawID,cwd:stream.cwd ?? "",
                created:session.createdAt,remote:session.origin != nil,runtimeEpoch:runtime,supportsReceipts:stream.supportsConfigurationReceipts,
                receipt:{[stream] request in
                    guard let receipt=stream.configurationReceipts[request],receipt.sessionID==session.rawID else {return nil};return receipt
                },query:{[stream,witness] request in
                    if let runtime {_=stream.queryCtxAgentConfiguration(requestID:request,runtimeEpoch:runtime,witness:witness)}
                },configuration:stream.ctxAgentConfiguration,models:stream.models.map(\.id),
                connected:true,canSave:stream.canConfigureCtxAgent,canFetch:stream.canRefreshModels,loading:stream.modelCatalogLoading,
                source:{[core,stream,witness] expected in
                    guard stream.matchesNativeConnection(witness),stream.remoteConfigurationRuntimeEpoch==runtime else {throw CocoaError(.fileReadUnknown)}
                    let snapshot=try await core.runtimeDraftSnapshot()
                    guard stream.matchesNativeConnection(witness),stream.remoteConfigurationRuntimeEpoch==runtime else {throw CocoaError(.fileReadUnknown)}
                    // Core's opaque host admission and Native's socket/PID
                    // identity are different authorities. Pin BOTH, never
                    // compare their strings or substitute one for the other.
                    return try NativeRemoteAgentSettings.sourcePin(snapshot,session:session.rawID,created:session.createdAt,expected:expected)
                },apply:{[stream,witness] form,request in
                    guard stream.matchesNativeConnection(witness),stream.remoteConfigurationRuntimeEpoch==runtime else {return false}
                    return form.apply(using:stream,requestID:request,runtimeEpoch:request == nil ? nil:runtime)
                },refresh:{[stream,witness] in if stream.matchesNativeConnection(witness),stream.remoteConfigurationRuntimeEpoch==runtime {stream.refreshModels()}})
        }
    })
        remoteAgentSettingsService=service
        return service
    }
    func retireRemoteAgentSettings(client:String) {remoteAgentSettings.retire(client:client)}
    private var webPeekService: NativeWebPeek?
    func retireWebPeek(client: String) { webPeekService?.retire(client: client) }
    func webPeekCommand(_ scope: NativeWebPeek.Scope, command: [String: Any],
                        validate: @escaping @MainActor () throws -> Void) async throws -> [String: Any] {
        guard NativeBusinessHost.isHeadless else { throw CocoaError(.coderInvalidValue) }
        let check: @MainActor () throws -> Void = { [weak self] in
            guard let self else { throw CocoaError(.fileReadUnknown) }
            try validate()
            if !["close", "cancel-open"].contains(command["action"] as? String ?? "") { try self.validateOnlineDraftSource(scope) }
        }
        try check()
        if webPeekService == nil {
            webPeekService = NativeWebPeek(presentation: peek.useExternalPresentation(), resolve: { [weak self] scope, origin in
                guard let self else { throw CocoaError(.fileReadUnknown) }
                try self.validateOnlineDraftSource(scope)
                let matches = self.sessions.filter { $0.rawID == origin.session && ($0.origin?.name ?? "local") == origin.machine }
                guard origin.valid, let workspace = self.workspaces.list.first(where: { $0.id == scope.workspace }), matches.count == 1,
                      let session = matches.first,
                      session.createdAt == origin.created, session.kind.tag == origin.kind, !session.archived,
                      !session.isExternalReference, workspace.members.contains(session.id), !self.isRemoteOffline(session),
                      let core = self.brokerClient(forOrigin: session.origin?.name) else { throw CocoaError(.fileReadUnknown) }
                let snapshot = try await core.runtimeDraftSnapshot()
                try self.validateOnlineDraftSource(scope)
                guard snapshot.source == origin.source,
                      snapshot.sessions.filter({ $0.session == origin.session && $0.created == origin.created && $0.kind == origin.kind && !$0.archived }).count == 1,
                      let current = self.session(withID: session.id), current.createdAt == session.createdAt,
                      current.kind.tag == session.kind.tag, !current.archived, current.origin?.name == session.origin?.name,
                      self.workspaces.list.first(where: { $0.id == scope.workspace })?.members.contains(session.id) == true,
                      self.brokerClient(forOrigin: session.origin?.name) === core else { throw CocoaError(.fileReadUnknown) }
                let folder = workspace.layout.placement[session.id]
                let isWeb = session.kind.tag == "web"
                let profile = isWeb ? session.webProfile : workspace.resolvedWebProfile(of: folder)
                return NativeWebPeek.Target(origin: origin,
                    web: WebPeek.Origin(folder: folder, parent: isWeb ? session.id : nil, profile: profile,
                        profileName: profile.map { self.settings.webProfileName(token: $0) }, engine: .chromium, owner: session.id),
                    file: WebPeek.Origin(folder: folder, owner: session.id),
                    localPath: { [weak self] path in
                        guard let self else { throw CocoaError(.fileReadUnknown) }
                        guard path.hasPrefix("/"), !path.contains("\0") else { throw CocoaError(.coderInvalidValue) }
                        guard let remote = session.origin?.name else { return path }
                        // Same original remote reader and cache as openRemoteFile;
                        // no local reinterpretation of a remote absolute path.
                        let data = try await self.remoteFiles.data(remote: remote, path: path, limit: Self.remoteFileLimit)
                        return try RemoteFileCache().store(data, remote: remote, path: path).path
                    })
            })
        }
        return try await webPeekService!.handle(scope, command: command, validate: check)
    }
    func webRemoteAgentSettings(_ scope:NativeRemoteAgentSettings.Scope,command:[String:Any],validate:@escaping @MainActor () throws -> Void) async throws -> [String:Any] {
        let check:@MainActor () throws -> Void = {[weak self] in
            guard let self else {throw CocoaError(.fileReadUnknown)}
            try validate()
            // Exact old-editor cleanup only clears its transient key. It has
            // no read/send/connection authority after a source transition.
            if command["action"] as? String != "close" {try self.validateOnlineDraftSource(scope)}
        }
        return try await remoteAgentSettings.handle(scope,command:command,validate:check)
    }

    ///
    ///
    ///
    ///
    ///
    @Published private var sorts: [String: SortMode] = [:] {
        didSet { if sorts != oldValue { saveViewState() } }
    }
    @Published private var filters: [String: SessionFilter] = [:] {
        didSet { if filters != oldValue { saveViewState() } }
    }

    ///
    private func saveViewState(ordered:Bool = false) {
        let live = Set(workspaces.list.map(\.id))
        let value = SidebarViewState(filters: filters.filter { live.contains($0.key) },
                                     sorts: sorts.filter { live.contains($0.key) },layout:localLayoutState)
        let url = SidebarViewStateStore.defaultURL()
        let binding=persistenceRootBinding
        if ordered {
            let scope=workspaceCommandFeedbackScope ?? feedbackScope()
            workspacePersistence.enqueueOperation({
                guard let binding else {throw CocoaError(.fileReadUnknown)}
                try binding.check()
                guard SidebarViewStateStore.save(value,to:url) else {throw CocoaError(.fileWriteUnknown)}
                try binding.check()
            },completed:{ [weak self] error in
                guard let error else {return}
                DispatchQueue.main.async {
                    guard let self else {return}
                    self.fail(error,source:"workspace-save",scope:scope,title:L10n.tr("Layout not saved"),
                        guidance:L10n.tr("Your local changes are preserved. Try saving again."),recoveryTitle:"Retry Save",
                        recovery:{[weak self] in self?.workspacePersistence.retry()})
                }
            })
        } else {workspacePersistence.submitLatest(key:"view-state") {guard (try? binding?.check()) != nil else {return};SidebarViewStateStore.save(value,to:url)}}
    }

    var sort: SortMode {
        get { sort(in: activeWindow) }
        set { setSort(newValue, in: activeWindow) }
    }

    func sort(in window: WindowState) -> SortMode {
        sorts[workspaceID(of: window)] ?? .manual
    }

    func setSort(_ newValue: SortMode, in window: WindowState) {
        sorts[workspaceID(of: window)] = newValue
    }

    func sortBinding(in window: WindowState) -> Binding<SortMode> {
        Binding(get: { self.sort(in: window) }, set: { self.setSort($0, in: window) })
    }

    var filter: SessionFilter {
        get { filter(in: activeWindow) }
        set { setFilter(newValue, in: activeWindow) }
    }

    func filter(in window: WindowState) -> SessionFilter {
        var value = filters[workspaceID(of: window)] ?? SessionFilter()
        value.showArchived = false
        return value
    }

    func setFilter(_ newValue: SessionFilter, in window: WindowState) {
        filters[workspaceID(of: window)] = newValue
    }

    func updateFilter(in window: WindowState, _ change: (inout SessionFilter) -> Void) {
        var next = filter(in: window)
        change(&next)
        setFilter(next, in: window)
    }

    func filterBinding(in window: WindowState) -> Binding<SessionFilter> {
        Binding(get: { self.filter(in: window) }, set: { self.setFilter($0, in: window) })
    }

    ///
    var currentSessions: [Session] { sessions(in: activeWindow) }

    func sessions(in window: WindowState) -> [Session] {
        let members = workspaces[workspaceID(of: window)]?.members ?? []
        let presence = sessionPresence
        let overrides = sessionOperationFeedback.sessionOverrides
        return sidebarSessions.compactMap { session in
            guard members.contains(session.id) && presence.contains(session.id) else { return nil }
            return overrides.isEmpty ? session : presentedSession(session)
        }
    }

    ///
    ///
    var sessionCountsByWorkspace: [String: Int] {
        var counts: [String: Int] = [:]
        let presence = sessionPresence
        let workspaces = self.workspaces
        for session in sidebarSessions where presence.contains(session.id) {
            guard let owner = workspaces.owner(of: session.id) else { continue }
            counts[owner, default: 0] += 1
        }
        return counts
    }

    ///
    ///
    var tree: [TreeNode] { tree(in: activeWindow) }

    func sidebarDocuments(in window: WindowState) -> [String: [Session]] {
        let layout = layout(in: window)
        let filter = filter(in: window)
        var associated = agentDocumentsBySession().mapValues { $0.compactMap(\.session) }
        for (parent, children) in SessionHierarchy.children(in: sessions(in: window), layout: layout) {
            associated[parent, default: []].append(contentsOf: children)
        }
        return associated.mapValues { children in
            children.filter {
                filter.matches($0, priority: layout.priorityOf($0.id), tags: layout.tags(of: $0.id),
                    suspended: layout.isSuspended($0.id)) && filter.statusMatches(layout.statusOf($0.id))
            }
        }
    }

    func tree(in window: WindowState) -> [TreeNode] {
        Tree.build(
            layout: layout(in: window), sessions: sessions(in: window),
            externals: [], sort: sort(in: window), filter: filter(in: window),
            documents: sidebarDocuments(in: window)
        )
    }

    var rows: [Tree.Row] { rows(in: activeWindow) }

    func rows(in window: WindowState) -> [Tree.Row] {
        rows(of: tree(in: window), in: window)
    }

    ///
    func rows(of nodes: [TreeNode], in window: WindowState, excluding extraHidden: Set<String> = [],
              onFoldedSession: ((String, CollapsedAttention.Kind?) -> Void)? = nil) -> [Tree.Row] {
        let hidden = presentedHiddenSessionIDs.union(extraHidden)
        let rows = Tree.rows(nodes, expanded: expandedSessions, changes: changesBySession,
            documents: sidebarDocuments(in: window), documentExpansion: documentExpansion,
            subagents: subagentsBySession, hidden: hidden, onFoldedSession: onFoldedSession)
        guard !hidden.isEmpty else { return rows }
        return rows.filter { row in
            switch row.node {
            case let .session(session): !hidden.contains(session.id)
            case let .change(_, session): !hidden.contains(session)
            case let .subagent(_, session): !hidden.contains(session)
            default: true
            }
        }
    }

    ///
    func move(_ payload: DragPayload, toWorkspace workspace: String) {
        switch payload {
        case let .folder(id): move(folder: id, toWorkspace: workspace)
        case let .session(id): move(session: id, toWorkspace: workspace)
        case .external: break
        }
    }

    func inheritedWebProfile(of owner: BindingOwner) -> String? {
        switch owner {
        case let .folder(id): workspaces.current.resolvedWebProfile(of: layout.folder(id)?.parent)
        case .workspace: nil
        }
    }

    func container(of owner: BindingOwner) -> String? {
        switch owner {
        case let .folder(id): layout.folder(id)?.parent
        case .workspace: nil
        }
    }


    @Published var renamingWorkspace: String?

    ///
    private var lastSelection: [String: String] = [:]

    ///
    ///
    private var lastScrollY: [String: CGFloat] = [:]

    func sidebarScroll(of workspace: String) -> CGFloat? { lastScrollY[workspace] }

    func switchTo(workspace id: String) {
        switchTo(workspace: id, in: activeWindow)
    }

    ///
    ///
    func switchTo(workspace id: String, in window: WindowState) {
        guard workspaces.index(of: id) != nil else { return }
        if let other = self.window(showing: id), other !== window {
            bringToFront(other)
            return
        }
        let from = workspaceID(of: window)
        guard id != from else { return }
        if let selection = window.selection { lastSelection[from] = selection }
        else { lastSelection.removeValue(forKey: from) }
        if let y = windowCoordinator.host(for: window).sidebarScrollY { lastScrollY[from] = y }
        window.workspaceID = id
        paneHomes[id] = window.id
        if window === activeWindow { workspaces.currentID = id }
        renaming = nil
        renamingSession = nil
        renamingWorkspace = nil
        select(lastSelection[id].flatMap { stillThere($0, in: window) }, in: window)
        window.focusedColumn = .left
        if let session = selectedSession(in: window), !session.archived { preparePanel(for: session) }
        if let session = rightSession(in: window), !session.archived { preparePanel(for: session) }
        acknowledgeFocusedReview(in: window)
    }

    private func stillThere(_ text: String, in window: WindowState) -> String? {
        let workspace = workspaceID(of: window)
        if let tab = pendingSessionTabs[text] { return tab.workspace == workspace ? text : nil }
        return switch DragPayload(text: text) {
        case let .session(id)?:
            workspaces.owns(id, in: workspace) && sessions.contains { $0.id == id } ? text : nil
        case let .folder(id)?: layout(in: window).folder(id) != nil ? text : nil
        case .external?: String?.none
        case nil: String?.none
        }
    }

    func switchToNeighborWorkspace(_ step: Int) {
        let window = activeWindow
        guard let id = workspaces.neighbor(step, of: workspaceID(of: window)) else { return }
        switchTo(workspace: id, in: window)
    }

    func newWorkspace() {
        ProductTelemetry.shared.feature(.workspace)
        let id = workspaces.add(name: L10n.tr("New workspace"))
        switchTo(workspace: id)
        renamingWorkspace = id
    }

    func rename(workspace id: String, to name: String) {
        workspaces.rename(id, to: name)
        renamingWorkspace = nil
    }

    ///
    func removeWorkspace(_ id: String) {
        paneHomes.removeValue(forKey: id)
        lastSelection.removeValue(forKey: id)
        filters.removeValue(forKey: id)
        lastScrollY.removeValue(forKey: id)
        sorts.removeValue(forKey: id)
        let showing = window(showing: id)
        guard workspaces.remove(id) else {
            fail(L10n.tr("Keep at least one workspace"))
            return
        }
        guard let showing else { return }
        if let heir = unshownWorkspaceID(preferring: workspaces.currentID) {
            showing.workspaceID = heir
            paneHomes[heir] = showing.id
            if showing === activeWindow { workspaces.currentID = heir }
            select(lastSelection[heir].flatMap { stillThere($0, in: showing) }, in: showing)
            showing.focusedColumn = .left
        } else if let nsWindow = windowCoordinator.host(for: showing).window {
            nsWindow.close()
        } else {
            showing.workspaceID = workspaces.currentID
        }
    }


    private(set) var windows: [WindowState] = [] {
        didSet { sidebarChromeChanges.send() }
    }

    private let defaultWindow: WindowState

    private(set) var activeWindow: WindowState

    let windowCoordinator = WorkspaceWindowCoordinator()

    private var windowSinks: [UUID: AnyCancellable] = [:]

    var windowOpener: ((String) -> Void)?

    ///
    func register(_ window: WindowState) {
        guard !windows.contains(where: { $0 === window }) else { return }
        let wanted = window.workspaceID ?? workspaces.currentID
        let taken = windows.contains { workspaceID(of: $0) == wanted }
        if window.workspaceID == nil || taken {
            guard let free = unshownWorkspaceID(preferring: wanted) else {
                DispatchQueue.main.async { [weak self] in self?.windowCoordinator.host(for: window).window?.close() }
                return
            }
            window.workspaceID = free
        }
        windows.append(window)
        Breadcrumb.note("window+ \(window.id.uuidString.prefix(4)) workspace=\(window.workspaceID ?? "-") windows=\(windows.count)")
        if let id = window.workspaceID { paneHomes[id] = window.id }
        windowSinks[window.id] = window.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            self?.sidebarChromeChanges.send()
        }
        if activeWindow === defaultWindow { activate(window) }
    }

    func unregister(_ window: WindowState) {
        floatingTerminal.closeHost(window)
        floatingBrowser.closeHost(window)
        windowCoordinator.remove(window)
        window.agentLaunch?.cancel()
        window.agentLaunch = nil
        guard let i = windows.firstIndex(where: { $0 === window }) else { return }
        windows.remove(at: i)
        Breadcrumb.note("window- \(window.id.uuidString.prefix(4)) windows=\(windows.count)")
        windowSinks.removeValue(forKey: window.id)
        paneHomes = paneHomes.filter { $0.value != window.id }
        if activeWindow === window {
            activeWindow = windows.first ?? defaultWindow
            if let id = activeWindow.workspaceID { workspaces.currentID = id }
        }
        objectWillChange.send()
    }

    func activate(_ window: WindowState) {
        compositionChanges.send()
        if window !== defaultWindow, !windows.contains(where: { $0 === window }) {
            register(window)
            guard windows.contains(where: { $0 === window }) else { return }
        }
        acknowledgeFocusedReview(in: window)
        guard activeWindow !== window else { return }
        activeWindow = window
        scheduleIsolationWarmup()
        if let id = window.workspaceID, id != workspaces.currentID { workspaces.currentID = id }
        objectWillChange.send()
    }

    func window(showing workspace: String) -> WindowState? {
        windows.first { $0.workspaceID == workspace }
    }

    ///
    private var paneHomes: [String: UUID] = [:]

    private func paneHome(of workspace: String) -> WindowState? {
        if let shown = window(showing: workspace) { return shown }
        if let id = paneHomes[workspace], let home = windows.first(where: { $0.id == id }) {
            return home
        }
        return windows.isEmpty ? activeWindow : nil
    }

    ///
    ///
    func hostsPanes(of session: String, in window: WindowState) -> Bool {
        paneOwnershipCheckCount &+= 1
        guard let owner = workspaces.owner(of: session) else { return false }
        return paneHome(of: owner) === window
    }

    private func unshownWorkspaceID(preferring preferred: String) -> String? {
        if workspaces.index(of: preferred) != nil, window(showing: preferred) == nil { return preferred }
        return workspaces.list.first { window(showing: $0.id) == nil }?.id
    }

    func openInNewWindow(workspace id: String) {
        guard workspaces.index(of: id) != nil else { return }
        if let shown = window(showing: id) {
            bringToFront(shown)
            return
        }
        windowOpener?(id)
    }

    func bringToFront(_ window: WindowState) {
        windowCoordinator.host(for: window).bringToFront()
        activate(window)
    }

    func newWindow() {
        let id: String
        if let free = unshownWorkspaceID(preferring: workspaces.neighbor(1, of: workspaces.currentID) ?? "") {
            id = free
        } else {
            id = workspaces.add(name: L10n.tr("New workspace"))
            renamingWorkspace = id
        }
        windowOpener?(id)
    }

    func move(session id: String, toWorkspace workspace: String) {
        let previousTargets = workspaceMoveTargets
        defer { workspaceMoveTargets = previousTargets }
        guard let from = workspaces.owner(of: id), from != workspace, workspaces[workspace] != nil else { return }
        let sourceSessions = sidebarSessions.filter {
            !$0.archived && (workspaces[from]?.members.contains($0.id) ?? false)
        }
        let descendants = SessionHierarchy.attachedDescendants(
            of: id, in: sourceSessions, layout: workspaces[from]?.layout ?? SidebarLayout()
        ).map(\.id)
        let moved = [id] + descendants
        for sessionID in moved {
            if let target = operationTarget(DragPayload.session(sessionID)) {
                workspaceMoveTargets.insert(target)
            }
        }
        creationPlacementOverrides.formUnion(moved)
        var updated = workspaces
        for sessionID in moved {
            updated.move(session: sessionID, to: workspace)
        }
        workspaces = updated
        if let current = selection, moved.contains(where: { DragPayload.session($0).text == current }) {
            selection = nil
        }
    }

    ///
    func move(folder id: String, toWorkspace workspace: String) {
        let previousTargets = workspaceMoveTargets
        if let target = operationTarget(DragPayload.folder(id)) { workspaceMoveTargets.insert(target) }
        defer { workspaceMoveTargets = previousTargets }
        guard workspaces.owner(ofFolder: id) != workspace else { return }
        let originalMembers=workspaces.owner(ofFolder:id).flatMap {workspaces[$0]?.members} ?? []
        workspaces.move(folder: id, to: workspace)
        creationPlacementOverrides.formUnion(originalMembers.intersection(workspaces[workspace]?.members ?? []))
        if let current = selection, stillThere(current, in: activeWindow) == nil { selection = nil }
    }

    ///
    ///
    private func claimUnownedSessions() {
        var updated = workspaces
        var claimed: Set<String> = []
        let sharedDesktops = !ignoreSyncedWorkspaceLayoutForProbe
            ? Set(WebCredentialVault.shared.readSnapshot.remotes
                .filter { $0.desktop && $0.relayName != nil }.map(\.name)) : []
        for session in sidebarSessions where !removedSessionIDs.contains(session.id)
            && updated.owner(of: session.id) == nil && !session.isTUIViewHelper {
            let ownedBySync = !ignoreSyncedWorkspaceLayoutForProbe
                && workspaceSyncIdentity.canonical(session.id).map {
                    WebCredentialVault.shared.readSnapshot.ownedSessions.contains($0)
                } == true
            let isSharedDesktopOrigin = session.origin.map { sharedDesktops.contains($0.name) } == true
            switch SessionCreationPlacement.adoptionDecision(
                ownedBySync: ownedBySync,
                isSharedDesktopOrigin: isSharedDesktopOrigin,
                placement: session.creationPlacement,
                hintedWorkspace: session.creationWorkspace
            ) {
            case .deferToRemote:
                continue
            case let .adoptPlacement(placement):
                if updated.adopt(session.id, at: placement) { claimed.insert(session.id) }
            case let .adoptWorkspace(hinted):
                guard updated[hinted] != nil else { continue }
                if updated.adopt(session.id, into: hinted) { claimed.insert(session.id) }
            case .adoptDefaultInbox:
                if let inbox = updated.list.first?.id, updated.adopt(session.id, into: inbox) {
                    claimed.insert(session.id)
                }
            }
        }
        if !claimed.isEmpty {
            automaticWorkspaceClaims = claimed
            defer { automaticWorkspaceClaims = [] }
            workspaces = updated
        }
    }


    func submitRename(session id: String, to title: String) {
        let sanitized = Session.sanitizeTitle(title)
        guard !sanitized.isEmpty else { renamingSession = nil; return }
        guard let prepared = prepareRenameSession(id, title: sanitized) else { return }
        Task { [weak self] in
            await self?.performRenameSession(id, title: sanitized, token: prepared.token, scope: prepared.scope)
        }
    }

    func rename(session id: String, to title: String) async {
        let sanitized = Session.sanitizeTitle(title)
        guard !sanitized.isEmpty else { renamingSession = nil; return }
        await renameSession(id, title: sanitized)
    }

    func restoreAutomaticName(session id: String) async { await renameSession(id, title: nil) }

    private func prepareRenameSession(_ id: String, title: String?) -> (token: UUID, scope: FeedbackScope)? {
        let scope = feedbackScope(session: id)
        renamingSession = nil
        guard let initial = self.session(withID: id) else { return nil }
        let expected = initial.applyingRename(title)
        if initial.title == expected.title && initial.renamed == expected.renamed {
            feedback.resolve(source: "rename:\(id)")
            return nil
        }
        let token = sessionOperationFeedback.beginRename(
            sessionID: id,
            override: title.map(SessionOperationFeedback.TitleOverride.manual) ?? .automatic
        )
        return (token, scope)
    }

    private func renameSession(_ id: String, title: String?) async {
        guard let prepared = prepareRenameSession(id, title: title) else { return }
        await performRenameSession(id, title: title, token: prepared.token, scope: prepared.scope)
    }

    private func performRenameSession(_ id: String, title: String?, token: UUID, scope: FeedbackScope) async {
        defer { sessionOperationFeedback.finishRename(sessionID: id, token: token) }
        do {
            guard let route = route(id) else { throw BrokerClient.ClientError.failed(L10n.tr("Origin machine disconnected")) }
            guard case .ok = try await route.client.request(.renameSession(session: route.id, title: title)) else {
                throw BrokerClient.ClientError.failed(L10n.tr("Rename was not acknowledged"))
            }
            if sessionOperationFeedback.isCurrentRename(sessionID: id, token: token),
               let current = self.session(withID: id) {
                let updated = current.applyingRename(title)
                if updated != current { storeSession(updated) }
                if let origin = updated.origin {
                    recordRemoteEvent(.sessionChanged(updated), from: origin)
                    persistRemoteDirectory()
                }
            }
            feedback.resolve(source: "rename:\(id)")
        } catch {
            guard sessionOperationFeedback.isCurrentRename(sessionID: id, token: token) else { return }
            guard !FeedbackText.isCancellation(error) else { return }
            fail(L10n.tr("Rename failed: %@", String(describing: error)), source: "rename:\(id)", scope: scope, title: L10n.tr("Rename unconfirmed"),
                guidance: title.map { L10n.tr("The original name is displayed again. You can retry renaming it to “%@”.", $0) } ?? L10n.tr("The original name is displayed again. You can retry restoring automatic naming."),
                recoveryTitle: "Retry") { [weak self] in
                    guard let self, self.session(withID: id) != nil else { return }
                    Task { await self.renameSession(id, title: title) }
                }
        }
    }

    func setPriority(_ value: SidebarLayout.Priority, for session: String) {
        layout.setPriority(value, for: session)
    }

    ///
    func togglePriority(_ value: SidebarLayout.Priority, for session: String) {
        layout.setPriority(layout.priorityOf(session) == value ? .none : value, for: session)
    }


    ///
    func status(of node: String, in window: WindowState? = nil) -> SidebarLayout.Status? {
        layout(in: window ?? activeWindow).statusOf(node)
    }

    func setStatus(_ value: SidebarLayout.Status?, for node: String, in window: WindowState? = nil) {
        updateLayout(in: window) { $0.setStatus(value, for: node) }
    }

    func advanceStatus(_ node: String, in window: WindowState? = nil) {
        updateLayout(in: window) { $0.advanceStatus(node) }
    }


    func isSuspended(_ session: String, in window: WindowState? = nil) -> Bool {
        layout(in: window ?? activeWindow).isSuspended(session)
    }

    ///
    func setSuspended(_ value: Bool, for session: String, in window: WindowState? = nil) {
        updateLayout(in: window) { $0.setSuspended(value, for: session) }
    }

    func toggleSuspended(_ session: String, in window: WindowState? = nil) {
        updateLayout(in: window) { $0.toggleSuspended(session) }
    }


    func note(of session: String, in window: WindowState? = nil) -> SidebarLayout.Note? {
        layout(in: window ?? activeWindow).note(of: session)
    }

    func noteText(of session: String, in window: WindowState? = nil) -> String {
        layout(in: window ?? activeWindow).noteText(of: session)
    }

    ///
    func setNote(_ text: String?, for session: String, in window: WindowState? = nil) {
        updateLayout(in: window) { $0.setNote(text, for: session) }
        notingSession = nil
    }


    ///
    var knownTags: [String] { layout.allTags }

    func toggleTag(_ tag: String, for session: String, in window: WindowState? = nil) {
        updateLayout(in: window) { $0.toggleTag(tag, for: session) }
    }

    func setTagColor(_ color: SidebarLayout.TagColor?, for tag: String, in window: WindowState) {
        updateLayout(in: window) { $0.setTagColor(color, for: tag) }
    }

    ///
    func addTag(_ raw: String, to session: String) {
        guard let tag = SidebarLayout.normalizedTag(raw) else { return }
        layout.addTags([tag], to: session)
    }

    ///
    func forgetTag(_ tag: String) {
        layout.forgetTag(tag)
        for id in filters.keys { filters[id]?.tags.remove(tag) }
    }

    @Published var taggingSession: String?
    private(set) var taggingWindowID: UUID?
    private var taggingWorkspaceID: String?
    ///
    ///
    var newTagDraft = ""

    ///
    @Published private(set) var probeChurn = 0
    func churnForProbe() { probeChurn &+= 1 }

    func beginTagging(_ session: String, in window: WindowState? = nil) {
        let window = window ?? activeWindow
        taggingWindowID = window.id
        taggingWorkspaceID = workspaceID(of: window)
        taggingSession = session
        newTagDraft = ""
    }

    func commitNewTag(_ draft: String? = nil, color: SidebarLayout.TagColor? = nil) {
        newTagDraft = draft ?? newTagDraft
        if let session = taggingSession, let owner = taggingWorkspaceID,
           let tag = SidebarLayout.normalizedTag(newTagDraft) {
            workspaces.updateLayout(of: owner) {
                $0.addTags([tag], to: session)
                $0.setTagColor(color, for: tag)
            }
        }
        taggingSession = nil
        newTagDraft = ""
    }

    func toggleFilterTag(_ tag: String, in window: WindowState? = nil) {
        updateFilter(in: window ?? activeWindow) {
            if $0.tags.contains(tag) { $0.tags.remove(tag) } else { $0.tags.insert(tag) }
        }
    }

    @Published private(set) var searchFocusRequests = 0

    func focusSearch() { searchFocusRequests += 1 }

    ///
    @Published private(set) var paneFocusRequests = 0

    func focusPane() { paneFocusRequests += 1 }

    @Published private(set) var sidebarFocusRequests = 0
    func focusSidebar() { sidebarFocusRequests += 1 }

    ///
    func open(_ session: Session, in window: WindowState? = nil) {
        guard isSessionPresented(session.id) else { return }
        let window = window ?? activeWindow
        openedChange = nil
        openedSubagent = nil
        window.focusedColumn = session.id == rightSessionID(in: window) ? .right : .left
        select(DragPayload.session(session.id).text, in: window)
        if !session.archived { schedulePanelPreparation(session, in: window) }
        acknowledge(session)
        if case .waiting = session.state {
            sendSessionAcknowledgement(session.id)
        }
        focusPane()
        guard !session.archived, session.isDead, !restartingSessions.contains(session.id) else {
            return
        }
        Task { await restart(session) }
    }

    func isRestarting(_ session: Session) -> Bool {
        restartingSessions.contains(session.id)
    }

    ///
    private var autoRestartedStreams: Set<String> = []

    func autoRestartStream(_ session: Session) async {
        guard !session.archived, session.isDead,
              autoRestartedStreams.insert(session.id).inserted
        else { return }
        await restart(session)
    }


    ///
    func pinToRightColumn(_ session: Session, in window: WindowState? = nil) {
        let window = window ?? activeWindow
        guard !session.archived, workspaces.owns(session.id, in: workspaceID(of: window)) else { return }
        guard session.id != rightSessionID(in: window) else {
            focusColumn(.right, in: window)
            return
        }
        preparePanel(for: session)
        if window.leftSessionID == session.id { window.leftSessionID = nil }
        var layout = layout(in: window)
        layout.rightPane = session.id
        setLayout(layout, in: window)
        focusColumn(.right, in: window)
    }

    func closeRightColumn(in window: WindowState? = nil) {
        let window = window ?? activeWindow
        guard let closed = rightSessionID(in: window) else { return }
        var layout = layout(in: window)
        layout.rightPane = nil
        setLayout(layout, in: window)
        if selectedSessionID(in: window) == closed {
            select(window.leftSessionID.map { DragPayload.session($0).text }, in: window)
        }
        window.focusedColumn = .left
        focusPane()
    }

    func focusColumn(_ column: PaneColumn, in window: WindowState? = nil) {
        let window = window ?? activeWindow
        let target: PaneColumn = (column == .right && rightSession(in: window) == nil) ? .left : column
        guard target != window.focusedColumn else { return }
        window.focusedColumn = target
        focusPane()
        acknowledgeFocusedReview(in: window)
    }

    @Published private var draggingRightFraction: Double?

    var rightColumnFraction: Double { rightColumnFraction(in: activeWindow) }

    func rightColumnFraction(in window: WindowState) -> Double {
        (window === activeWindow ? draggingRightFraction : nil)
            ?? layout(in: window).resolvedRightPaneFraction
    }

    ///
    func dragRightColumn(to fraction: Double) {
        draggingRightFraction = clampedRightFraction(fraction)
    }

    func commitRightColumnFraction(in window: WindowState? = nil) {
        let window = window ?? activeWindow
        guard let fraction = draggingRightFraction else { return }
        draggingRightFraction = nil
        var updated = layout(in: window)
        guard fraction != updated.rightPaneFraction else { return }
        updated.rightPaneFraction = fraction
        setLayout(updated, in: window)
    }

    private func clampedRightFraction(_ value: Double) -> Double {
        let range = SidebarLayout.rightPaneFractionRange
        return min(max(value, range.lowerBound), range.upperBound)
    }

    lazy var sendSessionAcknowledgement: (String) -> Void = { [weak self] id in
        self?.report(id) { .acknowledgeSession(session: $0) }
    }

    ///
    private func acknowledgeFocusedReview(in window: WindowState, incoming: Session? = nil) {
        guard windowCoordinator.existingHost(for: window)?.window?.isKeyWindow == true,
              let focused = window.focusedColumn == .right ? rightSession(in: window) : leftSession(in: window),
              openedChange?.session != focused.id, openedSubagent?.session != focused.id,
              incoming == nil || incoming?.id == focused.id,
              AttentionQueue.kind(of: (incoming ?? focused).state) == .review else { return }
        sendSessionAcknowledgement(focused.id)
    }

    func acknowledge(_ session: Session) { updateAttention { $0.acknowledge(session) } }

    private func updateAttention(_ mutation: (inout Attention) -> Void) {
        var next = attention
        mutation(&next)
        if next != attention { attention = next }
    }

    func wantsAttention(_ session: Session) -> Bool { attention.wantsAttention(session) }


    var attentionQueue: [AttentionEntry] {
        AttentionQueue.build(
            sessions: sessionOperationFeedback.hiddenSessionIDs.isEmpty ? sidebarSessions
                : { let presence = sessionPresence; return sidebarSessions.filter { presence.contains($0.id) } }(),
            priorityOf: { [self] id in priority(ofSession: id) },
            since: { [attention] id in attention.waitingSince(id) },
            seen: { [attention] id in attention.hasSeen(id) }
        )
    }

    var attentionByWorkspace: [String: [AttentionEntry]] {
        AttentionQueue.byOwner(attentionQueue) { [workspaces] id in workspaces.owner(of: id) }
    }

    var currentAttentionQueue: [AttentionEntry] { attentionQueue(in: activeWindow) }

    private func validateOfflineSource(source: String, workspace: String) throws {
        guard let owner=workspaceCommandOwner,workspaces[workspace] != nil,workspace.utf8.count<=256,
              source.utf8.count<=2048,let bytes=source.data(using:.utf8),
              let requested=try JSONSerialization.jsonObject(with:bytes) as? [String],
              let identity=try layoutTransactions.existingIdentity(account:creationAccount),
              requested==[identity.account,identity.resource,identity.target] else {throw CocoaError(.fileReadUnknown)}
        try owner.check()
    }
    /// Scalar authority check only. Never initializes a layout identity or
    /// resolves a history account/machine key from a business read handler.
    private func validateOnlineDraftSource(_ scope:AgentDraftHandoff.Scope) throws {
        guard let owner=workspaceCommandOwner,scope.valid,owner.resource==scope.resource,workspaces[scope.workspace] != nil else {throw CocoaError(.fileReadUnknown)}
        try owner.check()
        if sync.resolvedHistory.state=="resolving" {throw AgentDraftHandoffService.Unavailable.resolving}
        guard let bytes=scope.source.data(using:.utf8),let requested=try JSONSerialization.jsonObject(with:bytes) as? [String],
              let actual=try layoutTransactions.existingIdentity(account:creationAccount),
              requested.count==3,zip(requested,[actual.account,actual.resource,actual.target]).allSatisfy({RuntimeDraftRead.equal($0.0,$0.1)}) else {throw CocoaError(.fileReadUnknown)}
    }
    private func onlineDraftTarget(scope:AgentDraftHandoff.Scope,runtime:RuntimeDraftRead.Attach) throws -> AgentDraftHandoffService.Resolution {
        try validateOnlineDraftSource(scope)
        guard sidebarPresentationReadiness.state == .ready,brokerLink.isConnected else {return .unavailable}
        // The identity is matched against actual Model objects. No cached DTO,
        // alias, lowercasing, nativeID prefix or Main host can manufacture one.
        let found=sessions.filter {session in
            RuntimeDraftRead.equal(session.rawID,runtime.session) && RuntimeDraftRead.equal(session.origin?.name ?? "local",runtime.machine)
        }
        guard found.count==1,let session=found.first,session.createdAt==runtime.created,session.kind.tag=="agent_stream",!session.archived,
              !session.isExternalReference,isSessionPresented(session.id),!isRemoteOffline(session),
              workspaces.owner(of:session.id)==scope.workspace,let nativeHost=session.hostIdentity,
              let core=brokerClient(forOrigin:session.origin?.name) else {return .unavailable}
        let history=sync.resolvedHistory
        let identity:String
        if history.state=="unscoped",history.replica==nil {
            identity=AgentTextDraftStore.identity(sessionID:session.id,replicaScope:nil,canonical:nil)
        } else if history.state=="resolved",let replica=history.replica,let canonical=resolvedWorkspaceSyncIdentity?.canonical(session.id) {
            identity=AgentTextDraftStore.identity(sessionID:session.id,replicaScope:replica.scope,canonical:canonical)
        } else {return history.state=="unavailable" ? .unavailable:.resolving}
        let replicaToken = history.replica.map { String(describing: ObjectIdentifier($0)) } ?? "none"
        let revision=RuntimeDraftRead.lengthPrefixedHash([
            settings.syncServer, creationAccount, history.state, String(history.epoch), replicaToken, identity,
        ])
        let value=AgentDraftHandoff.Target(nativeID:session.id,created:session.createdAt,identity:identity,resolutionToken:revision,
            coreToken:String(describing:ObjectIdentifier(core)),nativeHost:nativeHost)
        // Captured strongly by the service's finite offer/unknown pin. Neither
        // callback can connect, reopen, query another Core, or start a service.
        return .ready(.init(value:value,snapshot:{[core] in try await core.runtimeDraftSnapshot()},proof:{[core] origin,query in
            try await core.runtimeDraftProof(origin:origin,query:query)
        }))
    }
    func webOnlineDraftCommand(scope:AgentDraftHandoff.Scope,command:[String:Any],validate:@escaping @MainActor () throws -> Void) async throws -> [String:Any] {
        let check:@MainActor () throws -> Void = {[weak self] in
            guard let self else {throw CocoaError(.fileReadUnknown)}
            try validate();try self.validateOnlineDraftSource(scope)
        }
        return await onlineDraftHandoff.handle(scope:scope,command:command,validate:check)
    }

    /// Original Model values only: no connection or history initialization.
    private func nativeAgentConnectionSession(scope:NativeAgentConnection.Scope,origin:RuntimeDraftRead.Origin,requireHost:Bool=true)throws -> (session:Session,core:BrokerClient,identity:String,revision:String) {
        try validateOnlineDraftSource(scope)
        guard origin.valid,origin.kind=="agent_stream",sidebarPresentationReadiness.state == .ready,brokerLink.isConnected else {throw CocoaError(.fileReadUnknown)}
        let found=sessions.filter {RuntimeDraftRead.equal($0.rawID,origin.session) && RuntimeDraftRead.equal($0.origin?.name ?? "local",origin.machine)}
        guard found.count==1,let session=found.first,session.createdAt==origin.created,session.kind.tag=="agent_stream",!session.archived,
              !session.isExternalReference,!isRemoteOffline(session),
              workspaces.owner(of:session.id)==scope.workspace,let core=brokerClient(forOrigin:session.origin?.name),
              !requireHost || isSessionPresented(session.id) && session.hostIdentity != nil else {throw CocoaError(.fileReadUnknown)}
        let history=sync.resolvedHistory
        let identity:String
        if history.state=="unscoped",history.replica==nil {
            identity=AgentTextDraftStore.identity(sessionID:session.id,replicaScope:nil,canonical:nil)
        } else if history.state=="resolved",let replica=history.replica,let canonical=resolvedWorkspaceSyncIdentity?.canonical(session.id) {
            identity=AgentTextDraftStore.identity(sessionID:session.id,replicaScope:replica.scope,canonical:canonical)
        } else {throw CocoaError(.fileReadUnknown)}
        let replicaToken = history.replica.map { String(describing: ObjectIdentifier($0)) } ?? "none"
        let revision=RuntimeDraftRead.lengthPrefixedHash([
            settings.syncServer, creationAccount, history.state, String(history.epoch), replicaToken, identity,
        ])
        return (session,core,identity,revision)
    }
    private func nativeAgentConnectionTarget(scope:NativeAgentConnection.Scope,origin:RuntimeDraftRead.Origin)throws -> NativeAgentConnectionService.Resolution {
        if sync.resolvedHistory.state=="resolving" {return .resolving}
        let current=try nativeAgentConnectionSession(scope:scope,origin:origin),session=current.session
        guard let stream=agentStreamModel(for:session) else {return .unopened}
        guard let witness=stream.nativeConnectionWitness(),let nativeHost=session.hostIdentity,RuntimeDraftRead.equal(stream.hostIdentity,nativeHost) else {return .connecting}
        let core=current.core
        let value=NativeAgentConnection.Target(nativeID:session.id,created:session.createdAt,identity:current.identity,resolutionToken:current.revision,
            modelToken:witness.modelToken,connectionToken:witness.connectionToken,generation:witness.generation,
            coreToken:String(describing:ObjectIdentifier(core)),nativeHost:nativeHost)
        return .ready(.init(value:value,canPrompt:{[stream] in stream.canNativePreparedPrompt},snapshot:{[core] in try await core.runtimeDraftSnapshot()},proof:{[core] origin,query in
            try await core.runtimeDraftProof(origin:origin,query:query)
        },send:{[stream,witness] text,requestID in try stream.sendNativePreparedPrompt(text,requestID:requestID,witness:witness)},observe:{[stream,witness] cursor,observer in
            stream.observeNativeConnection(cursor:cursor,observer:observer,witness:witness)
        },endObservation:{[stream,witness] observer in stream.retireNativeConnectionObserver(observer,witness:witness)},
        attachmentQueue:{[stream,witness] in stream.nativeAttachmentQueue(witness:witness)},
        importAttachments:{[stream,witness] urls,admission,completion in stream.importNativeAttachments(urls:urls,witness:witness,admission:admission,completion:completion)},
        removeAttachment:{[stream,witness] id in stream.removeNativeAttachment(id,witness:witness)},
        attachmentSubmission:{[stream,witness] in stream.nativeAttachmentSubmission(witness:witness)},
        sendAttachments:{[stream,witness] text,id,basis in stream.sendNativeAttachments(text,requestID:id,basis:basis,witness:witness)},
        commandSubmission:{[stream,witness] in stream.nativeCommandSubmission(witness:witness)},
        sendCommand:{[stream,witness] text,id,basis in stream.sendNativeCommand(text,requestID:id,basis:basis,witness:witness)},
        steerOffer:{[stream,witness] in stream.nativePreparedSteer(witness:witness)},
        sendSteer:{[stream,witness] text,id,basis in try stream.sendNativePreparedSteer(text,requestID:id,basis:basis,witness:witness)},
        steerHistory:{[core] origin,epoch in try await core.nativeStopHistory(origin:origin,epoch:epoch)},
        proofReadCurrent:{[weak self,core] readScope,readOrigin in
            guard let self,readOrigin==origin else {throw CocoaError(.fileReadUnknown)}
            let read=try self.nativeAgentConnectionSession(scope:readScope,origin:readOrigin,requireHost:false)
            guard read.core === core,RuntimeDraftRead.equal(read.session.id,session.id),
                  RuntimeDraftRead.equal(read.identity,current.identity),RuntimeDraftRead.equal(read.revision,current.revision) else {throw CocoaError(.fileReadUnknown)}
        },
        stopOffer:{[stream,witness] in stream.nativeStop(witness:witness)},
        cancelStop:{[stream,witness] request in stream.stopNative(request,witness:witness)},
        stopReadCurrent:{[weak self,core] readScope,readOrigin in
            guard let self,readOrigin==origin else {throw CocoaError(.fileReadUnknown)}
            let read=try self.nativeAgentConnectionSession(scope:readScope,origin:readOrigin,requireHost:false)
            guard read.core === core,RuntimeDraftRead.equal(read.session.id,session.id),
                  RuntimeDraftRead.equal(read.identity,current.identity),RuntimeDraftRead.equal(read.revision,current.revision) else {throw CocoaError(.fileReadUnknown)}
        },
        stopHistory:{[core] origin,epoch,_ in try await core.nativeStopHistory(origin:origin,epoch:epoch)},
        approval:{[stream,witness] in stream.nativeApproval(witness:witness)},
        decideApproval:{[stream,witness] request in stream.decideNativeApproval(request,witness:witness)},
        approvalReadCurrent:{[weak self,core] readScope,readOrigin in
            guard let self,readOrigin==origin else {throw CocoaError(.fileReadUnknown)}
            let read=try self.nativeAgentConnectionSession(scope:readScope,origin:readOrigin,requireHost:false)
            guard read.core === core,RuntimeDraftRead.equal(read.session.id,session.id),
                  RuntimeDraftRead.equal(read.identity,current.identity),RuntimeDraftRead.equal(read.revision,current.revision) else {throw CocoaError(.fileReadUnknown)}
        },
        approvalHistory:{[core] origin,epoch,before in try await core.nativeApprovalHistory(origin:origin,epoch:epoch,before:before)},
        selection:{[stream,witness] in stream.nativeSelectionState(witness:witness)},
        select:{[stream,witness] request in stream.selectNative(request,witness:witness)},
        question:{[stream,witness] in stream.nativeQuestion(witness:witness)},
        answerQuestion:{[stream,witness] request in stream.answerNativeQuestion(request,witness:witness)},
        questionReadCurrent:{[weak self,core] readScope,readOrigin in
            guard let self,readOrigin==origin else {throw CocoaError(.fileReadUnknown)}
            let read=try self.nativeAgentConnectionSession(scope:readScope,origin:readOrigin,requireHost:false)
            guard read.core === core,RuntimeDraftRead.equal(read.session.id,session.id),
                  RuntimeDraftRead.equal(read.identity,current.identity),RuntimeDraftRead.equal(read.revision,current.revision) else {throw CocoaError(.fileReadUnknown)}
        },
        questionHistory:{[core] origin,epoch,before in try await core.nativeQuestionHistory(origin:origin,epoch:epoch,before:before)}))
    }
    private func preflightNativeAgentConnection(scope:NativeAgentConnection.Scope,origin:RuntimeDraftRead.Origin) async throws -> NativeAgentConnectionService.Admission {
        let original=try nativeAgentConnectionSession(scope:scope,origin:origin)
        let snapshot=try await original.core.runtimeDraftSnapshot()
        guard NativeAgentConnection.permitsRead(origin,snapshot:snapshot) else {throw CocoaError(.fileReadUnknown)}
        return {[weak self,core=original.core] in
            guard let self else {throw CocoaError(.fileReadUnknown)}
            let current=try self.nativeAgentConnectionSession(scope:scope,origin:origin)
            guard current.core === core,RuntimeDraftRead.equal(current.identity,original.identity),RuntimeDraftRead.equal(current.revision,original.revision),
                  let currentHost=current.session.hostIdentity,let originalHost=original.session.hostIdentity,
                  RuntimeDraftRead.equal(currentHost,originalHost) else {throw CocoaError(.fileReadUnknown)}
        }
    }
    private func acquireNativeAgentConnection(scope:NativeAgentConnection.Scope,origin:RuntimeDraftRead.Origin,admission:@MainActor ()throws->Void) async throws {
        try admission()
        let current=try nativeAgentConnectionSession(scope:scope,origin:origin)
        // Same GUI cache and lifecycle; never creates/restarts a Core session.
        prepareAgentStreamPane(for:current.session)
        guard let original=agentStreamModel(for:current.session) else {throw CocoaError(.fileReadUnknown)}
        let until=Date().addingTimeInterval(8)
        while Date()<until {
            try Task.checkCancellation();try admission()
            let next=try nativeAgentConnectionSession(scope:scope,origin:origin)
            guard RuntimeDraftRead.equal(next.identity,current.identity),RuntimeDraftRead.equal(next.revision,current.revision),next.core === current.core,
                  agentStreamModel(for:next.session) === original,let nextHost=next.session.hostIdentity,let previousHost=current.session.hostIdentity,RuntimeDraftRead.equal(nextHost,previousHost) else {throw CocoaError(.fileReadUnknown)}
            if original.nativeConnectionWitness() != nil {return}
            try await Task.sleep(for:.milliseconds(20))
        }
        throw CocoaError(.fileReadUnknown)
    }
    func retireNativeAgentObservations(client:String) {nativeAgentConnectionCommands.retireObservations(client:client)}
    func webNativeAttachmentPicker(scope:NativeAgentConnection.Scope,command:[String:Any],validate:@escaping @MainActor ()throws->Void) async -> [String:Any] {
        await nativeAgentConnectionCommands.handleAttachmentPicker(scope:scope,command:command,validate:{[weak self] in guard let self else {throw CocoaError(.fileReadUnknown)};try validate();try self.validateOnlineDraftSource(scope)})
    }
    func webNativeAgentCommand(scope:NativeAgentConnection.Scope,command:[String:Any],validate:@escaping @MainActor ()throws->Void) async throws -> [String:Any] {
        let check:@MainActor ()throws->Void = {[weak self] in
            guard let self else {throw CocoaError(.fileReadUnknown)};try validate()
            // Exact old-document/source presentation cleanup grants no read,
            // send, connection or Store authority. Host lease still validates.
            if command["action"] as? String != "native-agent-unobserve" {try self.validateOnlineDraftSource(scope)}
        }
        return await nativeAgentConnectionCommands.handle(scope:scope,command:command,validate:check)
    }

    func offlineTarget(source: String, workspace: String, nativeID: String, created: UInt64) throws -> OfflineSessionTarget {
        try validateOfflineSource(source:source,workspace:workspace)
        guard sidebarPresentationReadiness.state == .ready,brokerLink.isConnected,let client,
              let session=sidebarSessions.first(where:{$0.id==nativeID}),session.createdAt==created,
              !session.isExternalReference,isSessionPresented(nativeID),isRemoteOffline(session),
              workspaces.owner(of:nativeID)==workspace,let origin=session.origin else {throw CocoaError(.fileReadUnknown)}
        let history=sync.resolvedHistory
        let identity=history.replica == nil ? nil : resolvedWorkspaceSyncIdentity?.canonical(session.id)
        let target=AttachTarget.viaBroker(socket:origin.socket,session:session.rawID)
        let panelIdentity="\(history.replica.map {$0.scope+"/"} ?? "")\(String(describing:target))/\(session.id)"
        return OfflineSessionTarget(session:session,history:history,historyIdentity:identity,panelIdentity:panelIdentity,
            remote:remotes.first(where:{$0.name==origin.name}),core:client,source:source,workspace:workspace)
    }
    func offlineReconnectCurrent(_ target: OfflineSessionTarget) -> Bool {
        guard (try? validateOfflineSource(source:target.source,workspace:target.workspace)) != nil,
              client === target.core,brokerLink.isConnected,let remote=target.remote,
              let actual=remotes.first(where:{$0.name==remote.name}),actual.name==remote.name,actual.host==remote.host,
              actual.texoHome==remote.texoHome,actual.texoBin==remote.texoBin,actual.auto==remote.auto,!actual.isSelf,
              workspaces.owner(of:target.session.id)==target.workspace,
              let session=session(withID:target.session.id),session.createdAt==target.session.createdAt,
              session.kind==target.session.kind,session.origin?.name==target.session.origin?.name else {return false}
        let history=sync.resolvedHistory
        return history==target.history
    }
    func offlineConnect(_ target: OfflineSessionTarget) async throws -> Remote {
        guard offlineReconnectCurrent(target),let name=target.remote?.name,
              case let .remote(value)=try await requestRemoteConnection(true,name:name,using:target.core) else {throw CocoaError(.fileReadUnknown)}
        return value
    }
    func offlineConnectionObservation(nativeID: String, created: UInt64) -> [String:Any] {
        guard let session=session(withID:nativeID),session.createdAt==created,let name=session.origin?.name,
              let remote=remotes.first(where:{$0.name==name}) else {return ["state":"unavailable"]}
        let state: String
        switch remote.state {case .down:state="down";case .connecting:state="connecting";case .up:state="connected";case .failed:state="failed"}
        return ["state":state,"offline":isRemoteOffline(session)]
    }
    func webOfflineSessionCommand(scope: OfflineSessionCommandService.Scope, command: [String:Any],
                                  validate: @escaping @MainActor () throws -> Void) async throws -> [String:Any] {
        let check: @MainActor () throws -> Void = { [weak self] in
            guard let self else {throw CocoaError(.fileReadUnknown)}
            try validate();try self.validateOfflineSource(source:scope.source,workspace:scope.workspace)
        }
        try check()
        if (command["action"] as? String)?.hasPrefix("draft-")==true {
            return offlineDraftCommands.handle(command,scope:scope,
                resolve:{try self.offlineSessionCommands.draftTarget($0,scope:scope,model:self)},validate:check)
        }
        return await offlineSessionCommands.handle(command,scope:scope,model:self,validate:check)
    }

    /// Fixed leased-host archive action; borrows this Model's original service.
    /// The generic headless layout listener remains unable to mutate archives.
    func webArchiveCommand(source: String, command: [String:Any]) async throws -> [String:Any] {
        let epoch=archiveCommands.sourceEpoch
        let validate: @MainActor () throws -> Void = { [weak self] in
            guard let self,let owner=self.workspaceCommandOwner,self.archiveCommands.sourceEpoch==epoch else { throw CocoaError(.fileLocking) }
            try owner.check()
            guard source.utf8.count<=2048,let encoded=source.data(using:.utf8),
                  let requested=try JSONSerialization.jsonObject(with:encoded) as? [String] else { throw CocoaError(.fileReadUnknown) }
            let actual=try self.layoutTransactions.currentIdentity(account:self.creationAccount)
            guard requested == [actual.account,actual.resource,actual.target] else { throw CocoaError(.fileReadUnknown) }
        }
        let schemas:[String:Set<String>] = ["list":["action"],"prepare":["action","target","operation"],"history":["action","target","epoch","before"],"execute":["action","intent"],"query":["action","requestID"]]
        guard let action=command["action"] as? String,let fields=schemas[action],Set(command.keys).isSubset(of:fields),
              (try JSONSerialization.data(withJSONObject:command)).count<=1_048_576 else { throw CocoaError(.coderInvalidValue) }
        try validate()
        let value=await archiveCommands.handle(command,model:self,validate:validate)
        try validate()
        return value
    }

    /// A read-only projection of this Model's existing attention queue. Web
    /// clients do not observe state transitions or keep another seen/since map.
    func webAttentionSnapshot(workspace: String, source: String, seen: [String:Any]? = nil) throws -> [String: Any] {
        guard workspace.utf8.count <= 256, source.utf8.count <= 2048,
              let current = workspaces[workspace],
              let encoded = source.data(using: .utf8),
              let requested = try JSONSerialization.jsonObject(with: encoded) as? [String]
        else { throw CocoaError(.fileReadUnknown) }
        let identity = try layoutTransactions.currentIdentity(account: creationAccount)
        guard requested == [identity.account, identity.resource, identity.target] else {
            throw CocoaError(.fileReadUnknown)
        }
        if let seen {
            guard Set(seen.keys) == ["nativeID","created","since"],
                  let id = seen["nativeID"] as? String,
                  let created = seen["created"] as? UInt64,
                  let entry = attentionQueue.first(where: {$0.id == id && $0.session.createdAt == created}),
                  workspaces.owner(of: id) == workspace,
                  (seen["since"] as? Double) == entry.since?.timeIntervalSince1970,
                  entry.since != nil || seen["since"] is NSNull
            else {throw CocoaError(.fileReadUnknown)}
            acknowledge(entry.session)
        }
        let groups = AttentionQueue.byOwner(attentionQueue) { [workspaces] id in workspaces.owner(of: id) }
        let now = Date()
        let entries: [[String: Any]] = (groups[workspace] ?? []).map { entry in
            let session = entry.session
            let kind: String
            switch entry.kind { case .review: kind = "review"; case .input: kind = "input"; case .failed: kind = "failed" }
            return ["key": "\(session.origin?.name ?? "local")/\(session.rawID)",
                    "nativeID": session.id, "created": session.createdAt,
                    "sessionKind": session.kind.tag, "program": session.program,
                    "displayName": session.displayName, "kind": kind, "label": entry.label,
                    "priority": entry.priority.rawValue, "priorityLabel": entry.priority.label,
                    "needsTerminal": entry.needsTerminal, "seen": entry.seen,
                    "since": entry.since.map(\.timeIntervalSince1970) as Any? ?? NSNull(),
                    "age": AttentionQueue.age(since: entry.since, now: now) as Any? ?? NSNull(),
                    "machineLabel": remoteLabel(forSession: session) as Any? ?? NSNull(),
                    "handoff": session.handoff as Any? ?? NSNull()]
        }
        let elsewhere: [[String: Any]] = workspaces.list.compactMap { item in
            guard item.id != workspace, let queue = groups[item.id], !queue.isEmpty else { return nil }
            return ["id": item.id, "name": item.name, "count": queue.count]
        }
        return ["format": 1, "source": source,
                "workspace": ["id": workspace, "name": current.name],
                "entries": entries, "elsewhere": elsewhere]
    }

    /// Existing Model values only; no refresh, replay, persistence or Vault read.
    /// The synchronous MainActor read and revision cache keep all workspaces in
    /// one projection, rather than counting once per footer chip or window.
    func webSidebarPresentation(workspace: String, source: String) throws -> [String: Any] {
        guard sidebarPresentationReadiness.state == .ready, brokerLink.isConnected,
              workspace.utf8.count <= 256, source.utf8.count <= 2048,
              workspaces[workspace] != nil, let bytes = source.data(using: .utf8),
              let requested = try JSONSerialization.jsonObject(with: bytes) as? [String]
        else { throw CocoaError(.fileReadUnknown) }
        let identity = try layoutTransactions.currentIdentity(account: creationAccount)
        guard requested == [identity.account, identity.resource, identity.target] else { throw CocoaError(.fileReadUnknown) }
        let revision = sidebarPresentationReadiness.revision
        if let cache = sidebarPresentationCache, cache.revision == revision, cache.source == source,
           let value = cache.values[workspace] { return value }
        let counts = sessionCountsByWorkspace, waiting = attentionCounts
        let stats: [[String: Any]] = workspaces.list.map {
            ["id": $0.id, "sessions": counts[$0.id] ?? 0, "attention": waiting[$0.id] ?? 0]
        }
        var offline: [String: [[String: Any]]] = [:]
        let presence = sessionPresence
        for session in sidebarSessions where presence.contains(session.id) && isRemoteOffline(session) {
            guard let owner = workspaces.owner(of: session.id), let origin = session.origin else { continue }
            offline[owner, default: []].append([
                "nativeID": session.id, "key": "\(origin.name)/\(session.rawID)",
                "machine": origin.name, "session": session.rawID, "created": session.createdAt,
                "kind": session.kind.tag, "name": session.displayName, "program": session.program,
                "machineLabel": remoteLabel(forSession: session) as Any? ?? NSNull()
            ])
        }
        var values: [String: [String: Any]] = [:]
        for item in workspaces.list {
            values[item.id] = ["format": 1, "source": source, "revision": String(revision),
                "workspace": ["id": item.id, "name": item.name], "remoteLabels": remoteLabels,
                "workspaceStats": stats, "offlineSessions": offline[item.id] ?? []]
        }
        try layoutTransactions.checkRoot()
        sidebarPresentationCache = (revision, source, values)
        guard let value = values[workspace] else { throw CocoaError(.fileReadUnknown) }
        return value
    }

    func attentionQueue(in window: WindowState) -> [AttentionEntry] {
        attentionByWorkspace[workspaceID(of: window)] ?? []
    }

    var attentionCounts: [String: Int] {
        attentionByWorkspace.mapValues(\.count).filter { $0.value > 0 }
    }

    var inboxCounts: [String: InboxCounts] { attentionByWorkspace.mapValues(InboxCounts.init) }

    var attentionElsewhere: [(workspace: Workspace, count: Int, high: Bool)] {
        attentionElsewhere(in: activeWindow)
    }

    func attentionElsewhere(in window: WindowState) -> [(workspace: Workspace, count: Int, high: Bool)] {
        let counts = inboxCounts
        let here = workspaceID(of: window)
        return workspaces.list.compactMap { workspace in
            guard workspace.id != here, let count = counts[workspace.id] else { return nil }
            return (workspace, count.total, count.high > 0)
        }
    }

    var attentionElsewhereTotal: Int { attentionElsewhereTotal(in: activeWindow) }

    func attentionElsewhereTotal(in window: WindowState) -> Int {
        attentionElsewhere(in: window).reduce(0) { $0 + $1.count }
    }

    func priority(ofSession id: String) -> SidebarLayout.Priority {
        let ownerLayout = workspaces.owner(of: id).flatMap { workspaces.workspace($0)?.layout } ?? layout
        return ownerLayout.effectivePriority(ofSession: id, parentOf: { self.session(withID: $0)?.parentSessionID },
            ancestorPriority: { parent in
                guard let owner = self.workspaces.owner(of: parent), let workspace = self.workspaces.workspace(owner)
                else { return ownerLayout.priorityOf(parent) }
                return workspace.layout.priorityOf(parent)
            })
    }

    ///
    ///
    func reveal(_ session: Session) {
        var window = activeWindow
        var switched = false
        if let owner = workspaces.owner(of: session.id), owner != workspaceID(of: window) {
            if let other = self.window(showing: owner) {
                bringToFront(other)
                window = other
            } else {
                switchTo(workspace: owner, in: window)
                switched = true
            }
        }
        open(session, in: window)
        if switched { scrollTarget = DragPayload.session(session.id).text }
    }

    ///
    func jumpToNextAttention() {
        guard let entry = AttentionQueue.next(in: currentAttentionQueue, after: selectedSessionID)
        else { return }
        open(entry.session)
    }

    func jumpToPreviousAttention() {
        guard let entry = AttentionQueue.previous(in: currentAttentionQueue, before: selectedSessionID)
        else { return }
        open(entry.session)
    }

    /// Diagnostic summary only. Feedback is rendered in fixed local status slots.
    var banner: String? { connectionError ?? notice }

    func feedbackScope(in window: WindowState? = nil, workspace: String? = nil,
                       session: String? = nil) -> FeedbackScope {
        let window = window ?? activeWindow
        let owner = workspace ?? session.flatMap { workspaces.owner(of: $0) } ?? workspaceID(of: window)
        return FeedbackScope(workspace: workspaces.index(of: owner) == nil ? nil : owner,
                             window: window.id, session: session)
    }

    private func fail(_ message: String, source: String? = nil, scope: FeedbackScope? = nil,
                      title: String? = nil, guidance: String? = nil,
                      recoveryTitle: String? = nil, recovery: (@MainActor () -> Void)? = nil) {
        let summary = title ?? FeedbackText.summary(message)
        feedback.report(source: source ?? "operation:\(summary)", scope: scope ?? feedbackScope(),
            title: summary, message: guidance ?? L10n.tr("Expand the details, then retry the original action."),
            diagnostics: message, recoveryTitle: recoveryTitle, recovery: recovery)
    }

    private func clearError(source: String) { feedback.resolve(source: source) }
    private func remoteSource(_ name: String) -> String { "remote:\(name)" }

    private var hostMemoryNotificationThrottle = HostMemoryNotificationThrottle()

    private func reportHostMemoryNotice(
        _ notice: HostMemoryNotice,
        remote: String?,
        scope: FeedbackScope,
        diagnostics: String
    ) {
        let key = remote ?? "local"
        feedback.report(
            source: "host-memory:\(key)",
            scope: scope,
            title: notice.title,
            message: notice.message,
            diagnostics: diagnostics
        )
        flash(notice.title)
        guard hostMemoryNotificationThrottle.shouldNotify(key: key),
              ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        else { return }
        let identifier = "host-memory-\(key)"
        let title = notice.title
        let body = notice.message
        Task {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let center = UNUserNotificationCenter.current()
            if (try? await center.requestAuthorization(options: [.alert, .sound])) == true {
                try? await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
            }
        }
    }


    ///
    lazy var remoteFiles: any RemoteFileReading = BrokerRemoteFiles { [weak self] name in
        guard let self else { throw RemoteFileError.failed(L10n.tr("Workspace closed")) }
        return try await MainActor.run { try self.connectedRemoteClient(name) }
    }

    private func connectedRemoteClient(_ name: String) throws -> BrokerClient {
        if let client = remoteClients[name] { return client }
        throw RemoteFileError.failed(L10n.tr("%@ is disconnected. Reconnect it to read its files.", remoteLabel(name)))
    }

    ///
    ///
    private func openRemoteFile(_ url: URL, remote: String, from session: String?) async {
        do {
            let data = try await remoteFiles.data(remote: remote, path: url.path, limit: Self.remoteFileLimit)
            let local = try RemoteFileCache().store(data, remote: remote, path: url.path)
            openLocalFile(local, from: session)
        } catch {
            guard !FeedbackText.isCancellation(error) else { return }
            fail(L10n.tr("Remote %@: %@", remote, error.localizedDescription), source: remoteSource(remote),
                 scope: FeedbackScope(workspace: nil, window: activeWindow.id, session: session),
                 title: L10n.tr("Could not open %@", (url.path as NSString).lastPathComponent),
                 guidance: L10n.tr("The file is still on the other machine. Copy the path above to open it there."))
        }
    }

    static let remoteFileLimit = 20 * 1024 * 1024

    // Ordinary success is reflected by the resource itself, with no floating toast.
    // Kept as a short-lived diagnostic signal for existing menu probes.
    @Published private(set) var notice: String?
    private var noticeDismissal: Task<Void, Never>?
    func flash(_ message: String?) {
        notice = message
        noticeDismissal?.cancel()
        noticeDismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    ///
    ///
    ///
    ///
    static var texoBinary: String {
        if NativeBusinessHost.isHeadless,let path=ProcessInfo.processInfo.environment["TEXO_BUSINESS_CORE_BIN"],
           path.hasPrefix("/"),FileManager.default.isExecutableFile(atPath:path) {return path}
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/texo")
        guard FileManager.default.isExecutableFile(atPath: bundled.path) else { return "texo" }
        return bundled.path
    }

    let browserEnvironments = BrowserEnvironmentStore(
        url: URL(fileURLWithPath: Paths.root()).appendingPathComponent("browser-environments.json"))
    let browserSessionAutomation = BrowserSessionAutomation()
    var browserEnvironmentMonitor: Any?
    let archiveCommands = ArchiveCommandService()
    private let offlineSessionCommands = OfflineSessionCommandService()
    private let offlineDraftCommands = OfflineDraftCommandService()
    private lazy var onlineDraftHandoff = AgentDraftHandoffService(store:.shared,resolve:{ [weak self] scope,runtime in
        guard let self else {return .unavailable}
        return try self.onlineDraftTarget(scope:scope,runtime:runtime)
    })
    private lazy var nativeAgentConnectionCommands = NativeAgentConnectionService(store:.shared,resolve:{[weak self] scope,origin in
        guard let self else {return .unavailable};return try self.nativeAgentConnectionTarget(scope:scope,origin:origin)
    },preflight:{[weak self] scope,origin in
        guard let self else {throw CocoaError(.fileReadUnknown)};return try await self.preflightNativeAgentConnection(scope:scope,origin:origin)
    },acquire:{[weak self] scope,origin,admission in
        guard let self else {throw CocoaError(.fileReadUnknown)};try await self.acquireNativeAgentConnection(scope:scope,origin:origin,admission:admission)
    })
    private var browserAccountServer:WorkspaceCommandServer?
    private var browserAccountService:BrowserAccountService?
    var browserAccountAuthority:BrowserAuthority? {browserAccountService?.authority}
    private func profileDeletionReady(_ token:String) -> Bool {
        guard settings.webProfiles.contains(where:{$0.token==token}),!WebDownloads.shared.hasRunning(profile:token),!NativeProfileJarLifecycle.hasSensitiveIO(profile:token),
              !WebPane.profileCleanupPanes(token).contains(where:\.profileCleanupSensitive) else {return false}
        // Match the real Model's loaded/routable boundary. Do not connect an
        // offline machine or migrate some refs before discovering a known gap.
        return sessions.filter {$0.webProfile==token}.allSatisfy {route($0.id) != nil}
    }
    /// One live owner only. Retain the exact existing Core clients and every
    /// loaded/cached/floating Native pane before the journal closes admission.
    /// Replacement clients and offline connections are never discovered here.
    private func deferredProfileParticipant(_ token:String,isCurrent:@escaping @MainActor ()->Bool) throws -> BrowserProfileDeferredParticipant {
        guard profileDeletionReady(token),brokerLink.isConnected,let local=client else {throw CocoaError(.fileLocking)}
        let account=creationAccount
        var sources:[String:BrokerClient]=["":local]
        for (name,source) in remoteClients where !offlineRemotes.contains(name) {sources[name]=source}
        let panes=WebPane.profileCleanupPanes(token)
        let check:@MainActor () throws -> Void = { [weak self] in
            guard isCurrent(),let self,self.creationAccount==account,self.client === local,self.brokerLink.isConnected,
                  Set(sources.keys)==self.archiveConnectedSources,
                  sources.allSatisfy({name,source in name.isEmpty || (self.remoteClients[name] === source && !self.offlineRemotes.contains(name))}) else {throw CocoaError(.fileLocking)}
        }
        let snapshots:@MainActor () async throws -> [BrowserProfileDeferredParticipant.Source] = {
            var result:[BrowserProfileDeferredParticipant.Source]=[]
            for name in sources.keys.sorted() {
                try check()
                guard let source=sources[name],case let .webProfileReferences(snapshot)=try await source.request(.webProfileReferenceSnapshot) else {throw CocoaError(.fileReadUnknown)}
                try check();result.append(.init(route:name.isEmpty ? "local":name,snapshot:snapshot))
            }
            return result
        }
        return BrowserProfileDeferredParticipant(snapshot:snapshots,transact:{route,intent,submit in
            try check()
            guard let source=sources[route=="local" ? "":route],
                  case let .webProfileReferenceReceipt(receipt)=try await source.request(submit ? .clearWebProfileReference(intent):.queryWebProfileReference(intent)) else {throw CocoaError(.fileReadUnknown)}
            try check();return receipt
        },retire:{ [weak self] in
            try check()
            let latest=try await snapshots()
            guard !latest.contains(where:{$0.snapshot.sessions.contains(where:{$0.webProfile?.lowercased()==token.lowercased()})}),
                  !WebDownloads.shared.hasRunning(profile:token),!NativeProfileJarLifecycle.hasSensitiveIO(profile:token),
                  !panes.contains(where:\.profileCleanupSensitive) else {throw CocoaError(.fileLocking)}
            for pane in panes {try check();try await pane.retireForDeferredProfileDeletion();try check()}
            // Keep retirement sealed; no Native backend-clear ACK is invented.
            try check()
            guard let self else {throw CocoaError(.fileReadUnknown)}
            self.floatingBrowser.forgetProfile(token)
            self.workspaces.forgetWebProfile(token)
            for (id,pane) in Array(self.paneCoordinator.web) where pane.profile?.lowercased()==token.lowercased() {
                self.paneCoordinator.web.removeValue(forKey:id)
                if self.session(withID:id) != nil {self.makeWebPane(id:id,url:pane.currentURL,profile:nil)}
            }
            try check()
            guard await self.flushBusinessWrites() else {throw CocoaError(.fileWriteUnknown)}
            try check()
        })
    }
    var browserProfileCleanupMarker:[String:Any] {
        browserAccountService?.profileCleanupMarker ?? ["version":1,"state":"uninitialized","jarAdmissionProvider":false,"canMainDeleteProfile":false]
    }
    private var browserAccountChanges:AnyCancellable?
    private func startBrowserAccountService() throws {
        guard browserAccountServer == nil else { return }
        let service = try BrowserAccountService(vault:.shared,root:Paths.root(),authenticate:{ reason in
            guard !NativeBusinessHost.isHeadless else {return false}
            return await BrowserSystemAuthentication.ask(reason)
        },cleanup:{ [weak self] token,isCurrent in
            guard isCurrent(), let self, let profile = self.settings.webProfiles.first(where:{$0.token == token}) else { throw CocoaError(.fileReadUnknown) }
            guard await self.removeWebProfile(profile,reportFailure:false,removeCredentials:false,isCurrent:isCurrent) else {throw CocoaError(.fileWriteUnknown)}
            guard isCurrent(),await self.flushBusinessWrites(),isCurrent() else { throw CocoaError(.fileWriteUnknown) }
        },copy:{ password in
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(password,forType:.string)
        },changed:{ [weak self] in self?.adoptSyncedProfiles() },canDeleteProfile:true,cleanupBinding:{ [weak self] in
            guard let self,self.browserAccountServer != nil else {return nil}
            return NativeBusinessHost.current?.profileCleanupBinding(for:self)
        },profileAdmission:try NativeProfileJarLifecycle.prepare(root:Paths.root()),prepareCleanup:{ [weak self] token in self?.profileDeletionReady(token)==true },acknowledgeCleanup:{token in !WebDownloads.shared.hasRunning(profile:token) && !NativeProfileJarLifecycle.hasSensitiveIO(profile:token)},deferredProvider:{ [weak self] token,isCurrent in
            guard let self else {throw CocoaError(.fileReadUnknown)}
            return try self.deferredProfileParticipant(token,isCurrent:isCurrent)
        },accountScope:{ [weak self] in self?.creationAccount ?? "unavailable" },homePage:{ [weak self] in self?.settings.homePage ?? "" })
        browserAccountService=service
        browserAccountChanges=sync.$account.removeDuplicates().dropFirst().sink { [weak service] _ in service?.invalidateAccountScope() }
        let runtime=NativeBusinessHost.current
        browserAccountServer=try WorkspaceCommandServer(name:"browser-account",ownerLease:runtime?.account) { data in
            if let runtime {return await runtime.perform {await service.handle(data)}}
            return await service.handle(data)
        }
    }
    private var workspaceCommandServer:WorkspaceCommandServer?
    private var layoutTransactions = LayoutTransactionService()
    func startWorkspaceCommandServer() {
        guard workspaceCommandServer==nil else {return}
        do {
            guard let owner=workspaceCommandOwner else {throw CocoaError(.fileReadNoPermission)}
            do {try startBrowserAccountService()} catch {fail(L10n.tr("Could not start the browser account service"),source:"browser-account",scope:.init())}
            if ProcessInfo.processInfo.environment["TEXO_CORE_LAYOUT_HOST"] == "1" { return }
            let runtime=NativeBusinessHost.current
            workspacePersistence.retainOwner(owner)
            workspaceCommandServer=try WorkspaceCommandServer(ownerLease:owner) { [weak self] command in
                guard let self else {return Data("{\"error\":\"Core 已停止\"}".utf8)}
                if let runtime {return await runtime.perform {await self.applyWorkspaceCommand(command)}}
                return await self.applyWorkspaceCommand(command)
            }
        } catch {fail("\(error)",source:"core-host",scope:.init(),title:L10n.tr("Local service replica could not start"))}
    }
    func applyWorkspaceCommand(_ command:Data) async -> Data {
        var applied = false
        do {
            // Both query and mutation admission require a successful initial load.
            // A default/partially populated startup model is not layout authority.
            if !(await ensureLayoutHydrated()) {
                throw layoutNotHydratedFailure()
            }
            let json=try JSONSerialization.jsonObject(with:command) as? [String:Any]
            try layoutTransactions.checkRoot()
            if NativeBusinessHost.isHeadless,json?["op"] as? String == "archives" {throw CocoaError(.featureUnsupported)}
            if let json, json["op"] as? String == "layout_transaction" {
                if layoutTransactions.usesCoreHostBridge {
                    let value: [String: Any]
                    do {
                        // The host materializes its reply using view-state.json.
                        // Finish pending local edits before it reads or changes that file.
                        if json["action"] as? String == "execute", hasPendingWorkspaceWrites {
                            guard await flushWorkspaceLayout(), !hasPendingWorkspaceWrites else { throw layoutWriteFailure() }
                        }
                        let response = try CoreLayoutBridge.hostHandle(root: layoutTransactions.rootPath, machine: MachineIdentity.relayName(), seed: workspaces, request: json)
                        if (json["action"] as? String) == "execute",
                           (response["outcome"] as? String) == "saved",
                           let layoutObject = response["layout"] as? [String: Any],
                           let layoutData = try? JSONSerialization.data(withJSONObject: layoutObject),
                           let updated = try? JSONDecoder().decode(Workspaces.self, from: layoutData),
                           updated != workspaces {
                            workspaces = updated
                        }
                        value = response
                    } catch {
                        value = ["outcome": "rejected", "message": "\(error)"]
                    }
                    return try JSONSerialization.data(withJSONObject: ["version": 1, "value": value])
                }
                let value = await layoutTransactions.handle(json, account: { self.creationAccount },
                    generation: { self.layoutCommandGeneration },
                    quiesce: { guard self.workspaceCommandOwner != nil else {return false}; return await self.flushWorkspaceLayout(timeout: 0.5) },
                    advance: { self.layoutCommandGeneration &+= 1; return self.layoutCommandGeneration }, execute: { await self.applyWorkspaceCommand($0) })
                return try JSONSerialization.data(withJSONObject:["version":1,"value":value])
            }
            if let json, json["op"] as? String == "archives" {
                return try JSONSerialization.data(withJSONObject:["version":1,"value":await archiveCommands.handle(json, model:self)])
            }
            if let json, json["op"] as? String == "browser" {
                return try JSONSerialization.data(withJSONObject:["version":1,"value":await handleBrowserCommand(json)])
            }
            if json?["op"] as? String == "query" {
                return try JSONSerialization.data(withJSONObject:["version":1,"value":JSONSerialization.jsonObject(with:JSONEncoder().encode(workspaces)),"layoutGeneration":String(layoutCommandGeneration)])
            }
            guard !["forget_session","forget_node","adopt_session","adopt_placement","place_created"].contains(json?["op"] as? String ?? "") else {throw CocoaError(.featureUnsupported)}
            var kernelCommand=command
            if let json, json["op"] as? String == "set_right_pane_fraction", let workspace=json["workspace"] as? String,
               let existing=workspaces[workspace], let fraction=json["fraction"] as? Double,
               fraction.isFinite, (0.2...0.7).contains(fraction) {
                kernelCommand=try JSONSerialization.data(withJSONObject:["op":"set_right_pane","workspace":workspace,
                    "session":existing.layout.rightPane as Any? ?? NSNull(),"fraction":fraction])
            }
            let paneRequest=try JSONSerialization.jsonObject(with:kernelCommand) as? [String:Any]
            if paneRequest?["op"] as? String == "set_right_pane", let session=paneRequest?["session"] as? String {
                guard let workspace=paneRequest?["workspace"] as? String,
                      workspaces.list.filter({$0.members.contains(session)}).map(\.id) == [workspace],
                      sessions.contains(where:{$0.id == session && !$0.archived}) else {
                    throw CocoaError(.fileNoSuchFile)
                }
            }
            let candidate=try workspaces.applying(command:kernelCommand)
            // A real local edit must carry its canonical identity even before
            // the first sync publication has populated the read-only cache.
            _ = workspaceSyncIdentity
            let originalScope=workspaceCommandFeedbackScope
            let owner=json?["workspace"] as? String ?? json?["expected_workspace"] as? String ?? json?["from"] as? String
                ?? (json?["op"] as? String == "create_workspace" ? json?["id"] as? String : nil)
            workspaceCommandFeedbackScope=FeedbackScope(workspace:owner,session:json?["session"] as? String)
            do {
            defer {workspaceCommandFeedbackScope=originalScope}
            if json?["op"] as? String == "manage_session", let id=json?["session"] as? String {
                guard sessions.contains(where:{$0.id == id && !$0.archived}) else {
                    throw NSError(domain:"ctx.workspace-command",code:1,userInfo:[NSLocalizedDescriptionKey:L10n.tr("Session unavailable. It may be archived or not yet synced to this Mac. Refresh and try again.")])
                }
                if ["move", "place", "temporary"].contains((json?["action"] as? [String:Any])?["kind"] as? String ?? "") {
                    // Same explicit-move sync intent and creation-race protection as UI moves.
                    let previousTargets=workspaceMoveTargets
                    let propagated=propagatingAttachedDescendants(in:candidate,from:workspaces,movedSession:id)
                    let movedIDs=[id]+propagated.descendants
                    for movedID in movedIDs {
                        if let target=operationTarget(DragPayload.session(movedID)) {workspaceMoveTargets.insert(target)}
                    }
                    creationPlacementOverrides.formUnion(movedIDs)
                    applied = true
                    workspaces=propagated.workspaces
                    workspaceMoveTargets=previousTargets
                    if let current=selection,stillThere(current,in:activeWindow)==nil {selection=nil}
                } else {applied = true; workspaces=candidate}
            } else {
                // Preserve the native synchronization intents for folder moves/removal.
                let previousTargets = workspaceMoveTargets
                let previousRemoved = intentionallyRemovedFolders
                let operation = json?["op"] as? String ?? ""
                let folderID = json?["folder"] as? String ?? json?["node"] as? String
                if (["move_folder", "move_folder_to_workspace"].contains(operation)
                    || (operation == "place_node" && (json?["kind"] as? String) == "folder")),
                   let id = folderID,
                   let target = operationTarget(DragPayload.folder(id)) { workspaceMoveTargets.insert(target) }
                if operation == "delete_folder_tree", let workspace = json?["workspace"] as? String,
                   let id = folderID, let original = workspaces[workspace]?.layout {
                    intentionallyRemovedFolders = Set(original.folders.filter { original.isWithin($0.id, id) }.map(\.id))
                }
                if operation == "move_folder_to_workspace", let from = json?["from"] as? String,
                   let to = json?["to"] as? String {
                    creationPlacementOverrides.formUnion((workspaces[from]?.members ?? []).intersection(candidate[to]?.members ?? []))
                }
                var finalWorkspaces = candidate
                let isSessionMove = ["move_to_folder", "move_to_workspace", "set_temporary"].contains(operation)
                    || (operation == "place_node" && (json?["kind"] as? String) == "session")
                if isSessionMove, let sessionID = json?["session"] as? String ?? json?["node"] as? String {
                    let propagated = propagatingAttachedDescendants(in: candidate, from: workspaces, movedSession: sessionID)
                    finalWorkspaces = propagated.workspaces
                    let movedIDs = [sessionID] + propagated.descendants
                    for movedID in movedIDs {
                        if let target = operationTarget(DragPayload.session(movedID)) {
                            workspaceMoveTargets.insert(target)
                        }
                    }
                    creationPlacementOverrides.formUnion(movedIDs)
                }
                applied = true
                if operation == "delete_workspace", let id = json?["workspace"] as? String {
                    // Candidate validation (including the confirmed neighbour) happened
                    // above, synchronously. Use the native window cleanup as well.
                    removeWorkspace(id)
                } else { workspaces = finalWorkspaces }
                workspaceMoveTargets = previousTargets
                intentionallyRemovedFolders = previousRemoved
                if isSessionMove, let current = selection, stillThere(current, in: activeWindow) == nil {
                    selection = nil
                }
            }
            }
            guard await flushWorkspaceWrites() else {throw CocoaError(.fileWriteUnknown)}
            return try JSONSerialization.data(withJSONObject:["version":1,"value":JSONSerialization.jsonObject(with:JSONEncoder().encode(workspaces)),"layoutGeneration":String(layoutCommandGeneration)])
        } catch {
            return (try? JSONSerialization.data(withJSONObject:["version":1,"error":error.localizedDescription,"outcome":applied ? "unknown" : "rejected"])) ?? Data()
        }
    }

    private func propagatingAttachedDescendants(
        in candidate: Workspaces,
        from old: Workspaces,
        movedSession id: String
    ) -> (workspaces: Workspaces, descendants: [String]) {
        guard let fromWorkspace = old.owner(of: id),
              let toWorkspace = candidate.owner(of: id),
              let source = old[fromWorkspace],
              let dest = candidate[toWorkspace] else { return (candidate, []) }
        let oldFolder = source.layout.placement[id]
        let newFolder = dest.layout.placement[id]
        let oldTemp = source.layout.isTemporary(id)
        let newTemp = dest.layout.isTemporary(id)
        guard fromWorkspace != toWorkspace || oldFolder != newFolder || oldTemp != newTemp else {
            return (candidate, [])
        }
        let sourceSessions = sidebarSessions.filter { !$0.archived && source.members.contains($0.id) }
        let descendants = SessionHierarchy.attachedDescendants(
            of: id, in: sourceSessions, layout: source.layout
        ).map(\.id)
        guard !descendants.isEmpty else { return (candidate, []) }
        var updated = candidate
        var crossWorkspaceMoved: Set<String> = []
        if fromWorkspace != toWorkspace {
            for childID in descendants where updated.owner(of: childID) == fromWorkspace {
                updated.move(session: childID, to: toWorkspace)
                if updated.owner(of: childID) == toWorkspace {
                    crossWorkspaceMoved.insert(childID)
                }
            }
        }
        let targetMembers = updated[toWorkspace]?.members ?? []
        let memberSessions = sidebarSessions.filter { targetMembers.contains($0.id) }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            .map(\.id)
        var placedDescendants: [String] = []
        updated.updateLayout(of: toWorkspace) { layout in
            var anchorID = id
            for childID in descendants where targetMembers.contains(childID) {
                let siblings = layout.orderedChildren(in: newFolder, sessions: memberSessions)
                let rows = siblings.filter { $0.id != childID }
                let childIndex = rows.firstIndex(where: { $0.id == anchorID }).map { $0 + 1 } ?? rows.count
                if layout.move(
                    childID, kind: .session, to: newFolder, index: childIndex,
                    among: siblings, temporary: newTemp
                ) {
                    placedDescendants.append(childID)
                    anchorID = childID
                } else if crossWorkspaceMoved.contains(childID) {
                    placedDescendants.append(childID)
                }
            }
        }
        return (updated, placedDescendants)
    }

    private var telemetryStarted = false

    /// Production service startup without panel creation, activation, telemetry
    /// consent, updater, Agent tools or an independent account SyncEngine.
    func startBusinessHost() async throws {
        guard NativeBusinessHost.isHeadless,let runtime=NativeBusinessHost.current else {throw CocoaError(.featureUnsupported)}
        try runtime.check()
        await connectLocal()
        guard brokerLink.isConnected else {throw CocoaError(.fileReadUnknown)}
        startWorkspaceCommandServer()
        guard workspaceCommandServer != nil,browserAccountServer != nil,!WebCredentialVault.shared.isEphemeral else {throw CocoaError(.fileReadUnknown)}
        startWatchingWorkspaces()
        guard await flushWorkspaceWrites() else {throw CocoaError(.fileWriteUnknown)}
        try runtime.check()
        // Same normal Model lifecycle as GUI startup. This can recover existing
        // business intents; it never runs inside the read-only RPC handler.
        await refreshRemotes()
    }

    func start() async {
        if !telemetryStarted {
            telemetryStarted = true
            if ProductTelemetry.eligible && settings.telemetryEnabled == nil {
                let alert = NSAlert()
                alert.messageText = L10n.tr("Help improve Texo")
                alert.informativeText = L10n.tr("Share anonymous usage and crash reports? Reports include launches, time in the foreground, feature usage, app and system versions, crash exceptions and stack locations. Conversations, commands, URLs, file paths and accounts are excluded. You can change this in Settings → About.")
                alert.addButton(withTitle: L10n.tr("Allow analytics"))
                alert.addButton(withTitle: L10n.tr("Don’t send"))
                settings.telemetryEnabled = alert.runModal() == .alertFirstButtonReturn
            }
            ProductTelemetry.shared.configure(enabled: settings.telemetryEnabled == true)
            SystemSleepAssertion.shared.set(settings.preventSystemSleep)
            AppAppearanceApplier.apply(settings.appearance)
        }
        startWorkspaceCommandServer()
        startWatchingWorkspaces()
        AgentTools.shared.start()
        appUpdate.start()
        await connectLocal()
        if brokerLink.isConnected { migrateFloatingEditorDrafts() }
        if brokerLink.isConnected,workspaceCommandServer != nil,browserAccountServer != nil,let runtime=NativeBusinessHost.current {
            do {try runtime.start(model:self)} catch {fail("\(error)",source:"business-host",scope:.init())}
        }
        if !brokerLink.isConnected { scheduleReconnect() }
        await refreshRemotes()
    }

    ///
    func stop() {
        isolationWarmup?.cancel()
        isolationWarmup = nil
        initialWorkspaceLoadTask?.cancel()
        browserEnvironments.revokeAll()
        if let browserEnvironmentMonitor { NSEvent.removeMonitor(browserEnvironmentMonitor) }
        browserEnvironmentMonitor = nil
        browserAccountServer?.stop();browserAccountServer=nil
        browserAccountChanges=nil;browserAccountService=nil
        workspacesWatcher?.cancel();workspacesWatcher=nil
        workspaceCommandServer?.stop()
        workspaceCommandServer = nil
        changeTicker?.cancel()
        changeTicker = nil
        changeRefreshTask?.cancel()
        changeRefreshTask = nil
        changeRefreshID = nil
        changeRefreshGeneration += 1
        changeRefreshAll = false
        changeSourcesCache.removeAll()
        changeDirtyRepos.removeAll()
        changeWatchOrigins.removeAll()
        reconnectTask?.cancel()
        reconnectTask = nil
        brokerVersionMismatchBlocked = false
        eventStream?.close()
        eventStream = nil
        eventTask?.cancel()
        eventTask = nil
        client?.close()
        client = nil
        brokerLink = .connecting
    }

    ///
    /// Explicit private-root, headless archive integration entry; no startup tools/UI.
    /// Private probe queues real ordered IO behind a file-controlled gate; no
    /// mutation or transaction response is synthesized by this fault channel.
    func rejectLayoutReliabilityUnownedPreference() async -> Bool {
        guard workspaceCommandOwner == nil else {return false}
        let data=try! JSONSerialization.data(withJSONObject:["op":"set_right_pane_fraction","workspace":workspaces.currentID,"fraction":0.63])
        let result=await applyWorkspaceCommand(data)
        guard let reply=try? JSONSerialization.jsonObject(with:result) as? [String:Any],reply["outcome"] as? String == "unknown" else {return false}
        return !(await flushWorkspaceWrites())
    }
    var layoutReliabilityOwnsReplica:Bool {workspaceCommandOwner != nil}
    func stopLayoutReliabilityListener() {workspaceCommandServer?.stop();workspaceCommandServer=nil}
    func holdLayoutReliabilityPersistence(root:String) {
        workspacePersistence.enqueueOperation({
            let marker=URL(fileURLWithPath:root+"/persistence-held")
            try Data().write(to:marker)
            let release=root+"/persistence-release"
            let deadline=Date().addingTimeInterval(30)
            while !FileManager.default.fileExists(atPath:release),Date()<deadline {Thread.sleep(forTimeInterval:0.01)}
            guard FileManager.default.fileExists(atPath:release) else {throw CocoaError(.fileWriteUnknown)}
        },completed:{_ in})
    }
    func configureLayoutReliabilityReceiptFault(root: String) {
        var saves=0
        layoutTransactions=LayoutTransactionService(root:root,journalFactory: {
            try LayoutTransactionJournal(root:root,beforeSave: {
                saves += 1
                if saves == 3 {try FileManager.default.setAttributes([.posixPermissions:0o500],ofItemAtPath:root+"/layout-operations/native")}
            })
        })
    }
    func retryLayoutReliabilityPersistence() {workspacePersistence.retry()}
    /// Private fixture exercises the same sync adoption projection and didSet.
    func applyLayoutReliabilitySync(_ value: Workspaces) {
        let identity=workspaceSyncIdentity
        let projection=WorkspaceSyncProjection(value,identity:identity)
        let updated=projection.applying(to:workspaces,identity:identity)
        applyingSyncedWorkspaces=true
        if updated != workspaces {workspaces=updated}
        applyingSyncedWorkspaces=false
    }
    func applyLayoutReliabilitySyncBatch(_ commands: [[String:Any]]) throws {
        let identity=workspaceSyncIdentity
        let vault=WebCredentialVault.shared
        var previous=workspaces
        for command in commands {
            let updated=try previous.applying(command:JSONSerialization.data(withJSONObject:command))
            try vault.recordWorkspaceEdit(from:WorkspaceSyncProjection(previous,identity:identity),
                to:WorkspaceSyncProjection(updated,identity:identity),writer:"isolated-peer",automatic:false,moving:[])
            previous=updated
        }
        sync.onVaultChanged?([.workspaces])
    }
    func connectArchiveProbe() async { await connectLocal(); startWorkspaceCommandServer() }

    func connectLocal(toolDirectory: URL? = nil,
                      useEngineServices: Bool = ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil
                          && ProcessInfo.processInfo.environment["TEXO_SMOKE"] == nil) async {
        do {
            let client:BrokerClient
            if NativeBusinessHost.isHeadless {client=try await BrokerClient.connectExisting(currentBuild:Build.coreSHA)}
            else {client=try await BrokerClient.connect(toolDirectory: toolDirectory)}
            self.client = client
            // Config may have arrived while this first broker connection was in flight.
            _ = try? await client.request(.reloadRelay)
            let identity = await client.identify()
            brokerBuild = identity?.build
            let engineFeatures = Set(identity?.features ?? [])
            if useEngineServices {
                if engineFeatures.contains("engine_layout") {
                    workspacePersistence.setEngineSaver { [weak client] workspaces, removed in
                        guard let client else {
                            throw BrokerClient.ClientError.brokerUnavailable(L10n.tr("Local engine disconnected"))
                        }
                        _ = try client.engineWorkspacesSaveSync(
                            workspaces,
                            intentionallyRemovedFolders: removed
                        )
                        return WorkspacesStore.stamp()
                    }
                }
                if engineFeatures.contains("engine_sync") {
                    sync.attachEngineSync(broker: client)
                }
            }
            let fetched = try await client.sessions()
            sourceSessionIDs = Set(fetched.map(\.id))
            removedSessionIDs.subtract(sourceSessionIDs ?? [])
            localSessionsLoaded = true
            changesCache.removeAll()
            changeSourcesCache.removeAll()
            sessions = sessions.filter { $0.origin != nil } + fetched
            guard subscribe() else { return }
            startCountingChanges()
            brokerVersionMismatchBlocked = false
            brokerLink = .connected
            lastIsolationHint = nil
            scheduleIsolationWarmup()
            await recoverCreations(on:nil,client:client)
            clearError(source: "broker")
        } catch let BrokerClient.ClientError.brokerVersionMismatch(detail) {
            brokerVersionMismatchBlocked = true
            brokerLink = .lost(L10n.tr("Texo has been updated. Restart to continue."))
            fail(detail, source: "broker", scope: .init(), title: L10n.tr("Restart Texo"),
                 guidance: L10n.tr("Quit and reopen Texo. Automatic reconnection is paused to avoid repeatedly restarting the local Core."))
        } catch {
            guard !FeedbackText.isCancellation(error) else { return }
            brokerLink = .lost(L10n.tr("Could not connect to Core"))
            fail("\(error)", source: "broker", scope: .init(), title: L10n.tr("Local connection unavailable"),
                 guidance: L10n.tr("Reconnecting in the background. Sessions and drafts are preserved."))
        }
    }

    private var webRemoteSettingsService: WebRemoteSettings?
    /// Snapshot reads never refresh/reconcile a broker or start a connection.
    func webRemoteSettings(_ binding: WebRemoteSettings.Binding, command: [String:Any],
                           validating: @escaping @MainActor () throws -> Void) async throws -> [String:Any] {
        guard let owner=workspaceCommandOwner, owner.resource==binding.resource, Paths.root()==persistenceRoot else {throw CocoaError(.fileLocking)}
        @MainActor func check() throws {
            try owner.check();try validating()
            try validateOfflineSource(source:binding.source,workspace:binding.workspace)
        }
        try check()
        if webRemoteSettingsService == nil {
            webRemoteSettingsService=WebRemoteSettings(snapshot:{[weak self] in
                guard let self else {throw CocoaError(.fileReadUnknown)}
                return .init(rows:self.remoteRowSnapshots().map {row in
                    WebRemoteSettings.row(row.remote,label:row.label,mismatch:row.mismatch,job:self.remoteInstaller.jobs[row.remote.name])
                },ready:self.client != nil && self.brokerLink.isConnected,accountEpoch:String(self.sync.resolvedHistory.epoch),coreBuild:Build.coreSHA)
            },mutate:{[weak self] operation,validate in
                guard let self else {return .unknown("原模型已退役，请核对原请求。")}
                var failure:Error?
                let accepted:Bool
                switch operation.kind {
                case "remove":accepted=await self.removeRemote(operation.name,failure:{failure=$0},validating:validate)
                case "connection":accepted=await self.setRemoteConnected(operation.connected!,name:operation.name,failure:{failure=$0},validating:validate)
                case "rename":
                    do {try validate()} catch {return .rejected("原来源已变化，本次未改名。")}
                    self.setRemoteDisplayName(operation.displayName!.isEmpty ? nil:operation.displayName,for:operation.name);accepted=true
                default:return .rejected("未知远端操作。")
                }
                guard accepted else {
                    if case let BrokerClient.ClientError.failed(message)?=failure {return .rejected(message)}
                    return .unknown("原操作尚未确认完整完成，请核对原请求；没有再次执行。")
                }
                do {try validate()} catch {return .unknown("原来源已变化，原操作回执已保留。")}
                // This is the ORIGINAL Vault's write barrier, never a value comparison.
                if operation.kind != "connection" {
                    let vault=WebCredentialVault.shared
                    guard await Task.detached(operation:{vault.flushNow()}).value else {return .unknown("原远端配置尚未确认写盘，请核对原请求。")}
                    do {try validate()} catch {return .unknown("原来源已变化，原操作回执已保留。")}
                }
                return .returned
            },install:{[weak self] name,request,validate,done in
                self?.installRemoteCore(name,requestID:request,validating:validate,done:done) == request
            })
        }
        return try await webRemoteSettingsService!.handle(binding,command:command,validate:{try check()})
    }

    /// A rejected Web source must leave no detach, feedback or refresh behind.
    /// Nil keeps the original Native lifecycle behavior.
    private func remoteMutationCurrent(_ validating: (()throws->Void)?, client expected: BrokerClient?, failure: ((Error)->Void)?) -> Bool {
        guard let validating else {return true}
        do {
            try validating()
            if let expected, self.client !== expected {throw CocoaError(.fileReadUnknown)}
            return true
        } catch {failure?(error);return false}
    }

    func fleetLocalOnline() -> Bool { client != nil }


    @discardableResult
    func refreshRemotes(validating: (()throws->Void)? = nil, failure: ((Error)->Void)? = nil) async -> Bool {
        guard remoteMutationCurrent(validating,client:nil,failure:failure) else {return false}
        let ticket = sidebarPresentationReadiness.begin()
        guard let client else { sidebarPresentationReadiness.finish(ticket, succeeded: false); return false }
        guard case let .remotes(list)? = try? await client.request(.listRemotes) else {
            sidebarPresentationReadiness.finish(ticket, succeeded: false); return false
        }
        guard remoteMutationCurrent(validating,client:client,failure:failure) else {
            sidebarPresentationReadiness.finish(ticket, succeeded:false);return false
        }
        remotes = list.sorted { $0.name < $1.name }
        let known = Set(remotes.map(\.name))
        let cached = Set(((try? remoteDirectory.machines()) ?? []).map(\.machine))
        for name in Set(sessions.compactMap { $0.origin?.name }).union(cached).subtracting(known) {
            forgetRemoteTabs(name)
        }
        refreshRemoteLabels()
        // Web settings awaits this bounded source-checked projection only.
        // Original broker events own connection attach/reconcile independently;
        // an old UI request must not carry that lifecycle across an await.
        if validating == nil {
            for remote in remotes {await reconcile(named: remote.name)}
        }
        sidebarPresentationReadiness.finish(ticket, succeeded: self.client === client && brokerLink.isConnected && localSessionsLoaded)
        return true
    }


    ///
    func remoteLabel(_ name: String) -> String {
        remoteLabels[name.lowercased()] ?? name
    }

    ///
    func remoteRowSnapshots() -> [RemoteRowSnapshot] {
        remotes.map {
            RemoteRowSnapshot(
                remote: $0, label: remoteLabel($0.name), mismatch: remoteBuildMismatch[$0.name]
            )
        }
    }

    ///
    func remoteLabel(forMachine machine: String) -> String? {
        let key = machine.lowercased()
        return remoteLabels["relay:" + key] ?? remoteLabels[key]
            ?? remoteLabels["relay:" + MachineIdentity.relayName(id: machine).lowercased()]
    }

    ///
    func remoteLabel(forSession session: Session) -> String? {
        if case .web = session.kind { return nil }
        return session.origin.map { remoteLabel($0.name) + (isRemoteOffline(session) ? L10n.tr(" · Offline") : "") }
    }

    func isRemoteOffline(_ session: Session) -> Bool {
        if case .web = session.kind { return false }
        guard let name = session.origin?.name else { return false }
        return offlineRemotes.contains(name) || remoteClients[name] == nil
    }

    @discardableResult
    private func persistRemoteDirectory() -> Bool {
        remoteDirectoryDirty = false
        return remoteDirectory.save()
    }

    private func recordRemoteEvent(_ event: BrokerEvent, from origin: RemoteOrigin) {
        do {
            guard let applied = try remoteDirectory.apply(origin.name, event: event) else { return }
            if applied.changed { remoteDirectoryDirty = true }
            if applied.skipped { NSLog("ctx: 远端 %@ 的一条会话没能记进会话目录（解不开）", origin.name) }
        } catch {
            NSLog("ctx: 远端 %@ 的会话事件没能记进会话目录：%@", origin.name, "\(error)")
        }
    }

    ///
    private func replaceRemoteInventory(_ name: String, with fresh: [Session]) {
        var seen = Set<String>()
        let rows = (fresh.map { remoteArchives.applying(to: $0) }
            + remoteArchives.sessions.filter { $0.origin?.name == name })
            .filter { seen.insert($0.id).inserted }
        sessions = sessions.filter { $0.origin?.name != name } + rows
    }

    ///
    private func takeRemoteOffline(_ name: String) {
        do {
            guard try remoteDirectory.offline(name) else { return }
        } catch {
            NSLog("ctx: 远端 %@ 的会话没能收成离线快照：%@", name, "\(error)")
            return
        }
        persistRemoteDirectory()
    }

    @discardableResult
    private func forgetRemoteTabs(_ name: String) -> Bool {
        var saved = true
        detachRemote(name, keepingRows: false)
        do { try remoteArchives.remove(Set(remoteArchives.sessions.filter { $0.origin?.name == name }.map(\.id))) }
        catch { saved = false; fail(L10n.tr("Could not clean up the remote archive: %@", String(describing: error)), source: "remote-archive:\(name)") }
        sessions.removeAll { $0.origin?.name == name }
        offlineRemotes.remove(name)
        do {
            if try remoteDirectory.forget(name), !persistRemoteDirectory() { saved = false }
        } catch { saved = false }
        return saved
    }

    ///
    func setRemoteDisplayName(_ displayName: String?, for name: String) {
        WebCredentialVault.shared.setRemoteDisplayName(name: name, displayName: displayName,
            connection: remotes.first { $0.name == name })
        refreshRemoteLabels()
    }

    func refreshRemoteLabels() {
        workspaceSyncIdentityCache = nil
        let snapshot = WebCredentialVault.shared.readSnapshot
        let labels = snapshot.remoteLabels(for: remotes)
        if labels != remoteLabels { remoteLabels = labels }
        let active = DirectoryBindingPresentation.activeRemotes(
            from: remotes, labels: labels, syncedRemotes: snapshot.remotes
        )
        if active != directoryRemotes { directoryRemotes = active }
    }

    ///
    private func reconcile(named name: String) async {
        guard let remote = remotes.first(where: { $0.name == name }) else {
            forgetRemoteTabs(name)
            return
        }
        if remote.state.isUp {
            await attachRemote(remote)
        } else {
            detachRemote(name)
        }
    }

    ///
    private func attachRemote(_ remote: Remote) async {
        if let inflight = remoteAttachments[remote.name] {
            await inflight.value
            return
        }
        guard remoteClients[remote.name] == nil else { return }
        let task = Task { @MainActor in await self.performAttach(remote) }
        remoteAttachments[remote.name] = task
        await task.value
        remoteAttachments.removeValue(forKey: remote.name)
    }

    ///
    ///
    private func performAttach(_ remote: Remote) async {
        for attempt in 1 ... Self.attachAttempts {
            do {
                try await attachOnce(remote)
                return
            } catch {
            guard !FeedbackText.isCancellation(error) else { return }
                remoteClients.removeValue(forKey: remote.name)?.close()
                guard stillUp(remote) else { return }
                guard attempt < Self.attachAttempts else {
                    fail(L10n.tr("Remote %@: %@", remote.name, String(describing: error)), source: remoteSource(remote.name), scope: .init(),
                         title: L10n.tr("Could not connect to %@", remoteLabel(remote.name)), guidance: L10n.tr("Sessions on that machine are preserved. Reconnect in machine settings."))
                    return
                }
                try? await Task.sleep(for: .milliseconds(400 * attempt))
            }
        }
    }

    private func stillUp(_ remote: Remote) -> Bool {
        remotes.first(where: { $0.name == remote.name })?.state.isUp == true
    }

    private func attachOnce(_ remote: Remote) async throws {
        let client = try await BrokerClient.connect(toRemote: remote.socket)
        guard stillUp(remote) else {
            client.close()
            return
        }
        remoteClients[remote.name] = client

        let identity = await client.identify()
        if let identity, !Build.compatible(identity.build, Build.coreSHA) {
            remoteBuildMismatch[remote.name] = identity.build
        } else {
            remoteBuildMismatch.removeValue(forKey: remote.name)
        }

        let listed = try await client.sessions(includeArchived: false).map { $0.tagged(origin: remote.origin) }
        let fetched = listed.filter { !$0.archived }
        let knownArchiveIDs = Set(remoteArchives.sessions.filter { $0.origin?.name == remote.name }.map(\.id))
        var sourceIDs: (all: Set<String>, archived: Set<String>)?
        if !knownArchiveIDs.isEmpty { sourceIDs = try await remoteSessionIDs(client, remote: remote) }
        guard remoteClients[remote.name] === client else {
            client.close()
            return
        }
        removedSessionIDs.subtract(listed.lazy.map(\.id))
        var archivedOnSource = Set(listed.filter(\.archived).map(\.id))
        if let sourceIDs {
            archivedOnSource.formUnion(sourceIDs.archived)
            let missing = knownArchiveIDs.subtracting(sourceIDs.all).subtracting(listed.map(\.id))
            for id in missing {
                apply(.sessionRemoved(String(id.dropFirst(remote.name.count + 1))), from: remote.origin)
            }
        }
        // An active source row can explicitly restore a confirmed archive. Pending
        // local intent still wins until this connection acknowledges its request.
        let restored = Set(fetched.compactMap { session -> String? in
            guard let entry = remoteArchives.entries[session.id], !entry.pending else { return nil }
            return session.id
        })
        try remoteArchives.remove(restored)
        let summary = try remoteDirectory.reset(remote.origin, sessions: fetched,
            archived: knownArchiveIDs.intersection(archivedOnSource), coreBuild: identity?.build)
        var fresh = try remoteDirectory.sessions(remote.name, origin: remote.origin)
        if summary.skipped > 0 {
            let present = Set(fresh.map(\.id))
            fresh += fetched.filter { !present.contains($0.id) }
            NSLog("ctx: 远端 %@ 有 %d 条会话没能记进会话目录", remote.name, summary.skipped)
        }
        syncedAgentPlaceholderIDs.subtract(fresh.map(\.id))
        changesCache.removeAll()
        changeSourcesCache.removeAll()
        replaceRemoteInventory(remote.name, with: fresh)
        offlineAfterBatch.remove(remote.name)
        offlineRemotes.remove(remote.name)
        persistRemoteDirectory()
        subscribeRemote(remote)
        requestChangeRefresh()
        clearError(source: remoteSource(remote.name))
        await replayRemoteArchives(remote.name)
        await recoverCreations(on:remote.name,client:client)
    }

    private func replayRemoteArchives(_ name: String) async {
        let pending = remoteArchives.entries.values.filter { $0.pending && $0.session.origin?.name == name }
            .sorted { $0.session.id < $1.session.id }
        for entry in pending {
            guard remoteClients[name] != nil else { return }
            guard remoteArchives.entries[entry.session.id]?.token == entry.token else { continue }
            _ = await setArchived(entry.session.archived, session: entry.session.id)
        }
    }

    ///
    private func remoteSessionIDs(_ client: BrokerClient, remote: Remote) async throws -> (all: Set<String>, archived: Set<String>) {
        let prefix = remote.name + "/"
        if let snapshot = try? await client.runtimeDraftSnapshot() {
            return (Set(snapshot.sessions.map { prefix + $0.session }),
                    Set(snapshot.sessions.filter(\.archived).map { prefix + $0.session }))
        }
        let all = try await client.sessions(includeArchived: true)
        return (Set(all.map { prefix + $0.id }), Set(all.filter(\.archived).map { prefix + $0.id }))
    }

    /// Close live connections while keeping the tab tree and local annotations.
    /// Offline rows have an explicit label and a reconnect pane.
    ///
    private func detachRemote(_ name: String, keepingRows: Bool = true) {
        offlineRemotes.insert(name)
        remoteAttachments.removeValue(forKey: name)
        remoteTasks.removeValue(forKey: name)?.cancel()
        remoteStreams.removeValue(forKey: name)?.close()
        remoteClients.removeValue(forKey: name)?.close()
        changeWatchOrigins.remove(name)
        changeRefreshGeneration += 1
        remoteBuildMismatch.removeValue(forKey: name)
        for session in sessions where session.origin?.name == name {
            paneCoordinator.terminals.removeValue(forKey: session.id)?.detach()
            paneCoordinator.agents.removeValue(forKey: session.id)?.detach()
            agentBackgroundTaskWatches.removeValue(forKey: session.id)
            paneUse.removeValue(forKey: session.id)
            browsers.removeValue(forKey: session.id)
        }
        guard keepingRows else { return }
        if applyingEventBatch || pendingEvents.contains(where: { $0.1?.name == name }) {
            offlineAfterBatch.insert(name)
        } else {
            takeRemoteOffline(name)
        }
    }

    private func subscribeRemote(_ remote: Remote) {
        guard let stream = try? BrokerEventStream(path: remote.socket) else { return }
        remoteStreams[remote.name] = stream
        remoteTasks[remote.name] = Task { [weak self] in
            for await event in stream.events {
                self?.enqueue(event, from: remote.origin)
            }
            //
            await self?.remoteStreamEnded(remote.name)
        }
    }

    private func remoteStreamEnded(_ name: String) async {
        guard remoteTasks[name] != nil, remoteClients[name] != nil else { return }
        detachRemote(name)
        guard let client else { return }
        _ = try? await client.request(.connectRemote(name: name))
        await refreshRemotes()
    }

    ///
    ///
    @discardableResult
    func addRemote(name: String, host: String, texoHome: String?, quiet: Bool = false, failure: ((Error)->Void)? = nil, validating: (()throws->Void)? = nil) async -> Bool {
        guard remoteMutationCurrent(validating,client:nil,failure:failure) else {return false}
        let scope = feedbackScope()
        guard let client else { failure?(CocoaError(.fileReadNoSuchFile)); return false }
        do {
            _ = try await client.request(
                .addRemote(name: name, host: host, texoHome: texoHome, auto: true)
            )
            guard remoteMutationCurrent(validating,client:client,failure:failure) else {return false}
        } catch {
            guard remoteMutationCurrent(validating,client:client,failure:failure) else {return false}
            failure?(error)
            guard !FeedbackText.isCancellation(error) else { return false }
            let reason: String
            if case let BrokerClient.ClientError.failed(message) = error {
                reason = message
            } else {
                reason = error.localizedDescription
            }
            if quiet {
                NSLog("ctx: 同步来的远端 %@ 没加进来：%@", name, reason)
            } else {
                fail(L10n.tr("Could not add remote: %@", reason), source: "add-remote:\(name)", scope: scope)
            }
            return false
        }
        //
        clearError(source: "add-remote:\(name)")
        let relayName = host.hasPrefix("relay:") ? String(host.dropFirst(6)) : nil
        let resolved = relayName == nil ? SSHTarget.resolve(host) : nil
        if !quiet { WebCredentialVault.shared.putRemote(
            SyncedRemote(name: name, host: host, texoHome: texoHome, auto: true,
                         sshHost: resolved?.host, sshUser: resolved?.user, sshPort: resolved?.port,
                         relayName: relayName)
        ) }
        let refreshed=await refreshRemotes(validating:validating,failure:failure)
        return validating == nil || refreshed
    }

    ///
    ///
    ///
    ///
    ///
    private var syncSessionRevisions = SessionSyncRevisions()
    private static let reuseSyncSnapshots = ProcessInfo.processInfo.environment["TEXO_SYNC_SNAPSHOT_REUSE"] != "0"
    private struct SyncSnapshotInput: Equatable {
        let revision: UInt64
        let layout: UInt64
        let machine: String
        let name: String
        let enabled: Bool
        let available: Bool
    }
    private var syncTasksCache: (input: SyncSnapshotInput, value: [SyncedTask])?
    private var syncTabsCache: (input: SyncSnapshotInput, value: [SyncedTab]?)?
    private var syncSidebarsCache: (input: SyncSnapshotInput, value: [SyncedSidebar]?)?
    private(set) var syncTaskSnapshotBuilds = 0
    private(set) var syncTabSnapshotBuilds = 0
    private(set) var syncSidebarSnapshotBuilds = 0

    private func syncSnapshotInput(_ revision: UInt64, layout: UInt64 = 0, enabled: Bool = true) -> SyncSnapshotInput {
        SyncSnapshotInput(revision: revision, layout: layout, machine: MachineIdentity.id(),
            name: MachineIdentity.name(), enabled: enabled, available: !sessions.isEmpty)
    }

    func tasksForSync() -> [SyncedTask] {
        let input = syncSnapshotInput(syncSessionRevisions.tasks)
        if Self.reuseSyncSnapshots, let cached = syncTasksCache, cached.input == input { return cached.value }
        syncTaskSnapshotBuilds += 1
        let value = buildTasksForSync()
        syncTasksCache = (input, value)
        return value
    }

    private func buildTasksForSync() -> [SyncedTask] {
        let machine = MachineIdentity.id()
        let name = MachineIdentity.name()
        let mine = sidebarSessions.compactMap { session -> SyncedTask? in
            guard !session.archived, session.origin == nil,
                  let task = session.task, !task.isEmpty,
                  case let .terminal(_, cwd, _, _) = session.kind
            else { return nil }
            return SyncedTask(
                machine: machine, machineName: name,
                session: session.id, task: task, cwd: cwd
            )
        }
        return mine
    }

    ///
    func openWebTab(url: String) {
        Task { await newWebSession(url: url, in: nil, parent: nil) }
    }

    func openWebTab(_ tab: SyncedTab) {
        openWebTab(url: tab.url)
    }

    func tabsForSync() -> [SyncedTab]? {
        let input = syncSnapshotInput(syncSessionRevisions.tabs)
        if Self.reuseSyncSnapshots, let cached = syncTabsCache, cached.input == input { return cached.value }
        syncTabSnapshotBuilds += 1
        let value = buildTabsForSync()
        syncTabsCache = (input, value)
        return value
    }

    private func buildTabsForSync() -> [SyncedTab]? {
        //
        //
        guard !sessions.isEmpty else { return nil }
        let machine = MachineIdentity.id()
        let name = MachineIdentity.name()
        return sidebarSessions.compactMap { session -> SyncedTab? in
            guard !session.archived, session.origin == nil,
                  case let .web(url, _, _) = session.kind, url != WebAddress.blank
            else { return nil }
            return SyncedTab(
                machine: machine, machineName: name, session: session.id,
                url: url, title: session.contentTitle ?? session.title, onHost: session.webOnHost
            )
        }
    }

    ///
    ///
    ///
    ///
    func sidebarsForSync() -> [SyncedSidebar]? {
        let input = syncSnapshotInput(syncSessionRevisions.sidebars, layout: workspaceLayoutGeneration)
        if Self.reuseSyncSnapshots, let cached = syncSidebarsCache, cached.input == input { return cached.value }
        syncSidebarSnapshotBuilds += 1
        let value = buildSidebarsForSync()
        syncSidebarsCache = (input, value)
        return value
    }

    private func buildSidebarsForSync() -> [SyncedSidebar]? {
        guard !sessions.isEmpty else { return nil }
        let machine = MachineIdentity.id()
        let name = MachineIdentity.name()
        return workspaces.list.enumerated().map { index, workspace in
            let members = Set(workspace.members)
            let mine = sessions.filter { members.contains($0.id) }
            let nodes = Tree.build(layout: workspace.layout, sessions: mine)
            return SyncedSidebar(
                machine: machine, machineName: name,
                workspace: workspace.id, workspaceName: workspace.name,
                current: false,
                order: index,
                nodes: Self.flattenForSync(nodes)
            )
        }
    }

    private static func flattenForSync(
        _ nodes: [TreeNode], depth: Int = 0
    ) -> [SyncedSidebar.Node] {
        nodes.flatMap { node -> [SyncedSidebar.Node] in
            switch node {
            case let .folder(folder, children):
                let inner = flattenForSync(children, depth: depth + 1)
                return [SyncedSidebar.Node(
                    isFolder: true, id: folder.id, name: folder.name, depth: depth,
                    collapsed: false,
                    count: inner.filter { !$0.isFolder }.count
                )] + inner
            case let .session(session):
                let rank: Int
                switch session.state {
                case .waiting: rank = 0
                case .busy: rank = 1
                case .exited: rank = 2
                case .idle, .scheduled: rank = 3
                }
                var url = ""
                if case let .web(address, _, _) = session.kind, address != WebAddress.blank {
                    url = address
                }
                return [SyncedSidebar.Node(
                    isFolder: false, id: session.id, name: session.displayName, depth: depth,
                    rank: rank, kind: session.kind.tag, url: url, archived: session.archived, onHost: session.webOnHost, parent: session.parentSessionID
                )]
            //
            case .change, .subagent, .external:
                return []
            }
        }
    }

    private var workspaceSyncIdentityCache: WorkspaceSyncIdentity?
    private var resolvedWorkspaceSyncMachine = ResolvedWorkspaceSyncIdentity()
    private var resolvedWorkspaceSyncIdentity: WorkspaceSyncIdentity? {
        if let workspaceSyncIdentityCache {return workspaceSyncIdentityCache}
        return resolvedWorkspaceSyncMachine.snapshot(remoteMachines:Dictionary(uniqueKeysWithValues:
            WebCredentialVault.shared.readSnapshot.remotes.map {($0.name,$0.relayName ?? "remote:\($0.name)")}))
    }
    private var workspaceSyncIdentity: WorkspaceSyncIdentity {
        if let cached = workspaceSyncIdentityCache { return cached }
        let identity = WorkspaceSyncIdentity(
            machine: MachineIdentity.relayName(),
            remoteMachines: Dictionary(uniqueKeysWithValues: WebCredentialVault.shared.readSnapshot.remotes.map {
                ($0.name, $0.relayName ?? "remote:\($0.name)")
            })
        )
        workspaceSyncIdentityCache = identity
        resolvedWorkspaceSyncMachine.remember(identity)
        return identity
    }

    /// Collect migration/lifecycle facts before syncing. User edits are recorded at mutation
    /// time; comparing an old persisted snapshot must never manufacture another move.
    func publishWorkspaceLayout(placingSessions: Set<String> = [], removingSessions: Set<String> = []) {
        guard initialWorkspaceLoadComplete else { return }
        guard !applyingSyncedWorkspaces else { return }
        let inputs = collectionInputs()
        let vault = WebCredentialVault.shared
        guard collectedLayoutInputs != inputs || !placingSessions.isEmpty || !removingSessions.isEmpty
            || (!hasPendingWorkspaceWrites && pendingWorkspacePublications == 0
                && vault.workspaceMigrationNeedsPersistence) else { return }
        let identity = inputs.layout.identity
        let value = workspaces
        let excluded = archivedLayoutIDs
        let source = sourceSessionIDs
        let archived = localArchivedIDs
        let machine = MachineIdentity.id()
        collectedLayoutInputs = inputs
        syncLayoutProjectionBuilds += 1
        enqueueWorkspacePublication {
            let legacy = WorkspaceSyncProjection.legacy(vault.readSnapshot.sidebars.filter { $0.machine.lowercased() != machine.lowercased() }, remotes: identity.remoteMachines)
            vault.migrateReplicaSnapshots(legacy: legacy)
            let projection = WorkspaceSyncProjection(value, identity: identity, excludingSessions: excluded)
            try vault.collectWorkspaceOperations(local: projection, writer: identity.machine,
                sourceSessions: source.map { Set($0.compactMap(identity.canonical)) },
                archived: Set(archived.map { identity.machine + "/" + $0 }),
                removing: Set(removingSessions.compactMap(identity.canonical)))
            if !placingSessions.isEmpty {
                try vault.recordWorkspaceEdit(from: projection, to: projection, writer: identity.machine,
                    placing: Set(placingSessions.compactMap(identity.canonical)))
            }
        }
    }

    private func enqueueWorkspacePublication(_ operation: @escaping @Sendable () throws -> Void) {
        pendingWorkspacePublications += 1
        let scope = feedbackScope()
        workspacePersistence.enqueueOperation(operation) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, Paths.root() == self.persistenceRoot else { return }
                if let error {
                    self.pendingWorkspacePublications = max(0, self.pendingWorkspacePublications - 1)
                    self.fail(error, source: "workspace-sync-save", scope: scope,
                        title: L10n.tr("Layout sync record not saved"), guidance: L10n.tr("Your local changes are preserved. Try saving again."),
                        recoveryTitle: "Retry Save", recovery: { [weak self] in self?.workspacePersistence.retry() })
                } else {
                    self.pendingWorkspacePublications = max(0, self.pendingWorkspacePublications - 1)
                    if self.pendingWorkspacePublications == 0 {
                        self.feedback.resolve(source: "workspace-sync-save")
                        self.adoptSyncedWorkspaces()
                    }
                }
            }
        }
    }

    private func recordObservedArchive(_ archived: Bool, session: String) {
        guard let id = workspaceSyncIdentity.canonical(session) else { return }
        publishWorkspaceLayout()
        let writer = MachineIdentity.relayName()
        let vault = WebCredentialVault.shared
        enqueueWorkspacePublication { try vault.recordWorkspaceArchive(session: id, archived: archived, writer: writer) }
    }

    func adoptSyncedWorkspaces() {
        guard initialWorkspaceLoadComplete else { return }
        guard !ignoreSyncedWorkspaceLayoutForProbe, !hasPendingWorkspaceWrites, pendingWorkspacePublications == 0 else { return }
        let vault = WebCredentialVault.shared
        let inputs = adoptionInputs()
        guard inputs != adoptedLayoutInputs || vault.workspaceMigrationNeedsPersistence else { return }
        syncLayoutAdoptions += 1
        let identity = inputs.collection.layout.identity
        publishWorkspaceLayout()
        guard pendingWorkspacePublications == 0, let projection = vault.readSnapshot.workspaces else { return }
        // Older peers can already have published a missing snapshot as deletion. The
        // source broker still has these live sessions: retain their last local placement
        // and repair it, instead of dropping it then adopting into whichever workspace
        // happens to be selected on the next status broadcast.
        let liveMissing = Set(sessions.filter {
            $0.origin == nil && !$0.archived && !removedSessionIDs.contains($0.id) && workspaces.owner(of: $0.id) != nil
                && identity.canonical($0.id).map { !vault.readSnapshot.inactiveSessions.contains($0) } == true
                && !projection.containsSession($0.id, identity: identity)
        }.map(\.id))
        let updated = projection.applying(to: workspaces, identity: identity,
            preservingSessions: archivedLayoutIDs.union(removedSessionIDs).union(liveMissing))
        applyingSyncedWorkspaces = true
        if updated != workspaces { workspaces = updated }
        applyingSyncedWorkspaces = false
        let cachedAgents = (SyncedAgentSessions.restore(vault.readSnapshot.sidebars.filter { $0.machine.lowercased() != MachineIdentity.id().lowercased() }, identity: identity)
            + SharedExternalSessions.restore(projection,identity:identity))
            .filter { !removedSessionIDs.contains($0.id) && projection.containsSession($0.id, identity: identity) }
        let wantedIDs = Set(cachedAgents.map(\.id))
        let removedIDs = syncedAgentPlaceholderIDs.subtracting(wantedIDs)
        if sessions.contains(where: { removedIDs.contains($0.id) }) {
            sessions.removeAll { removedIDs.contains($0.id) }
        }
        syncedAgentPlaceholderIDs.formIntersection(wantedIDs)
        let existingIDs = Set(sessions.map(\.id))
        let discovered = cachedAgents.filter { session in
            !existingIDs.contains(session.id)
                && session.origin.map { remoteClients[$0.name] == nil } == true
        }
        syncedAgentPlaceholderIDs.formUnion(discovered.map(\.id))
        if !discovered.isEmpty { sessions.append(contentsOf: discovered) }
        if !liveMissing.isEmpty { publishWorkspaceLayout(placingSessions: liveMissing) }
        for window in windows {
            if let id = window.workspaceID, updated.index(of: id) == nil { window.workspaceID = updated.currentID }
            if let selected = window.selection, stillThere(selected, in: window) == nil { window.selection = nil }
        }
        // @Published values above notify only when their actual values change.
        // Keep the entry generation: writes/merges during adoption force another
        // pass, as does a failed migration save, instead of caching a partial result.
        if !vault.workspaceMigrationNeedsPersistence { adoptedLayoutInputs = inputs }
        // Creation intent can arrive before its workspace/group. Retry once the
        // synchronized structure exists; ordinary adoption never changes an owner.
        claimUnownedSessions()
    }

    var sidebarsOnOtherMachines: [SyncedSidebar] {
        WebCredentialVault.shared.syncedSidebars(excluding: MachineIdentity.id())
    }


    ///
    ///
    func adoptSyncedRemotes() async {
        let known = Dictionary(uniqueKeysWithValues: remotes.map { ($0.name, $0) })
        let me = SSHTarget.sanitize(name: MachineIdentity.name())
        for remote in WebCredentialVault.shared.readSnapshot.remotes {
            if remote.desktop && (remote.relayName == MachineIdentity.relayName() || remote.relayName == nil && remote.name == me) { continue }
            guard let relayName = remote.relayName, !relayName.isEmpty else { continue }
            let host = "relay:\(relayName)"
            if let existing = known[remote.name], existing.host == host { continue }
            let added = await addRemote(
                name: remote.name, host: host, texoHome: remote.texoHome, quiet: true
            )
            if !added, remotes.contains(where: { $0.host == host && $0.name != remote.name }) {
                NSLog("ctx: 同步来的远端 %@ 和已有的指着同一台机器、本机又收不下，删掉", remote.name)
                WebCredentialVault.shared.removeRemote(name: remote.name)
            }
        }
    }

    @discardableResult
    func removeRemote(_ name: String, failure: ((Error)->Void)? = nil, validating: (()throws->Void)? = nil) async -> Bool {
        guard remoteMutationCurrent(validating,client:nil,failure:failure) else {return false}
        let scope = feedbackScope()
        guard let client else {
            failure?(CocoaError(.fileReadNoSuchFile))
            fail(L10n.tr("Could not remove %@. Core is disconnected.", name), source: "remove-remote:\(name)", scope: scope)
            return false
        }
        do {
            _ = try await client.request(.removeRemote(name: name))
            guard remoteMutationCurrent(validating,client:client,failure:failure) else {return false}
        } catch {
            guard remoteMutationCurrent(validating,client:client,failure:failure) else {return false}
            failure?(error)
            guard !FeedbackText.isCancellation(error) else { return false }
            let reason: String
            if case let BrokerClient.ClientError.failed(message) = error {
                reason = message
            } else {
                reason = error.localizedDescription
            }
            fail(L10n.tr("Could not remove %@: %@", name, reason), source: "remove-remote:\(name)", scope: scope)
            return false
        }
        clearError(source: "remove-remote:\(name)")
        let cacheSaved = forgetRemoteTabs(name)
        WebCredentialVault.shared.removeRemote(name: name)
        let refreshed=await refreshRemotes(validating:validating,failure:failure)
        return cacheSaved && (validating == nil || refreshed)
    }

    ///
    @discardableResult
    func installRemoteCore(_ name: String, requestID: String = UUID().uuidString.lowercased(), validating: (()throws->Void)? = nil, done: @escaping @MainActor (Bool)->Void = {_ in}) -> String? {
        guard remoteMutationCurrent(validating,client:nil,failure:nil) else {return nil}
        let originalClient=client
        let published = remotes.first { $0.name == name }?.isRelay == true
        let headless=NativeBusinessHost.isHeadless
        let ctx=headless ? RemoteCoreInstaller.explicitBusinessCtx(Self.texoBinary):nil
        return remoteInstaller.install(name, ctx:ctx, published: published, requiresExplicitCtx:headless, requestID: requestID) { [weak self] ok in
            done(ok)
            guard ok else { return }
            Task {
                guard let self,self.remoteMutationCurrent(validating,client:originalClient,failure:nil) else {return}
                await self.refreshRemotes(validating:validating)
            }
        }
    }

    @discardableResult
    func setRemoteConnected(_ connected: Bool, name: String, failure: ((Error)->Void)? = nil, validating: (()throws->Void)? = nil) async -> Bool {
        guard remoteMutationCurrent(validating,client:nil,failure:failure) else {return false}
        let scope = feedbackScope()
        guard let client else { failure?(CocoaError(.fileReadNoSuchFile)); return false }
        if !connected { detachRemote(name) }
        var accepted = false
        do {
            _ = try await requestRemoteConnection(connected,name:name,using:client)
            guard remoteMutationCurrent(validating,client:client,failure:failure) else {return false}
            accepted = true
        } catch {
            guard remoteMutationCurrent(validating,client:client,failure:failure) else {return false}
            failure?(error)
            guard !FeedbackText.isCancellation(error) else { return false }
            fail(L10n.tr("Remote %@: %@", name, String(describing: error)), source: remoteSource(name), scope: scope,
                 title: L10n.tr("Could not update machine connection"), guidance: L10n.tr("Check the network and machine status, then try again."))
        }
        guard remoteMutationCurrent(validating,client:client,failure:failure) else {return false}
        let refreshed=await refreshRemotes(validating:validating,failure:failure)
        return accepted && (validating == nil || refreshed)
    }

    /// Shared request primitive; GUI keeps its original feedback/refresh policy.
    private func requestRemoteConnection(_ connected: Bool, name: String, using client: BrokerClient) async throws -> BrokerResponse {
        return try await client.request(connected ? .connectRemote(name:name):.disconnectRemote(name:name))
    }

    ///
    private func subscribe() -> Bool {
        guard let stream = try? BrokerEventStream() else {
            brokerLink = .lost(L10n.tr("Could not subscribe to Core events"))
            return false
        }
        eventStream = stream
        eventTask = Task { [weak self] in
            for await event in stream.events { self?.enqueue(event) }
            await self?.localStreamEnded(stream)
        }
        return true
    }

    ///
    ///
    private func localStreamEnded(_ stream: BrokerEventStream) async {
        guard eventStream === stream else { return }
        eventStream = nil
        eventTask = nil
        client?.close()
        client = nil
        brokerLink = .lost(L10n.tr("Disconnected from Core"))
        sidebarPresentationReadiness.unavailable()
        scheduleReconnect()
    }

    ///
    ///
    private func scheduleReconnect() {
        guard reconnectTask == nil, !brokerVersionMismatchBlocked else { return }
        reconnectTask = Task { [weak self] in
            var delay = Duration.milliseconds(300)
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                guard let self else { return }
                await self.connectLocal()
                if self.brokerLink.isConnected {
                    self.reconnectTask = nil
                    await self.refreshRemotes()
                    return
                }
                if self.brokerVersionMismatchBlocked {
                    self.reconnectTask = nil
                    return
                }
                delay = min(delay * 2, .seconds(5))
            }
            self?.reconnectTask = nil
        }
    }

    ///
    ///
    func ingestForProbe(_ list: [Session]) {
        for session in list { apply(.sessionAdded(session)) }
    }

    func removeForProbe(_ id: String, from origin: RemoteOrigin? = nil) {
        apply(.sessionRemoved(id), from: origin)
    }

    ///
    func updateForProbe(_ session: Session) { apply(.sessionChanged(session)) }
    /// Simulate a broker list without N individual broadcasts for scale probes.
    func inventoryForProbe(_ list: [Session]) { sessions = list }


    func enqueueForProbe(_ session: Session) { enqueue(.sessionChanged(session)) }

    func enqueueForProbe(_ event: BrokerEvent, from origin: RemoteOrigin? = nil) {
        enqueue(event, from: origin)
    }


    ///
    ///
    ///
    private func enqueue(_ event: BrokerEvent, from origin: RemoteOrigin? = nil) {
        pendingEvents.append((event, origin))
        guard !eventFlushScheduled else { return }
        let since = CFAbsoluteTimeGetCurrent() - lastEventFlush
        guard since < Self.eventFlushWindow else { flushEvents(); return }
        eventFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (Self.eventFlushWindow - since)) { [weak self] in
            self?.flushEvents()
        }
    }

    private func flushEvents() {
        eventFlushScheduled = false
        lastEventFlush = CFAbsoluteTimeGetCurrent()
        let batch = pendingEvents
        pendingEvents = []
        applyingEventBatch = true
        for (event, origin) in batch { apply(event, from: origin) }
        applyingEventBatch = false
        let disconnected = offlineAfterBatch
        offlineAfterBatch = []
        for name in disconnected.sorted() where offlineRemotes.contains(name) { takeRemoteOffline(name) }
        if remoteDirectoryDirty { persistRemoteDirectory() }
    }

    private var applyingEventBatch = false
    private var offlineAfterBatch: Set<String> = []

    private var pendingEvents: [(BrokerEvent, RemoteOrigin?)] = []
    private var eventFlushScheduled = false
    private var lastEventFlush: CFAbsoluteTime = 0
    private static let eventFlushWindow: CFTimeInterval = 1.0 / 60.0

    func flushEventsForProbe() { flushEvents() }

    private func apply(_ event: BrokerEvent, from origin: RemoteOrigin? = nil) {
        if let runtime=NativeBusinessHost.current,(try? runtime.check()) == nil {return}
        switch event {
        case let .gitChanged(paths):
            requestChangeRefresh(Set(paths.map { MachinePath(origin: origin?.name, path: $0) }))
        case let .sessionAdded(raw):
            if let origin { recordRemoteEvent(event, from: origin) }
            requestChangeRefresh()
            if origin == nil { sourceSessionIDs?.insert(raw.id) }
            let session = remoteArchives.applying(to: origin.map { raw.tagged(origin: $0) } ?? raw)
            paneCoordinator.terminals[session.id]?.reattach(to: session)
            storeSession(session)
            updateAttention { $0.observe(session) }
        case let .sessionChanged(raw):
            if let origin { recordRemoteEvent(event, from: origin) }
            if origin == nil { sourceSessionIDs?.insert(raw.id) }
            let incoming = origin.map { raw.tagged(origin: $0) } ?? raw
            let session = remoteArchives.applying(to: incoming)
            if origin != nil, remoteArchives.entries[session.id]?.pending == false, !incoming.archived {
                do { try remoteArchives.remove([session.id]) }
                catch { archiveLocationFailed(session.id, error: error) }
            }
            if let i = sessionIndex.positions[session.id] {
                if session.state != inventory[i].state, AttentionQueue.kind(of: session.state) == .review {
                    acknowledgeFocusedReview(in: activeWindow, incoming: session)
                }
                let archiveChanged = inventory[i].archived != session.archived
                updateAttention {
                    $0.stateChanged(session.id, from: inventory[i].state, to: session.state)
                    $0.observe(session)
                }
                guard inventory[i] != session else { return }
                if inventory[i].archived != session.archived ||
                    ChangeQuery(ChangeSession(inventory[i])) != ChangeQuery(ChangeSession(session)) ||
                    (inventory[i].state != session.state && !session.state.isBusy) {
                    requestChangeRefresh(for: session)
                }
                // The query cache validates the file-related inputs on read.
                // Title/activity updates do not invalidate file-change results.
                paneCoordinator.terminals[session.id]?.reattach(to: session)
                paneCoordinator.agents[session.id]?.syncAuthority(isBusy: session.state.isBusy)
                syncWebPane(session)
                storeSession(session)
                if archiveChanged { recordObservedArchive(session.archived, session: session.id) }
                if archiveChanged, session.archived, session.offersTUIView { retireTUIViews(of: session) }
            } else {
                storeSession(session)
                requestChangeRefresh()
                updateAttention { $0.observe(session) }
            }
        case let .sessionRemoved(rawID):
            if let origin { recordRemoteEvent(event, from: origin) }
            requestChangeRefresh()
            if origin == nil { sourceSessionIDs?.remove(rawID) }
            let id = origin.map { "\($0.name)/\(rawID)" } ?? rawID
            if origin != nil {
                do { try remoteArchives.remove([id]) }
                catch { archiveLocationFailed(id, error: error) }
            }
            removedSessionIDs.insert(id)
            archivedLayoutIDs.remove(id)
            if origin == nil { localArchivedIDs.remove(id) }
            feedback.resolve(source: "session-operation:\(id)")
            feedback.resolve(source: "rename:\(id)")
            feedback.resolve(source: "restart:\(id)")
            changesCache.removeValue(forKey: id)
            changeSourcesCache.removeValue(forKey: id)
            let removedPanel = session(withID: id).flatMap { $0.offersTUIView ? $0 : nil }
            sessions.removeAll { $0.id == id }
            if let removedPanel { retireTUIViews(of: removedPanel) }
            updateAttention { $0.forget(id) }
            paneCoordinator.terminals.removeValue(forKey: id)?.detach()
            paneCoordinator.agents.removeValue(forKey: id)?.detach()
            agentBackgroundTaskWatches.removeValue(forKey: id)
            subagentsBySession.removeValue(forKey: id)
            paneUse.removeValue(forKey: id)
            paneCoordinator.web.removeValue(forKey: id)
            browsers.removeValue(forKey: id)
            // See [`Workspaces.forget(session:)`].
            workspaces.forget(session: id)
            do { try archivedSidebar.forget(id) }
            catch { fail(L10n.tr("Could not clean up archive recovery information: %@", String(describing: error)), source: "archive-location:\(id)") }
            // Actual broker removal is evidence; a missing layout snapshot alone is not.
            publishWorkspaceLayout(removingSessions: [id])
            expandedSessions.remove(id)
            if openedChange?.session == id { openedChange = nil }
            if openedSubagent?.session == id { openedSubagent = nil }
            if selection == DragPayload.session(id).text { selection = nil }

        case let .remoteChanged(remote):
            guard origin == nil else { return }
            if let i = remotes.firstIndex(where: { $0.name == remote.name }) {
                remotes[i] = remote
            } else {
                remotes.append(remote)
                remotes.sort { $0.name < $1.name }
            }
            refreshRemoteLabels()
            Task { await self.reconcile(named: remote.name) }
        case let .remoteRemoved(name):
            guard origin == nil else { return }
            remotes.removeAll { $0.name == name }
            refreshRemoteLabels()
            forgetRemoteTabs(name)
        case .controlPlaneChanged:
            guard origin == nil else { return }
            controlPlaneChanges.send()
            refreshControlPlaneTasks()
        case .layoutChanged:
            guard origin == nil else { return }
            if !hasPendingWorkspaceWrites, let client {
                Task { @MainActor [weak self, weak client] in
                    guard let self, let client, !self.hasPendingWorkspaceWrites else { return }
                    let generation = self.workspaceLayoutGeneration
                    if let (loaded, _) = try? await client.engineWorkspacesLoad(),
                       let loaded, self.client === client, generation == self.workspaceLayoutGeneration,
                       !self.hasPendingWorkspaceWrites {
                        self.restorePersistedWorkspaces(loaded, stamp: WorkspacesStore.stamp())
                    }
                }
            }
        case .settingsChanged:
            guard origin == nil else { return }
        case .syncStateChanged, .vaultChanged:
            // These events describe the Core journal. The Mac vault reports its own
            // durable changes through SyncCoordinator.onVaultChanged.
            break
        case let .hostMemoryChanged(blocked, reason):
            let key = origin?.name ?? "local"
            if blocked {
                let raw = reason ?? "HOST_MEMORY_LOW:"
                let label = origin.map { remoteLabel($0.name) }
                let notice = HostMemoryNotice.parse(raw, machineLabel: label)
                    ?? HostMemoryNotice(
                        kind: .low,
                        title: "\(label.map { "远端 \($0) " } ?? "本机")内存已达上限，已暂缓启动",
                        message: raw,
                        pendingStatus: "内存已达上限，已暂缓启动；草稿已保留",
                        detail: raw
                    )
                reportHostMemoryNotice(notice, remote: origin?.name, scope: FeedbackScope(), diagnostics: raw)
            } else {
                hostMemoryNotificationThrottle.clear(key: key)
                feedback.resolve(source: "host-memory:\(key)")
            }
        }
    }

    func archiveSidebarRecord(_ id: String) throws -> ArchiveSessions.SidebarLocations.Record? {
        try archivedSidebar.record(for:id)
    }
    func moveArchiveDocument(_ id: String, expectedWorkspace: String, workspace: String, folder: String?) async throws {
        let command: [String:Any] = ["op":"manage_session","session":id,"expected_workspace":expectedWorkspace,
            "action":["kind":"move","workspace":workspace,"folder":folder as Any? ?? NSNull()]]
        let reply=await applyWorkspaceCommand(try JSONSerialization.data(withJSONObject:command))
        guard let value=try JSONSerialization.jsonObject(with:reply) as? [String:Any], value["value"] != nil
        else {throw CocoaError(.fileWriteUnknown)}
    }
    func archiveSupportsSavedHistory(_ session: Session) async -> Bool {
        guard let source=route(session.id),let identity=await source.client.identify() else {return false}
        return identity.features.contains("read_agent_history")
    }
    func readArchiveHistory(_ session: Session, epoch: String?, before: UInt64?) async throws -> Data {
        guard let route=route(session.id),
              case let .agentHistory(id,page)=try await route.client.request(.readAgentHistory(session:session.rawID,epoch:epoch,before:before)),
              id==session.rawID else {throw ArchiveHistoryError.disconnected}
        return page
    }

    /// Archive adapter borrows the exact source connection, including after a tab
    /// has been deleted. Never route an absent remote ID through the local broker.
    func archiveResource(machine: String) async throws -> String? {
        guard archiveConnectedSources.contains(machine == "local" ? "" : machine) else {
            if machine != "local" { return nil }
            throw ArchiveHistoryError.disconnected
        }
        guard let source = machine == "local" ? client : remoteClients[machine],
              case let .creationScope(scope) = try await source.request(.creationScope), !scope.isEmpty
        else { throw ArchiveHistoryError.disconnected }
        return scope
    }


    var tuiViewStatus: [String: TUIViewStatus] = [:] {
        didSet { if oldValue != tuiViewStatus { compositionChanges.send() } }
    }
    var tuiViewOpening: Set<String> = []
    var tuiViewAttachTimes: [String: [Date]] = [:]

    func requestOnRoute(of id: String, _ build: (String) -> BrokerRequest) async throws -> BrokerResponse {
        guard let route = route(id) else { throw BrokerClient.ClientError.failed(L10n.tr("Origin machine disconnected")) }
        return try await route.client.request(build(route.id))
    }

    func storeHiddenSession(_ raw: Session, origin: RemoteOrigin?) -> Session {
        let created = origin.map { raw.tagged(origin: $0) } ?? raw
        if session(withID: created.id) == nil { storeSession(created) }
        return created
    }

    func forgetHiddenSession(_ session: Session) {
        guard self.session(withID: session.id) != nil else { return }
        apply(.sessionRemoved(session.rawID), from: session.origin)
    }


    ///
    private func route(_ key: String) -> (client: BrokerClient, id: String)? {
        guard let session = self.session(withID: key) else {
            return client.map { ($0, key) }
        }
        guard let name = session.origin?.name else {
            return client.map { ($0, session.rawID) }
        }
        return remoteClients[name].map { ($0, session.rawID) }
    }


    ///
    enum NewSessionProgram: String, CaseIterable, Identifiable {
        case shell, ctxAgent, claudePanel, claudeInteractive, codex, codexPanel, opencode, opencodePanel, deepseek, kimi, grokPanel, antigravity, antigravityPanel, ctxAgentTui, kimiTui, grokTui, deepseekTui, minimaxTui, minimax

        var id: String { rawValue }

        var label: String {
            switch self {
            case .shell: "Terminal"
            case .ctxAgentTui: "Texo Agent TUI"
            case .minimax: "MiniMax Code"
            case .minimaxTui: "MiniMax Code TUI"
            case .kimiTui: "Kimi Code TUI"
            case .grokTui: "Grok Build TUI"
            case .deepseekTui: "DeepSeek TUI"
            case .ctxAgent: "Texo Agent"
            case .claudePanel: "Claude"
            case .claudeInteractive: "Claude TUI"
            case .codex: "Codex TUI"
            case .codexPanel: "Codex"
            case .opencode: "OpenCode TUI"
            case .opencodePanel: "OpenCode"
            case .deepseek: "DeepSeek"
            case .kimi: "Kimi Code"
            case .grokPanel: "Grok Build"
            case .antigravity: "Antigravity TUI"
            case .antigravityPanel: "Antigravity"
            }
        }

        var creationLabel: String { label }

        var tuiName: String {
            switch self {
            case .ctxAgentTui: "Texo Agent"
            case .minimaxTui: "MiniMax Code"
            case .kimiTui: "Kimi Code"
            case .grokTui: "Grok Build"
            case .deepseekTui: "DeepSeek"
            case .claudeInteractive: "Claude"
            case .codex: "Codex"
            case .opencode: "OpenCode"
            case .antigravity: "Antigravity"
            default: label
            }
        }

        ///
        var icon: MenuIcon {
            switch self {
            case .shell: .shell
            case .ctxAgentTui: .agent(.ctxAgent, inApp: false)
            case .ctxAgent: .agent(.ctxAgent, inApp: true)
            case .claudeInteractive: .agent(.claude, inApp: false)
            case .claudePanel: .agent(.claude, inApp: true)
            case .codex: .agent(.codex, inApp: false)
            case .codexPanel: .agent(.codex, inApp: true)
            case .opencode: .agent(.opencode, inApp: false)
            case .opencodePanel: .agent(.opencode, inApp: true)
            case .deepseek, .deepseekTui: .agent(.deepseek, inApp: streamsEvents)
            case .minimax, .minimaxTui: .agent(.minimax, inApp: streamsEvents)
            case .kimi, .kimiTui: .agent(.kimi, inApp: streamsEvents)
            case .grokPanel, .grokTui: .agent(.grok, inApp: streamsEvents)
            case .antigravity, .antigravityPanel: .agent(.antigravity, inApp: streamsEvents)
            }
        }

        ///
        static let defaultAgentOrder: [NewSessionProgram] = [
            .claudePanel, .codexPanel, .opencodePanel, .antigravityPanel, .kimi, .deepseek, .grokPanel, .minimax, .ctxAgent,
        ]

        var tuiPartner: NewSessionProgram? {
            switch self {
            case .claudePanel: .claudeInteractive
            case .codexPanel: .codex
            case .ctxAgent: .ctxAgentTui
            case .opencodePanel: .opencode
            case .deepseek: .deepseekTui
            case .kimi: .kimiTui
            case .grokPanel: .grokTui
            case .antigravityPanel: .antigravity
            case .minimax: .minimaxTui
            default: nil
            }
        }

        static func agentOrder(_ saved: [String]) -> [NewSessionProgram] {
            var seen = Set<NewSessionProgram>()
            let picked = saved.compactMap(NewSessionProgram.init(rawValue:))
                .filter { defaultAgentOrder.contains($0) && seen.insert($0).inserted }
            return picked + defaultAgentOrder.filter { !seen.contains($0) }
        }

        var isClaude: Bool { self == .claudeInteractive || self == .claudePanel }

        static func menuGroups(order saved: [String] = []) -> [[NewSessionProgram]] {
            let panels = agentOrder(saved)
            return [panels, panels.compactMap(\.tuiPartner), [.shell]]
        }

        ///
        @MainActor
        func command(on remote: Remote? = nil) -> [String] {
            let ctx: String = {
                guard let remote else { return WorkspaceModel.texoBinary }
                if let path = remote.texoBin, path.hasPrefix("/") { return path }
                if let root = remote.texoHome, root.hasPrefix("/") {
                    return (root as NSString).appendingPathComponent("bin/texo")
                }
                if let home = remote.home {
                    return (home as NSString).appendingPathComponent(".texo/bin/texo")
                }
                return "texo"
            }()
            switch self {
            case .shell: return []
            case .ctxAgent, .ctxAgentTui:
                let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/texo-agent")
                let executable: String
                if remote != nil && ctx.hasPrefix("/") {
                    executable = ((ctx as NSString).deletingLastPathComponent as NSString).appendingPathComponent("texo-agent")
                } else {
                    executable = remote == nil && FileManager.default.isExecutableFile(atPath: bundled.path)
                        ? bundled.path : "texo-agent"
                }
                return self == .ctxAgent ? [executable, "--stdio"] : [executable]
            case .minimax: return [ctx, "minimax-app"]
            case .minimaxTui: return [ctx, "minimax-tui"]
            case .kimiTui: return [ctx, "kimi-tui"]
            case .grokTui: return [ctx, "grok-tui"]
            case .deepseekTui: return [ctx, "deepseek-tui"]
            case .codex: return ["codex"]
            case .opencode: return ["opencode"]
            case .opencodePanel: return [ctx, "opencode-app"]
            case .codexPanel: return [ctx, "codex-app"]
            case .claudeInteractive: return ["claude"]
            case .claudePanel: return [ctx, "claude-app"]
            case .deepseek: return [ctx, "deepseek-app"]
            case .kimi: return [ctx, "kimi-app"]
            case .grokPanel: return [ctx, "grok-app"]
            case .antigravity: return ["agy"]
            case .antigravityPanel: return [ctx, "antigravity-app"]
            }
        }

        @MainActor
        func command(prompt: String, on remote: Remote? = nil) -> [String] {
            let prefix: [String]
            switch self {
            case .antigravity: prefix = ["--prompt-interactive"]
            case .opencode, .ctxAgent, .ctxAgentTui: prefix = ["--prompt"]
            case .deepseekTui, .kimiTui, .grokTui, .minimaxTui, .minimax: prefix = ["--"]
            default: prefix = []
            }
            return command(on: remote) + prefix + [prompt]
        }

        ///
        var needsLoginShell: Bool { self != .shell }

        var streamsEvents: Bool {
            switch self {
            case .ctxAgent, .codexPanel, .claudePanel, .opencodePanel,
                 .deepseek, .kimi, .grokPanel, .antigravityPanel, .minimax:
                return true
            default:
                return false
            }
        }

        var hostedInTmux: Bool { false }

        ///
        ///
        static func agents() -> [NewSessionProgram] {
            allCases.filter { $0 != .shell }
        }
    }

    ///
    ///
    ///
    ///
    /// `resolvedCwd` goes through the layout kernel (JSON encode of the whole
    /// workspace + FFI). The welcome projection asks on every composition change,
    /// i.e. on every session event; the answer only depends on these inputs.
    private var localDirectoryCache: (workspace: Workspace, folder: String?, value: String)?

    func localDirectory(for folder: String?, in window: WindowState? = nil) -> String {
        let workspace = workspaces[workspaceID(of: window ?? activeWindow)] ?? workspaces.current
        if let cache = localDirectoryCache, cache.folder == folder, cache.workspace == workspace { return cache.value }
        let value = workspace.resolvedCwd(of: folder) ?? FileManager.default.homeDirectoryForCurrentUser.path
        localDirectoryCache = (workspace, folder, value)
        return value
    }

    func newSession(
        in folder: String?, program explicitProgram: NewSessionProgram? = nil, cwd: String? = nil,
        on remote: String? = nil, at destination: SessionCreationDestination? = nil,
        isolate: Bool? = nil, isolationMode: IsolationMode? = nil
    ) async {
        let destination = destination ?? creationDestination(in: folder)
        guard let workspace = workspaces[destination.workspace] else {
            fail("The original workspace was deleted; create a new session")
            return
        }
        if let id = destination.parentSession {
            guard let parent = session(withID: id), !parent.archived else {
                fail(L10n.tr("The parent session was removed or archived. Select a parent session again."))
                return
            }
        }
        let program = explicitProgram ?? .shell
        var directory: String
        let hasBoundDirectory: Bool
        if let remote {
            if cwd == nil, workspace.resolvedCwd(of: destination.folder, on: remote) == nil,
               let project = projectFolder(containing: destination.folder, in: destination.workspace),
               remoteClients[remote] != nil {
                afterRemoteCwdPick = (owner: .folder(project), remote: remote, consumesPick: false, run: { [weak self] _ in
                    Task { await self?.newSession(in: folder, program: explicitProgram, on: remote,
                                                  at: destination, isolate: isolate, isolationMode: isolationMode) }
                })
                chooseRemoteCwd(for: .folder(project), on: remote, purpose: .beforeCreate)
                return
            }
            let boundCwd = cwd ?? workspace.resolvedCwd(of: destination.folder, on: remote)
            let remoteHome = remotes.first { $0.name == remote }?.home ?? ""
            directory = boundCwd ?? remoteHome
            hasBoundDirectory = boundCwd.map { !$0.isEmpty && $0 != remoteHome } ?? false
        } else {
            let boundCwd = cwd ?? workspace.resolvedCwd(of: destination.folder)
            let localHome = FileManager.default.homeDirectoryForCurrentUser.path
            directory = boundCwd ?? localHome
            hasBoundDirectory = boundCwd.map { !$0.isEmpty && $0 != localHome } ?? false
        }
        let shouldIsolate = isolate ?? (settings.isolateNewSessionsByDefault && hasBoundDirectory)
        let effectiveIsolationMode = isolationMode ?? settings.isolationMode
        var preparedIsolation: PreparedIsolation?
        var isolationTarget: BrokerClient?
        let remoteDescriptor = remote.flatMap { name in remotes.first { $0.name == name } }
        let command = program.command(on: remoteDescriptor)
        func request(in cwd: String) -> BrokerRequest {
            .createSession(
                command: command, cwd: cwd, title: nil,
                login: program.needsLoginShell, stream: program.streamsEvents,
                tmux: program.hostedInTmux,
                parent: destination.parentSession.flatMap { id in
                    guard let parent = session(withID: id) else { return nil }
                    if parent.origin?.name == remote { return parent.rawID }
                    return "\(parent.origin?.name ?? "local")/\(parent.rawID)"
                }
            )
        }

        // Reserve the row and draft before the first suspension. Only the final
        // request below, with the isolated cwd, can go to the session host.
        let tab = beginSessionCreation(request(in: directory), at: destination, what: "Session")
        if shouldIsolate {
            tab.preparingIsolation()
            if remote == nil, let tool = AgentToolStatus.requiredForLaunch(command: command, stream: program.streamsEvents) {
                agentTools(nil).prewarmDuringIsolation(tool)
            }
            let target = brokerClient(forOrigin: remote)
            do {
                if let target, await target.cachedIdentify()?.features.contains("session_cleanup") == true {
                    guard !tab.closed else { return }
                    guard case let .sessionCleanup(data) = try await target.request(
                        .prepareIsolatedWorkspace(source: directory, mode: effectiveIsolationMode)
                    ) else {
                        throw BrokerClient.ClientError.failed(L10n.tr("Could not create the isolated workspace. Try again."))
                    }
                    let prepared = try JSONDecoder().decode(PreparedIsolation.self, from: data)
                    directory = prepared.path
                    preparedIsolation = prepared
                    isolationTarget = target
                } else {
                    guard !tab.closed else { return }
                    let gitClient: any GitRunning = target ?? LocalGit()
                    directory = try await GitWorktree.create(in: directory, on: gitClient)
                }
            } catch {
                guard !tab.closed else { return }
                tab.failed()
                fail(error.localizedDescription, scope: feedbackScope(in: destination.window, workspace: destination.workspace))
                sidebarChanges.send()
                return
            }
            guard !tab.closed else { return }
            tab.preparingSession()
        }
        let onCreated: (@MainActor (Session) -> Void)?
        if let prepared = preparedIsolation {
            onCreated = { [weak isolationTarget] created in
                Task { @MainActor in
                    _ = try? await isolationTarget?.request(
                        .addManagedPath(session: created.rawID, managed: prepared.managed)
                    )
                }
            }
        } else {
            onCreated = nil
        }
        await create(request(in: directory), in: folder, what: "Session", on: remote,
                     at: destination, pendingTab: tab, onCreated: onCreated)
    }

    enum TUISwitchTarget: Equatable {
        case returnToPanel(Session)
    }

    func resolvedAgentResumeTarget(for session: Session) -> (tool: String, id: String?, cwd: String)? {
        guard case let .agentStream(command, streamCwd, _, _) = session.kind,
              let brand = session.streamProgram,
              brand == "codex" || brand == "claude"
        else { return nil }

        let reportedID = agentStreamModel(for: session)?.reportedAgentSessionID
        let brokerID = (session.agent?.tool.rawName == brand) ? session.agent?.id : nil
        var agentID = (brokerID?.isEmpty == false ? brokerID : nil)
            ?? (reportedID?.isEmpty == false ? reportedID : nil)

        var resolvedCwd = (session.agent?.cwd.isEmpty == false ? session.agent?.cwd : nil)
            ?? (agentStreamModel(for: session)?.cwd?.isEmpty == false ? agentStreamModel(for: session)?.cwd : nil)
            ?? (!streamCwd.isEmpty ? streamCwd : nil)

        if session.origin == nil && (agentID == nil || resolvedCwd == nil) {
            let recordName: String = if brand == "codex" {
                "codex.json"
            } else if command.contains("claude-tmux-app") {
                "claude-tmux.json"
            } else {
                "claude.json"
            }
            let recordURL = URL(fileURLWithPath: Paths.root())
                .appendingPathComponent("agents", isDirectory: true)
                .appendingPathComponent(session.rawID, isDirectory: true)
                .appendingPathComponent(recordName)
            if let data = try? Data(contentsOf: recordURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let idKey = brand == "codex" ? "thread_id" : "session_id"
                if agentID == nil, let diskID = obj[idKey] as? String, !diskID.isEmpty {
                    agentID = diskID
                }
                if resolvedCwd == nil, let diskCwd = obj["cwd"] as? String, !diskCwd.isEmpty {
                    resolvedCwd = diskCwd
                }
            }
        }

        let fallbackCwd: String
        if let remoteName = session.origin?.name {
            fallbackCwd = remotes.first { $0.name == remoteName }?.home ?? ""
        } else {
            fallbackCwd = FileManager.default.homeDirectoryForCurrentUser.path
        }
        return (brand, agentID, resolvedCwd ?? fallbackCwd)
    }

    func linkedPanelSession(for tui: Session) -> Session? {
        guard case .terminal = tui.kind else { return nil }
        let brand = tui.brandProgram
        guard brand == "codex" || brand == "claude" else { return nil }
        if let agentID = tui.agent?.id, !agentID.isEmpty {
            return sessions.first(where: { candidate in
                !candidate.archived
                    && candidate.origin?.name == tui.origin?.name
                    && candidate.streamProgram == brand
                    && resolvedAgentResumeTarget(for: candidate)?.id == agentID
            })
        }
        return nil
    }

    func tuiSwitchTarget(for session: Session) -> TUISwitchTarget? {
        if let panel = linkedPanelSession(for: session) {
            return .returnToPanel(panel)
        }
        return nil
    }

    ///
    ///
    ///
    func forkSession(_ id: String) async {
        guard let session = self.session(withID: id), session.canFork,
              case let .agentStream(command, cwd, _, login) = session.kind
        else {
            fail(L10n.tr("This session cannot be forked"))
            return
        }
        let forked = session.isCtxAgentPanel
            ? command + ["--fork-from", session.rawID]
            : [command[0], command[1], "--fork-from", session.rawID]
        await create(
            .createSession(
                command: forked,
                cwd: cwd,
                title: L10n.tr("%@ (fork)", session.title),
                login: login, stream: true, tmux: false
            ),
            in: layout.placement[session.id],
            what: "Fork",
            on: session.origin?.name
        )
    }

    // Resolve the binding once the selection settles. Never speculate on a
    // remote machine, a session's private cwd, or the unbound home fallback.
    private var isolationWarmup: Task<Void, Never>?
    private var lastIsolationHint: (path: String, time: ContinuousClock.Instant)?

    private func scheduleIsolationWarmup() {
        isolationWarmup?.cancel()
        isolationWarmup = nil
        guard settings.isolateNewSessionsByDefault, settings.isolationMode == .cow,
              client != nil, activeWindow.selection.flatMap({ pendingSessionTabs[$0] }) == nil else { return }
        isolationWarmup = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard let self, !Task.isCancelled, let target = self.client,
                  self.settings.isolateNewSessionsByDefault, self.settings.isolationMode == .cow,
                  let workspace = self.workspaces[self.workspaceID(of: self.activeWindow)],
                  let path = workspace.resolvedCwd(of: self.focusedFolder), path.hasPrefix("/"),
                  path != "/", path != FileManager.default.homeDirectoryForCurrentUser.path else { return }
            if let last = self.lastIsolationHint, last.path == path,
               last.time.duration(to: .now) < .seconds(30) { return }
            guard await target.cachedIdentify()?.features.contains("isolation_standby") == true,
                  !Task.isCancelled, target === self.client else { return }
            self.lastIsolationHint = (path, .now)
            _ = try? await target.request(.warmIsolatedWorkspace(source: path))
        }
    }

    func warmIsolatedWorkspace(source: String, on remote: String?) {
        if remote == nil { isolationWarmup?.cancel() }
        guard let target = brokerClient(forOrigin: remote) else { return }
        Task {
            if await target.cachedIdentify()?.features.contains("isolation_standby") == true {
                _ = try? await target.request(.warmIsolatedWorkspace(source: source))
            }
        }
    }

    ///
    func promptForNewSession(
        in folder: String?, window: WindowState? = nil,
        program: NewSessionProgram? = nil, parentSession: Session? = nil
    ) {
        let remote = parentSession?.origin?.name
        agentTools(remote).prewarmForLaunch()
        var destination = creationDestination(in: folder, window: window)
        destination.parentSession = parentSession?.id
        let program = program ?? NewSessionMemory.program(on: remote)
            ?? NewSessionProgram.agentOrder(settings.agentOrder).first ?? .claudePanel
        omnibar.show(model: self, in: folder, on: remote,
                     at: destination, creation: .program(program))
    }

    ///
    func promptForWebSession(
        in folder: String?, on remote: String? = nil, at destination: SessionCreationDestination? = nil
    ) {
        if let remote, remotes.first(where: { $0.name == remote })?.isRelay != true {
            fail(L10n.tr("Remote browsing requires a connection to the machine using the same account. The browser connects over P2P."))
            return
        }
        omnibar.show(model: self, in: folder, on: remote, at: destination)
    }

    ///
    ///
    ///
    func newWebSession(
        url: String? = nil, in folder: String?, parent: String? = nil,
        profile: String?? = nil, on remote: String? = nil, at destination: SessionCreationDestination? = nil
    ) async {
        let destination = destination ?? creationDestination(in: folder)
        let target = url ?? settings.newTabURL
        if let remote, remotes.first(where: { $0.name == remote })?.isRelay != true {
            fail(L10n.tr("Remote browsing requires a connection to the machine using the same account. The browser connects over P2P."))
            return
        }
        let resolved: String?
        if let profile {
            resolved = profile
        } else if let parent, let origin = self.session(withID: parent) {
            resolved = origin.webProfile
        } else {
            resolved = workspaces[destination.workspace]?.resolvedWebProfile(of: destination.folder)
        }
        await create(
            .createWebSession(
                url: target ?? WebAddress.blank,
                title: target == nil ? "New Tab" : nil,
                parent: parent,
                profile: resolved,
                onHost: false
            ),
            in: folder,
            what: "Web", on: remote, at: destination
        )
    }

    ///
    func openFolder(in folder: String?, at destination: SessionCreationDestination? = nil) async {
        let destination = destination ?? creationDestination(in: folder)
        MainThreadStallMonitor.shared.noteContext(
            "action:openFolder container:\(folder ?? "root")"
        )
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = L10n.tr("Choose a folder to open as a file session")
        panel.directoryURL = workspaces[destination.workspace]?.resolvedCwd(of: destination.folder)
            .map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return }
        await openFile(at: url.path, in: folder, at: destination)
    }

    ///
    func openFile(at path: String, in folder: String?, at destination: SessionCreationDestination? = nil) async {
        let absolute = URL(fileURLWithPath: path).standardizedFileURL.path
        await create(
            .createFileSession(path: absolute, title: nil),
            in: folder,
            what: "Folder", at: destination
        )
    }

    ///
    func setHomePage(fromSession session: Session) {
        guard let url = session.url, url != WebAddress.blank else { return }
        settings.homePage = url
    }


    ///
    @discardableResult
    func setWebProfile(_ token: String?, for session: String, reportFailure:Bool = true) async -> Bool {
        let scope = feedbackScope(session: session)
        guard NativeProfileJarLifecycle.permits(token) else {
            if reportFailure {fail(L10n.tr("Cleanup of the previous browser profile is unconfirmed."),source:"web-profile:\(session)",scope:scope)}
            return false
        }
        do {
            try await changeWebProfile(token, for: session)
            if reportFailure { clearError(source: "web-profile:\(session)") }
            return true
        } catch {
            if reportFailure && !FeedbackText.isCancellation(error) {
                fail(L10n.tr("Could not switch browser profile: %@", String(describing: error)), source: "web-profile:\(session)", scope: scope)
            }
            return false
        }
    }

    /// Shared by UI and the formal browser API. Read back the broker authority
    /// before replacing the Model-owned host; transport errors are never success.
    func changeWebProfile(_ token: String?, for session: String) async throws {
        guard NativeProfileJarLifecycle.permits(token) else { throw CocoaError(.fileReadUnknown) }
        guard let route = route(session) else { throw CocoaError(.fileNoSuchFile) }
        guard case .ok = try await route.client.request(.setSessionWebProfile(session: route.id, profile: token)) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let readback = try await route.client.sessions(includeArchived: false)
        guard let updated = readback.first(where: { $0.id == route.id && !$0.archived }),
              case .web = updated.kind, updated.webProfile == token else { throw CocoaError(.fileReadUnknown) }
        apply(.sessionChanged(updated), from: self.session(withID: session)?.origin)
        if let current = self.session(withID: session) { syncWebPane(current) }
    }

    ///
    func bindWebProfile(_ token: String?, to folder: String) {
        layout.setWebProfile(token, for: folder)
    }

    ///
    func bindWebProfile(_ token: String?, toWorkspace id: String) {
        workspaces.setWebProfile(token, for: id)
    }

    ///
    @discardableResult
    func addWebProfile(name: String) -> WebProfile {
        let profile = settings.addWebProfile(name: name)
        WebCredentialVault.shared.putProfile(profile)
        return profile
    }

    func renameWebProfile(_ id: UUID, to name: String) {
        settings.renameWebProfile(id, to: name)
        if let renamed = settings.webProfiles.first(where: { $0.id == id }) {
            WebCredentialVault.shared.putProfile(renamed)
        }
    }

    ///
    func adoptSyncedProfiles() {
        let synced = WebCredentialVault.shared.syncedProfiles()
        guard !synced.isEmpty || !settings.webProfiles.isEmpty else { return }
        guard synced != settings.webProfiles else { return }
        settings.webProfiles = synced
    }

    ///
    ///
    @discardableResult
    func removeWebProfile(_ profile: WebProfile, reportFailure:Bool = true,removeCredentials:Bool=true,isCurrent:() -> Bool = {true}) async -> Bool {
        guard isCurrent() else {return false}
        let token = profile.token
        // A GUI's independent deletion must not replay an already held Main
        // operation. The service's exact original cleanup explicitly passes
        // removeCredentials=false and remains inside its own durable fence.
        guard !removeCredentials || NativeProfileJarLifecycle.permits(token) else {return false}
        for session in sessions where session.webProfile == token {
            guard isCurrent() else {return false}
            guard await setWebProfile(nil, for: session.id,reportFailure:reportFailure) else {return false}
        }
        guard isCurrent() else {return false}
        floatingBrowser.forgetProfile(token)
        workspaces.forgetWebProfile(token)
        if removeCredentials {settings.removeWebProfile(profile.id)}
        if removeCredentials {WebCredentialVault.shared.removeProfile(id: token)}
        let cleaned:Bool = await withCheckedContinuation { continuation in
            WebPane.forget(profile:token,forgetCredentials:removeCredentials) {error in continuation.resume(returning:error == nil)}
        }
        return cleaned
    }

    struct SessionCreationDestination {
        var parentSession: String? = nil
        weak var window: WindowState?
        let workspace: String
        let folder: String?
        let tags: Set<String>
    }

    func creationDestination(in folder: String?, window: WindowState? = nil) -> SessionCreationDestination {
        let window = window ?? activeWindow
        return SessionCreationDestination(
            window: window, workspace: workspaceID(of: window), folder: folder,
            tags: filter(in: window).tags
        )
    }

    private func create(
        _ request: BrokerRequest, in folder: String?, what: String, on remote: String? = nil,
        at destination: SessionCreationDestination? = nil, pendingTab: PendingSessionTab? = nil,
        onCreated: (@MainActor (Session) -> Void)? = nil
    ) async {
        let destination = destination ?? creationDestination(in: folder)
        let tab = pendingTab ?? beginSessionCreation(request, at: destination, what: what)
        guard let tool = request.agentToolToInstall else {
            await createReady(request, at: destination, what: what, on: remote, tab: tab, onCreated: onCreated)
            return
        }
        guard let window = destination.window else { closePendingTab(tab.id); return }
        let workspace = destination.workspace
        let directory: String
        if case let .createSession(_, cwd, _, _, _, _, _, _) = request { directory = cwd }
        else { directory = "" }
        let checking = sessionOperationFeedback.begin(in: destination.workspace)!
        defer { sessionOperationFeedback.finish(checking) }
        window.agentLaunch?.cancel()
        let launchID = UUID()
        let launch = AgentLaunch(id: launchID, toolID: tool, tools: agentTools(remote), directory: directory,
                                 onCancel: { [weak tab] in tab?.cancelled() }) { [weak self, weak window] in
            guard let self, let window else { return }
            guard self.workspaces.index(of: workspace) != nil else {
                self.fail("The original workspace was deleted; create a new session", scope: self.feedbackScope(in: window, workspace: workspace))
                tab.failed()
                if window.agentLaunch?.id == launchID { window.agentLaunch = nil }
                return
            }
            guard !tab.closed else { return }
            self.sessionOperationFeedback.finish(checking)
            await self.createReady(request, at: destination, what: what, on: remote, tab: tab, onCreated: onCreated)
            if window.agentLaunch?.id == launchID { window.agentLaunch = nil }
        }
        tab.cancelPreparation = { [weak launch] in launch?.cancel() }
        window.agentLaunch = launch
        await launch.checkAndContinue()
    }

    private let agentTools: @MainActor (String?) -> AgentTools

    private func createReady(
        _ request: BrokerRequest, at destination: SessionCreationDestination,
        what: String, on remote: String? = nil, tab: PendingSessionTab,
        onCreated: (@MainActor (Session) -> Void)? = nil
    ) async {
        let scope = feedbackScope(in: destination.window, workspace: destination.workspace)
        let errorSource = "create:\(what):\(remote ?? "local")"
        guard workspaces.index(of: destination.workspace) != nil else {
            fail("The original workspace was deleted; create a new session", source: errorSource, scope: scope)
            tab.failed()
            return
        }
        let target: BrokerClient? = remote.map { remoteClients[$0] } ?? client
        guard let target else {
            fail(L10n.tr("Disconnected from %@", remote ?? L10n.tr("This Mac")), source: errorSource, scope: scope,
                 title: L10n.tr("Could not create %@", what), guidance: L10n.tr("No creation request was sent. Connect to the origin machine and try again."))
            tab.failed()
            return
        }
        let pending = sessionOperationFeedback.begin(in: destination.workspace)!
        defer { sessionOperationFeedback.finish(pending) }
        do {
            if let index = creationSlots.firstIndex(where: { $0.tab.id == tab.id }) {
                creationSlots[index].requestSent = true
            }
            let accountScope=creationAccount
            var intent=SessionCreationIntent(requestID:tab.requestID,workspace:destination.workspace,folder:destination.folder)
            let supportsIntent=await target.cachedIdentify()?.features.contains("creation_intent") == true
            if supportsIntent {
                let scope=try await target.creationScope()
                intent.resource=scope
                try creationIntents.prepare(.init(intent:intent,account:accountScope,target:remote,tags:destination.tags))
            }
            let hinted=request.withCreationPlacement(.init(workspace:destination.workspace,folder:destination.folder))
            let placedRequest:BrokerRequest=supportsIntent ? .createOnce(hinted,intent):hinted
            guard case let .session(raw) = try await target.request(placedRequest) else {
                throw BrokerClient.ClientError.failed(L10n.tr("New session not received. Try again."))
            }
            guard accountScope==creationAccount else {tab.failed();sidebarChanges.send();return}
            let origin = remote.flatMap { name in remotes.first { $0.name == name }?.origin }
            let created = origin.map { raw.tagged(origin: $0) } ?? raw
            let metric: TelemetryFeature
            switch raw.kind {
            case .web: metric = .web
            case .file: metric = .files
            default: metric = raw.agentTool.flatMap(TelemetryFeature.init(rawValue:)) ?? .terminal
            }
            ProductTelemetry.shared.feature(metric)
            if remote != nil { ProductTelemetry.shared.feature(.remote) }
            // A response can beat the subscription broadcast. Show the returned session now;
            // preserve a newer broadcast if it has already arrived.
            if !sessions.contains(where: { $0.id == created.id }) { sessions.append(created) }
            // Placement is business completion; selection belongs to the user's
            // current local tab. A late response cannot steal a newer selection.
            let successor = creationSlots.firstIndex { $0.tab.id == tab.id }.flatMap {
                creationSuccessor(at: $0, layout: workspaces[destination.workspace]?.layout ?? SidebarLayout())
            }
            placeCreatedSession(created, at: destination, selectCreated: false, before: successor)
            if let index = creationSlots.firstIndex(where: { $0.tab.id == tab.id }) {
                creationSlots[index].sessionID = created.id
            }
            if !tab.composer.draft.isEmpty {
                let access = agentHistoryAccess(for: created)
                let identity = access.map { $0.replica.scope + "/" + $0.identity } ?? "local/\(created.id)"
                AgentComposerViewModel.preserveDraft(tab.composer.draft, for: identity)
                agentStreamModel(for: created)?.composer.draft = tab.composer.draft
            }
            let handoffWindow: WindowState? = if !tab.closed, let window = destination.window,
                workspaceID(of: window) == destination.workspace, window.selection == tab.id { window } else { nil }
            tab.cancelPreparation = nil
            pendingSessionTabs.removeValue(forKey: tab.id)
            finishCreationSlot(tab.id)
            if let window = handoffWindow {
                // Commit selection first. Agent stream panels only create a lightweight
                // model and open the broker socket, so start them immediately instead of
                // waiting another runloop turn; keep deferred preparation for heavy native
                // Terminal/Web views.
                select(DragPayload.session(created.id).text, in: window)
                if case .agentStream = created.kind {
                    preparePanel(for: created)
                    if !tab.composer.draft.isEmpty {
                        agentStreamModel(for: created)?.composer.draft = tab.composer.draft
                    }
                } else {
                    schedulePanelPreparation(created, in: window)
                }
                // Handoff replaces the local tab in place; only transfer a reveal
                // that has not run yet, never center the sidebar a second time.
                if scrollTarget == tab.id { scrollTarget = window.selection }
            }
            if supportsIntent, await flushWorkspaceWrites() {
                try creationIntents.complete(intent.requestID)
            }
            onCreated?(created)
            feedback.resolve(source: errorSource, scope: scope)
        } catch {
            if let index = creationSlots.firstIndex(where: { $0.tab.id == tab.id }) {
                creationSlots[index].requestSent = false
            }
            let memoryNotice = HostMemoryNotice.parse(
                String(describing: error),
                machineLabel: remote.map(remoteLabel)
            )
            tab.failed(message: memoryNotice?.pendingStatus)
            sidebarChanges.send()
            if tab.closed { finishCreationSlot(tab.id) }
            guard !tab.closed, !FeedbackText.isCancellation(error) else { return }
            if let memoryNotice {
                reportHostMemoryNotice(
                    memoryNotice,
                    remote: remote,
                    scope: scope,
                    diagnostics: L10n.tr("Could not start %@: %@", what, String(describing: error))
                )
            } else {
                fail(L10n.tr("Could not start %@: %@", what, String(describing: error)), source: errorSource, scope: scope,
                     title: L10n.tr("Could not finish creating %@", what), guidance: L10n.tr("Check the session list before retrying to avoid a duplicate."))
            }
        }
    }

    /// Query-only recovery: no stored launch specification is executable here.
    private func recoverCreations(on remote:String?, client:BrokerClient) async {
        do {
            let pending=try creationIntents.pending(account:creationAccount).filter {$0.target==remote}
            guard !pending.isEmpty, await client.identify()?.features.contains("creation_intent") == true else {return}
            for job in pending {
                guard case let .creation(receipt,raw)=try await client.request(.getCreation(job.intent.requestID)) else {continue}
                if let receipt,receipt.intent != job.intent {throw BrokerClient.ClientError.failed(L10n.tr("The creation request has a different source or target. The original recovery record is preserved."))}
                guard let raw else {
                    if receipt?.status=="failed" || receipt?.status=="ready" {
                        // Closed/failed results are final. An interrupted accepted result
                        // stays pending and must never launch a second process.
                        try creationIntents.complete(job.intent.requestID)
                    }
                    if receipt?.status=="accepted" || receipt==nil {
                        fail(L10n.tr("Session creation unconfirmed"),source:"creation:"+job.intent.requestID,
                            scope:feedbackScope(in:nil,workspace:job.intent.workspace),title:L10n.tr("Session creation pending recovery"),
                            guidance:L10n.tr("Connect to the origin machine and check the session list before retrying."))
                    }
                    continue
                }
                let created=remote.flatMap {name in remotes.first {$0.name==name}?.origin}.map {raw.tagged(origin:$0)} ?? raw
                guard let workspace=job.intent.workspace, workspaces[workspace] != nil else {
                    fail(L10n.tr("Session created. The original workspace is unavailable."),source:"creation:"+job.intent.requestID,
                        scope:feedbackScope(in:nil,workspace:job.intent.workspace),title:L10n.tr("Session placement pending recovery"),
                        guidance:L10n.tr("Recovery will continue after the workspace syncs. Avoid creating a duplicate."))
                    continue
                }
                let canonical=workspaceSyncIdentity.canonical(created.id)
                if canonical.map({WebCredentialVault.shared.hasExplicitWorkspacePlacement($0)}) != true {
                    let destination=SessionCreationDestination(window:nil,workspace:workspace,folder:job.intent.folder,
                        tags:job.tags)
                    placeCreatedSession(created,at:destination,selectCreated:false)
                }
                if await flushWorkspaceWrites() {
                    try creationIntents.complete(job.intent.requestID)
                    feedback.resolve(source:"creation:"+job.intent.requestID,scope:feedbackScope(in:nil,workspace:job.intent.workspace))
                }
            }
        } catch {
            fail(L10n.tr("Session creation unconfirmed: %@", String(describing: error)),source:"creation-recovery",scope:.init(),
                title:L10n.tr("Some creation results are pending recovery"),guidance:L10n.tr("Texo will check again when the origin machine connects. Avoid creating duplicates."))
        }
    }

    func placeCreatedSession(_ created: Session, at destination: SessionCreationDestination, selectCreated: Bool = true,
                             before: DragPayload? = nil) {
        let previousTargets = workspaceMoveTargets
        if let target = operationTarget(DragPayload.session(created.id)) { workspaceMoveTargets.insert(target) }
        defer { workspaceMoveTargets = previousTargets }
        if created.origin == nil { sourceSessionIDs?.insert(created.id) }
        let workspace = destination.workspace
        if creationPlacementOverrides.remove(created.id) != nil {return}
        if created.creation != nil,let canonical=workspaceSyncIdentity.canonical(created.id),
           WebCredentialVault.shared.hasExplicitWorkspacePlacement(canonical) {return}
        guard workspaces.index(of: workspace) != nil else {
            fail(L10n.tr("Session created. Its workspace was deleted. Choose another workspace."), scope: feedbackScope(in: destination.window, workspace: destination.workspace))
            return
        }
        let members=workspaces[workspace]?.members ?? []
        let leaves=sidebarSessions.filter {members.contains($0.id)}.map {(seconds:$0.createdAt,id:$0.id)}
        let ordered=leaves.sorted {($0.seconds,$0.id)<($1.seconds,$1.id)}.map(\.id)
        let current=workspaces[workspace]?.layout ?? SidebarLayout()
        let folder=destination.folder.flatMap {current.folder($0)?.id}
        let siblings=current.orderedChildren(in:folder,sessions:ordered.filter {$0 != created.id}).filter {
            folder != nil || ($0.kind == .session && current.isTemporary($0.id))
        }
        let index = before.flatMap { next in
            siblings.firstIndex { $0.id == next.id && $0.kind == next.kind }
        } ?? siblings.endIndex
        let command:[String:Any]=["op":"place_created","session":created.id,"workspace":workspace,
            "folder":folder as Any? ?? NSNull(),"tags":destination.tags.sorted(),"siblings":siblings.map(\.id),
            "after":index>0 ? siblings[index-1].id as Any:NSNull()]
        do {workspaces=try workspaces.applying(command:JSONSerialization.data(withJSONObject:command))}
        catch {fail(L10n.tr("Session created. Could not save its location: %@", String(describing: error)),scope:feedbackScope(in:destination.window,workspace:workspace));return}
        if let folder {workspaces.updateLayout(of:workspace){$0.reveal(folder)}}
        // The broadcast may already have claimed this exact workspace. Confirm creation even
        // when its membership value is unchanged, ahead of provisional claims on other Macs.
        publishWorkspaceLayout(placingSessions: [created.id])
        let window = self.window(showing: workspace)
            ?? (workspaceID(of: activeWindow) == workspace ? activeWindow : nil)
        if selectCreated, let window {
            select(DragPayload.session(created.id).text, in: window)
            schedulePanelPreparation(created, in: window)
            if window === activeWindow { scrollTarget = window.selection }
        }
    }

    enum SessionAction: Equatable {
        case close, archive, delete

        var buttonLabel: String {
            switch self {
            case .close: L10n.tr("End Session")
            case .archive: L10n.tr("Archive Session")
            case .delete: L10n.tr("Delete session")
            }
        }
    }

    enum ArchiveDocumentDestination: Hashable {
        case keep
        case move(String?)
    }

    /// Only close the tabs offered in the sheet, never tabs opened while it was up.
    struct ArchivePages: Equatable {
        var saved: [Session] = []
        var floating: [UUID: String] = [:]
        var agentTabs: [String: [String]] = [:]
        var temporaryCount: Int { floating.count + agentTabs.values.reduce(0) { $0 + $1.count } }
        var count: Int { saved.count + temporaryCount }
    }

    struct SessionConfirmation: Equatable {
        let session: Session
        let action: SessionAction
        var documents: [Session] = []
        var documentDestination: ArchiveDocumentDestination = .keep
        var childSessions: [Session] = []
        var archiveChildren: Bool = false
        var pages = ArchivePages()
        var releasePages = false

        /// Only include branches still attached when the user confirms. Never
        /// silently expand an earlier selection to include newly opened pages.
        func selectedPages(stillAttached descendants: @autoclosure () -> [Session]) -> ArchivePages {
            guard releasePages else { return ArchivePages() }
            let attached = Set(descendants().map(\.id) + [session.id])
            return ArchivePages(saved: pages.saved.filter { attached.contains($0.id) },
                                floating: pages.floating.filter { attached.contains($0.value) },
                                agentTabs: pages.agentTabs.filter { attached.contains($0.key) })
        }

        var releasePagesLabel: String {
            pages.count == 1 ? L10n.tr("Also release 1 web page") : L10n.tr("Also release %lld web pages", pages.count)
        }

        var releasePagesNote: String {
            if pages.temporaryCount > 0 {
                return L10n.tr("Includes child sessions. Saved pages go to the archive. Temporary tabs close and cannot be restored.")
            }
            return L10n.tr("Includes child sessions. You can restore saved pages from the archive.")
        }
        var childrenWithUncommittedCount: Int = 0
        var uncommitted: [FileChange] = []

        static func isWorking(_ state: SessionState) -> Bool {
            switch state {
            case .busy, .waiting, .scheduled: true
            case .idle, .exited: false
            }
        }

        var runningChildCount: Int {
            childSessions.count { Self.isWorking($0.state) }
        }

        var isDestructive: Bool {
            action != .archive
                || Self.isWorking(session.state)
                || !uncommitted.isEmpty
                || (releasePages && pages.temporaryCount > 0)
                || (archiveChildren && (runningChildCount > 0 || childrenWithUncommittedCount > 0))
        }

        var archiveChildrenCheckboxLabel: String {
            if childSessions.count == 1 {
                return L10n.tr("Also archive 1 child session")
            }
            return L10n.tr("Also archive %lld child sessions", childSessions.count)
        }

        var archiveChildrenNote: String {
            var notes: [String] = []
            if runningChildCount == 1 {
                notes.append(L10n.tr("1 child session is still running. Archiving will end its process."))
            } else if runningChildCount > 1 {
                notes.append(L10n.tr("%lld child sessions are still running. Archiving will end their processes.", runningChildCount))
            }
            if childrenWithUncommittedCount == 1 {
                notes.append(L10n.tr("1 child session has uncommitted changes."))
            } else if childrenWithUncommittedCount > 1 {
                notes.append(L10n.tr("%lld child sessions have uncommitted changes.", childrenWithUncommittedCount))
            }
            if notes.isEmpty {
                return L10n.tr("Leave unchecked to keep child sessions active in the sidebar.")
            }
            return notes.joined(separator: " ")
        }

        var uncommittedNote: String? {
            guard !uncommitted.isEmpty else { return nil }
            let names = uncommitted.prefix(3).map { ($0.path as NSString).lastPathComponent }
            let list = names.joined(separator: L10n.tr(", ")) + (uncommitted.count > 3 ? L10n.tr(" and others") : "")
            let consequence = switch action {
            case .archive: L10n.tr("Archiving keeps these files. The sidebar will stop showing their uncommitted changes.")
            case .delete: L10n.tr("Deleting keeps these files and removes the session and its change history.")
            case .close: L10n.tr("Closing keeps these files. The sidebar will stop showing their uncommitted changes.")
            }
            return L10n.tr("Uncommitted files: %lld (%@). %@", uncommitted.count, list, consequence)
        }

        var title: String {
            switch action {
            case .close: L10n.tr("End “%@”?", session.displayName)
            case .archive: L10n.tr("Archive “%@”?", session.displayName)
            case .delete: L10n.tr("Delete “%@”?", session.displayName)
            }
        }

        var message: String {
            [uncommittedNote, detail].compactMap { $0 }.joined(separator: "\n\n")
        }

        var detail: String {
            let program = session.program.isEmpty ? L10n.tr("The session") : session.program
            let doing = switch session.state {
            case let .busy(what): what.map { L10n.tr("Working on %@", SessionState.displayReason($0)) } ?? L10n.tr("Running")
            case .waiting: L10n.tr("Waiting for your reply")
            case .scheduled: L10n.tr("Waiting for Scheduled Wake")
            case .idle: L10n.tr("Still running")
            case .exited: L10n.tr("Already finished")
            }
            let subject = session.program.isEmpty ? L10n.tr("Session status: %@", doing) : "\(program) \(doing)"
            switch action {
            case .archive:
                return L10n.tr("%@. Archiving ends the process and hides the session from the sidebar. %@ keeps its record and any resumable conversation.", subject, Build.productName)
            case .delete:
                return L10n.tr("This permanently removes the record from %@ and ends any running process. Claude and Codex conversation files stay on disk.", Build.productName)
            case .close:
                switch session.state {
                case .busy, .waiting, .scheduled:
                    return L10n.tr("%@. Closing ends the process and interrupts work in progress.", subject)
                case .idle:
                    return L10n.tr("%@. Closing ends the process.", subject)
                case .exited:
                    return L10n.tr("This session has ended. Closing removes it from the sidebar.")
                }
            }
        }

        var confirmLabel: String {
            let hasUncommitted = !uncommitted.isEmpty
                || (action == .archive && archiveChildren && childrenWithUncommittedCount > 0)
            guard hasUncommitted else { return action.buttonLabel }
            return switch action {
            case .archive: L10n.tr("Archive anyway")
            case .delete: L10n.tr("Delete anyway")
            case .close: L10n.tr("End anyway")
            }
        }
    }

    func uncommittedChanges(for session: Session) -> [FileChange] {
        changes(for: session).filter { $0.isPending && $0.status != .unmanaged }
    }

    @Published var sessionConfirmation: SessionConfirmation?

    /// See [`SidebarLayout.removalImpact(of:)`].
    struct FolderConfirmation: Equatable {
        let id: String
        let name: String
        let folders: Int
        let contents: Int
        var isProject = false

        var title: String {
            isProject ? L10n.tr("Remove project “%@”?", name) : L10n.tr("Delete group “%@”?", name)
        }

        var message: String {
            var parts: [String] = []
            if isProject { parts.append(L10n.tr("The project will leave the sidebar. Its files stay on disk.")) }
            let child = isProject ? L10n.tr("subgroups") : L10n.tr("groups")
            if folders > 0 {
                parts.append(L10n.tr("Nested items to remove: %lld %@.", folders, child))
            }
            if contents > 0 {
                parts.append(L10n.tr("Session records kept: %lld. Archived sessions stay archived. Other sessions move to the top level.", contents))
            }
            parts.append(isProject ? L10n.tr("Removing the project and subgroup structure cannot be undone.") : L10n.tr("Removing the group structure cannot be undone."))
            return parts.joined(separator: "\n")
        }
    }

    @Published var folderConfirmation: FolderConfirmation?

    ///
    ///
    func requestClose(_ session: Session) {
        guard !session.isExternalReference else {fail(L10n.tr("Manage this session in the external app on its origin device"),scope:feedbackScope());return}
        guard !sessionOperationFeedback.isPending(session.id) else { return }
        let uncommitted = uncommittedChanges(for: session)
        if !uncommitted.isEmpty {
            sessionConfirmation = .init(session: session, action: .close, uncommitted: uncommitted)
            return
        }
        guard case .terminal = session.kind else {
            Task { await close(session: session.id) }
            return
        }
        switch session.state {
        case .busy, .waiting, .scheduled:
            sessionConfirmation = .init(session: session, action: .close)
        case .idle, .exited:
            Task { await close(session: session.id) }
        }
    }

    /// Use the same workspace and attached branches for both independent choices.
    private func archiveDescendants(of sessionID: String) -> [Session] {
        let owner = workspaces.owner(of: sessionID)
        let ownerLayout = owner.flatMap { workspaces[$0]?.layout } ?? SidebarLayout()
        let scopedSessions = sidebarSessions.filter { candidate in
            guard !candidate.archived, !candidate.isTUIViewHelper, !candidate.isExternalReference else { return false }
            guard let owner else { return true }
            let candidateOwner = workspaces.owner(of: candidate.id)
            return candidateOwner == nil || candidateOwner == owner
        }
        return SessionHierarchy.attachedDescendants(of: sessionID, in: scopedSessions, layout: ownerLayout)
    }

    func requestArchive(_ session: Session) {
        guard !session.isExternalReference else {fail(L10n.tr("Manage this session in the external app on its origin device"),scope:feedbackScope());return}
        guard session.isAgentSession, !session.archived, !sessionOperationFeedback.isPending(session.id) else { return }
        let documents = documentSessions(for: session.id)
        let descendants = archiveDescendants(of: session.id)
        let children = descendants.filter(\.isAgentSession)
        let owners = Set([session.id] + children.map(\.id))
        var pages = ArchivePages(saved: descendants.filter { $0.kind.tag == "web" })
        for tab in floatingBrowser.tabs {
            if let owner = tab.agentSessionID, owners.contains(owner) { pages.floating[tab.id] = owner }
        }
        for owner in owners {
            if let ids = paneCoordinator.agents[owner]?.browserTabIDs, !ids.isEmpty { pages.agentTabs[owner] = ids }
        }
        let pending = SessionConfirmation(
            session: session, action: .archive, documents: documents, childSessions: children, pages: pages,
            childrenWithUncommittedCount: children.count { !uncommittedChanges(for: $0).isEmpty },
            uncommitted: uncommittedChanges(for: session))
        if !pending.isDestructive, documents.isEmpty, children.isEmpty, pages.count == 0 {
            Task { await archiveOfferingUndo(session) }
        } else {
            sessionConfirmation = pending
        }
    }

    func requestDelete(_ session: Session) {
        guard !session.isExternalReference else {fail(L10n.tr("Manage this session in the external app on its origin device"),scope:feedbackScope());return}
        guard !sessionOperationFeedback.isPending(session.id) else { return }
        sessionConfirmation = .init(session: session, action: .delete, uncommitted: uncommittedChanges(for: session))
    }


    struct UndoNotice: Equatable, Identifiable {
        let id = UUID()
        let message: String
    }
    @Published private(set) var undoNotice: UndoNotice?
    private var undoAction: (@MainActor () -> Void)?
    private var undoExpiry: Task<Void, Never>?

    func offerUndo(_ message: String, seconds: Double = 6, action: @escaping @MainActor () -> Void) {
        undoExpiry?.cancel()
        let notice = UndoNotice(message: message)
        undoNotice = notice
        undoAction = action
        undoExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, self?.undoNotice?.id == notice.id else { return }
            self?.dismissUndo()
        }
    }

    func performUndo() {
        let action = undoAction
        dismissUndo()
        action?()
    }

    func dismissUndo() {
        undoExpiry?.cancel()
        undoExpiry = nil
        undoNotice = nil
        undoAction = nil
    }

    @discardableResult
    private func archiveOfferingUndo(_ session: Session, children: [Session] = [], pages: [Session] = []) async -> Bool {
        if children.isEmpty && pages.isEmpty {
            guard await setArchived(true, session: session.id) else { return false }
            let id = session.id
            offerUndo(L10n.tr("Archived “%@”", session.displayName)) { [weak self] in
                Task { await self?.restoreArchived(session: id) }
            }
            return true
        }
        let ordered = SessionHierarchy.archivableSubsessionsBottomUp(of: session.id, in: [session] + children)
        let orderedIDs = Set(ordered.map(\.id))
        let archiveOrder = ordered + children.filter { !orderedIDs.contains($0.id) }
        var archivedPages: [String] = []
        for page in pages.reversed() {
            guard let live = self.session(withID: page.id), !live.archived, live.createdAt == page.createdAt,
                  live.kind.tag == "web", live.parentSessionID == page.parentSessionID else { continue }
            if await setArchived(true, session: page.id) { archivedPages.append(page.id) }
        }
        var archivedChildIDs: Set<String> = []
        for child in archiveOrder {
            guard let live = self.session(withID: child.id), !live.archived else { continue }
            if await setArchived(true, session: child.id) {
                archivedChildIDs.insert(child.id)
            }
        }
        let parentArchived = await setArchived(true, session: session.id)
        let restoreOrder = (parentArchived ? [session.id] : [])
            + children.map(\.id).filter { archivedChildIDs.contains($0) }
            + archivedPages.reversed()
        if !restoreOrder.isEmpty {
            let message: String
            if !archivedPages.isEmpty {
                message = L10n.tr("Archived sessions: %lld · Web pages: %lld", restoreOrder.count - archivedPages.count, archivedPages.count)
            } else if parentArchived, !archivedChildIDs.isEmpty {
                message = archivedChildIDs.count == 1
                    ? L10n.tr("Archived “%@” and 1 child session", session.displayName)
                    : L10n.tr("Archived “%@” and %lld child sessions", session.displayName, archivedChildIDs.count)
            } else if parentArchived {
                message = L10n.tr("Archived “%@”", session.displayName)
            } else {
                message = archivedChildIDs.count == 1
                    ? L10n.tr("Archived 1 child session")
                    : L10n.tr("Archived %lld child sessions", archivedChildIDs.count)
            }
            offerUndo(message) { [weak self] in
                Task {
                    for id in restoreOrder {
                        await self?.restoreArchived(session: id)
                    }
                }
            }
        }
        return parentArchived
    }

    func confirmSessionAction() {
        guard let pending = sessionConfirmation else { return }
        sessionConfirmation = nil
        Task {
            switch pending.action {
            case .close: await close(session: pending.session.id)
            case .archive:
                let children = pending.archiveChildren ? pending.childSessions : []
                let pages = pending.selectedPages(stillAttached: archiveDescendants(of: pending.session.id))
                guard await archiveOfferingUndo(pending.session, children: children, pages: pages.saved) else { return }
                for (owner, ids) in pages.agentTabs {
                    paneCoordinator.agents[owner]?.closeBrowserTabs(ids)
                }
                for (id, owner) in pages.floating where floatingBrowser.tabs.first(where: { $0.id == id })?.agentSessionID == owner {
                    floatingBrowser.closeTab(id)
                }
                if !pending.releasePages, case let .move(folder) = pending.documentDestination {
                    for document in pending.documents {
                        move(.session(document.id), intoFolder: folder)
                    }
                }
            case .delete: await close(session: pending.session.id, deleting: true)
            }
        }
    }

    func close(session id: String, deleting: Bool = false) async { _ = await closeRecord(session:id,deleting:deleting) }
    func deleteArchiveRecord(_ id: String, isCurrent: @escaping @MainActor () -> Bool = {true}) async -> Bool { await closeRecord(session:id,deleting:true,isCurrent:isCurrent) }
    private func closeRecord(session id: String, deleting: Bool, isCurrent: @escaping @MainActor () -> Bool = {true}) async -> Bool {
        guard isCurrent(), let session = self.session(withID: id) else { return false }
        let action = deleting ? "Delete" : L10n.tr("End")
        guard let pending = sessionOperationFeedback.begin(in: workspaces.owner(of: id) ?? workspaces.currentID,
            sessionID: id, hidesSession: true) else { return false }
        defer { sessionOperationFeedback.finish(pending) }
        let errorSource = "session-operation:\(id)"
        let scope = feedbackScope(session: id)
        guard let route = route(id) else {
            fail(L10n.tr("%@ failed. Reconnect the origin machine and try again.", action), source: errorSource, scope: scope,
                 title: L10n.tr("%@ failed for “%@”", action, session.displayName), guidance: L10n.tr("The request was not sent. Your tab is preserved. Reconnect before trying again."),
                 recoveryTitle: L10n.tr("Try again…"), recovery: sessionCloseRecovery(id, deleting: deleting))
            return false
        }
        do {
            guard case .ok = try await route.client.request(.closeSession(session: route.id)) else {
                throw BrokerClient.ClientError.failed(L10n.tr("Session action not acknowledged. Check before retrying."))
            }
            guard isCurrent() else {return false}
            // The acknowledged deletion is sufficient evidence; do not wait for a second
            // network round trip through the subscription. A later broadcast is idempotent.
            if sessions.contains(where: { $0.id == id }) { apply(.sessionRemoved(route.id), from: session.origin) }
            feedback.resolve(source: errorSource)
            return true
        } catch {
            guard isCurrent() else {return false}
            guard !FeedbackText.isCancellation(error) else { return false }
            // A removal broadcast can legitimately precede a disconnected response socket.
            if sessions.contains(where: { $0.id == id }) {
                fail(L10n.tr("%@ failed: %@", action, String(describing: error)), source: errorSource, scope: scope,
                    title: L10n.tr("%@ unconfirmed", action), guidance: L10n.tr("“%@” is back in its original location. Check the origin machine before retrying.", session.displayName),
                    recoveryTitle: L10n.tr("Try again…"), recovery: sessionCloseRecovery(id, deleting: deleting))
            } else { feedback.resolve(source: errorSource) }
            return false
        }
    }

    private func sessionCloseRecovery(_ id: String, deleting: Bool) -> @MainActor () -> Void {
        { [weak self] in
            guard let self, let current = self.session(withID: id) else { return }
            if deleting { self.requestDelete(current) } else { self.requestClose(current) }
        }
    }

    func restoreArchived(session id: String) async {
        _ = await setArchived(false, session: id)
    }

    func setArchived(_ archived: Bool, session id: String, isCurrent: @escaping @MainActor () -> Bool = {true}) async -> Bool {
        guard isCurrent(), let session = self.session(withID: id) else { return false }
        let action = archived ? L10n.tr("Archive") : L10n.tr("Restore from archive")
        guard let pending = sessionOperationFeedback.begin(
            in: workspaces.owner(of: id) ?? workspaces.currentID,
            sessionID: id,
            hidesSession: session.archived != archived
        ) else { return false }
        defer { sessionOperationFeedback.finish(pending) }
        let errorSource = "session-operation:\(id)"
        let scope = archiveLocationScope(id)
        if let entry = remoteArchives.entries[id], entry.pending, entry.session.archived != archived {
            do { try queueRemoteArchive(archived, session: session) }
            catch {
                fail(L10n.tr("Could not save %@: %@", action, String(describing: error)), source: errorSource, scope: scope,
                    title: L10n.tr("Offline action not updated"), guidance: L10n.tr("The previously saved action is preserved. Try again."))
                return false
            }
        }
        guard let route = route(id), session.origin == nil || !isRemoteOffline(session) else {
            if session.origin != nil, session.isAgentSession {
                do {
                    try queueRemoteArchive(archived, session: session)
                    feedback.resolve(source: errorSource)
                    return true
                } catch {
                    fail(L10n.tr("Could not save %@: %@", action, String(describing: error)), source: errorSource, scope: scope,
                        title: L10n.tr("%@ failed for “%@”", action, session.displayName), guidance: L10n.tr("Could not save the action locally. The original state is preserved. Try again."))
                    return false
                }
            }
            fail(L10n.tr("%@ failed. Reconnect the origin machine and try again.", action), source: errorSource, scope: scope,
                 title: L10n.tr("%@ failed for “%@”", action, session.displayName),
                 guidance: archived
                     ? L10n.tr("“%@” is back in its original location. Reconnect and try again.", session.displayName)
                     : L10n.tr("“%@” is still in the archive. Reconnect and try again.", session.displayName),
                 recoveryTitle: "Retry",
                 recovery: sessionArchiveRecovery(id, archived: archived))
            return false
        }
        let queued = remoteArchives.entries[id].flatMap { $0.pending ? $0 : nil }
        var acknowledged = false
        do {
            guard case .ok = try await route.client.request(.setSessionArchived(session: route.id, archived: archived)) else {
                throw BrokerClient.ClientError.failed(L10n.tr("Session action not acknowledged. Check before retrying."))
            }
            guard isCurrent() else {return false}
            guard self.session(withID: id) != nil else { return false }
            if let queued, remoteArchives.entries[id]?.token != queued.token { return false }
            acknowledged = true
            applyArchiveFlag(archived, session: id)
            if session.origin != nil {
                if let queued { try remoteArchives.acknowledge(id, token: queued.token) }
                else { try remoteArchives.set(archived, session: session, pending: false) }
            }
            if let origin = session.origin, let current = self.session(withID: id) {
                recordRemoteEvent(.sessionChanged(current), from: origin)
                persistRemoteDirectory()
            }
            recordObservedArchive(archived,session:id)
            feedback.resolve(source: errorSource)
            return true
        } catch {
            guard isCurrent() else {return false}
            if acknowledged {
                fail(L10n.tr("%@ confirmed. Could not save the local record: %@", action, String(describing: error)), source: errorSource, scope: scope,
                    title: L10n.tr("Origin confirmed. Local recovery record not saved."), guidance: L10n.tr("Retry saving to keep the recovery record available after restart."),
                    recoveryTitle: "Retry Save", recovery: { [weak self] in
                        Task { await self?.setArchived(archived, session: id) }
                    })
                return true
            }
            let connectionLost: Bool
            if case BrokerClient.ClientError.brokerUnavailable = error { connectionLost = true }
            else { connectionLost = error is UnixSocket.SocketError }
            if connectionLost, session.origin != nil, session.isAgentSession, self.session(withID: id) != nil {
                do {
                    try queueRemoteArchive(archived, session: session)
                    feedback.resolve(source: errorSource)
                    return true
                } catch {
                    fail(L10n.tr("Could not save %@: %@", action, String(describing: error)), source: errorSource, scope: scope,
                        title: L10n.tr("Offline action not saved"), guidance: L10n.tr("The original state is preserved. Try again."))
                    return false
                }
            }
            if queued != nil {
                guard !FeedbackText.isCancellation(error) else { return false }
                fail(L10n.tr("%@ has not synced: %@", action, String(describing: error)), source: errorSource, scope: scope,
                    title: L10n.tr("Saved locally. Waiting for origin confirmation."), guidance: L10n.tr("The record is preserved. Sync will continue after reconnection."),
                    recoveryTitle: L10n.tr("Retry sync"), recovery: { [weak self] in
                        Task { await self?.setArchived(archived, session: id) }
                    })
                return true
            }
            if let current = self.session(withID: id), current.archived != archived {
                guard !FeedbackText.isCancellation(error) else { return false }
                fail(L10n.tr("%@ failed: %@", action, String(describing: error)), source: errorSource, scope: scope,
                    title: L10n.tr("%@ unconfirmed", action),
                    guidance: archived
                        ? L10n.tr("“%@” is back in its original location. Check its status before retrying.", session.displayName)
                        : L10n.tr("“%@” is still in the archive. Check its status before retrying.", session.displayName),
                    recoveryTitle: "Retry",
                    recovery: sessionArchiveRecovery(id, archived: archived))
            }
            return false
        }
    }

    private func sessionArchiveRecovery(_ id: String, archived: Bool) -> @MainActor () -> Void {
        { [weak self] in
            guard let self, let current = self.session(withID: id), current.archived != archived else { return }
            if archived {
                self.requestArchive(current)
            } else {
                Task { await self.restoreArchived(session: id) }
            }
        }
    }

    private func queueRemoteArchive(_ archived: Bool, session: Session) throws {
        guard session.origin != nil else { return }
        try remoteArchives.set(archived, session: session, pending: true)
        applyArchiveFlag(archived, session: session.id)
        recordObservedArchive(archived, session: session.id)
    }

    private func applyArchiveFlag(_ archived: Bool, session id: String) {
        if var updated = session(withID: id), updated.archived != archived {
            updated.archived = archived
            storeSession(updated)
        }
        if archived {
            expandedSessions.remove(id)
            if openedChange?.session == id { openedChange = nil }
            if openedSubagent?.session == id { openedSubagent = nil }
            if selection == DragPayload.session(id).text { selection = nil }
            if layout.rightPane == id { closeRightColumn() }
        }
    }


    func newFolder(under parent: String?) {
        guard parent.map({layout.folder($0) != nil}) ?? true else {
            fail(L10n.tr("The destination group no longer exists"),source:"create-folder",scope:feedbackScope(),
                 title:"Couldn't create group",guidance:L10n.tr("Choose a creation location again."))
            return
        }
        MainThreadStallMonitor.shared.noteContext(
            "action:newFolder parent:\(parent ?? "root")"
        )
        let id = layout.addFolder(name: L10n.tr("New group"), parent: parent)
        layout.move(
            id, kind: .folder, to: parent, index: .max,
            among: layout.orderedChildren(in: parent, sessions: manualSessionOrder)
        )
        if let parent { layout.reveal(parent) }
        recordAppendedGroup(id, under: parent, in: workspaces.currentID)
        selection = DragPayload.folder(id).text
        renaming = id
        scrollTarget = selection
        MainThreadStallMonitor.shared.noteContext("folder:\(id) action:newFolder")
    }

    @discardableResult
    func newFolder(from directory: URL, at destination: SessionCreationDestination) -> String? {
        let scope = feedbackScope(in: destination.window, workspace: destination.workspace)
        guard let workspace = workspaces[destination.workspace],
              destination.folder.map({ workspace.layout.folder($0) != nil }) ?? true else {
            fail(L10n.tr("The original location no longer exists"), source: "create-folder-directory", scope: scope,
                 title: "Couldn't create group", guidance: L10n.tr("Choose a creation location again."))
            return nil
        }
        var isDirectory: ObjCBool = false
        guard directory.isFileURL,
              FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            fail(L10n.tr("The selected folder no longer exists"), source: "create-folder-directory", scope: scope,
                 title: "Couldn't create group", guidance: L10n.tr("Select a folder again."))
            return nil
        }
        let id = UUID().uuidString
        let leaves = sessions.filter { workspace.members.contains($0.id) }.map { (seconds: $0.createdAt, id: $0.id) }
        let ordered = leaves.sorted { ($0.seconds, $0.id) < ($1.seconds, $1.id) }.map(\.id)
        workspaces.updateLayout(of: destination.workspace) { layout in
            layout.addFolder(name: directory.lastPathComponent, parent: destination.folder, id: id, cwd: directory.path)
            layout.move(id, kind: .folder, to: destination.folder, index: .max,
                        among: layout.orderedChildren(in: destination.folder, sessions: ordered))
            if let parent = destination.folder { layout.reveal(parent) }
        }
        recordAppendedGroup(id, under: destination.folder, in: destination.workspace)
        if let window = destination.window, window === activeWindow, workspaceID(of: window) == destination.workspace {
            scrollTarget = DragPayload.folder(id).text
        }
        feedback.resolve(source: "create-folder-directory")
        return id
    }

    //

    func projectFolder(boundTo path: String, in workspace: String) -> String? {
        let target = Files.normalize(path)
        return workspaces[workspace]?.layout.folders.first { $0.cwd.map(Files.normalize) == target }?.id
    }

    func projectFolder(boundTo path: String, on remote: String, in workspace: String) -> String? {
        workspaces[workspace]?.layout.folders.first { $0.remoteCwds?[remote] == path }?.id
    }

    func hasProjects(in workspace: String) -> Bool {
        workspaces[workspace]?.layout.folders.contains(where: \.isProject) ?? false
    }

    ///
    func projectDestinationFolder(in window: WindowState? = nil) -> String? {
        let window = window ?? activeWindow
        guard let focused = focusedFolder(in: window),
              projectFolder(containing: focused, in: workspaceID(of: window)) != nil else { return nil }
        return focused
    }

    /// See `projectDestinationFolder`.
    func openProject(at destination: SessionCreationDestination? = nil) {
        let destination = destination ?? creationDestination(in: nil)
        let epoch = sync.resolvedHistory.epoch
        afterMenusClose { [weak self] in
            guard let self, self.sync.resolvedHistory.epoch == epoch else { return }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Open Project"
            panel.message = L10n.tr("Choose a project folder. Existing projects open directly. New projects use the folder name and start sessions and terminals there.")
            panel.directoryURL = self.workspaces[destination.workspace]?.resolvedCwd(of: nil)
                .map(URL.init(fileURLWithPath:)) ?? FileManager.default.homeDirectoryForCurrentUser
            guard panel.runModal() == .OK, let directory = panel.url,
                  self.sync.resolvedHistory.epoch == epoch else { return }
            self.openProject(directory: directory, at: destination)
        }
    }

    @discardableResult
    func openProject(directory: URL, at destination: SessionCreationDestination? = nil) -> String? {
        let destination = destination ?? creationDestination(in: nil)
        let path = directory.standardizedFileURL.path
        let id: String
        if let existing = projectFolder(boundTo: path, in: destination.workspace) {
            workspaces.updateLayout(of: destination.workspace) { $0.reveal(existing) }
            id = existing
        } else {
            guard let made = newFolder(from: directory.standardizedFileURL, at: destination) else { return nil }
            id = made
        }
        if let window = destination.window, workspaceID(of: window) == destination.workspace {
            select(DragPayload.folder(id).text, in: window)
            if window === activeWindow { scrollTarget = DragPayload.folder(id).text }
        }
        return id
    }

    func openRemoteProject(on remote: String, at destination: SessionCreationDestination? = nil) {
        let destination = destination ?? creationDestination(in: nil)
        let owner = BindingOwner.workspace(destination.workspace)
        afterRemoteCwdPick = (owner: owner, remote: remote, consumesPick: true, run: { [weak self] path in
            self?.openRemoteProject(path: path, on: remote, at: destination)
        })
        chooseRemoteCwd(for: owner, on: remote, purpose: .newProject)
    }

    @discardableResult
    func openRemoteProject(path: String, on remote: String, at destination: SessionCreationDestination? = nil) -> String? {
        let destination = destination ?? creationDestination(in: nil)
        guard let workspace = workspaces[destination.workspace] else { return nil }
        let id: String
        if let existing = projectFolder(boundTo: path, on: remote, in: destination.workspace) {
            workspaces.updateLayout(of: destination.workspace) { $0.reveal(existing) }
            id = existing
        } else {
            id = UUID().uuidString
            let leaf = (path as NSString).lastPathComponent
            let name = leaf.isEmpty || leaf == "/" ? remoteLabel(remote) : leaf
            let leaves = sessions.filter { workspace.members.contains($0.id) }.map { (seconds: $0.createdAt, id: $0.id) }
            let ordered = leaves.sorted { ($0.seconds, $0.id) < ($1.seconds, $1.id) }.map(\.id)
            workspaces.updateLayout(of: destination.workspace) { layout in
                layout.addFolder(name: name, parent: nil, id: id)
                layout.setCwd(path, for: id, on: remote)
                layout.move(id, kind: .folder, to: nil, index: .max,
                            among: layout.orderedChildren(in: nil, sessions: ordered))
            }
        }
        if let window = destination.window, workspaceID(of: window) == destination.workspace {
            select(DragPayload.folder(id).text, in: window)
            if window === activeWindow { scrollTarget = DragPayload.folder(id).text }
        }
        return id
    }

    func openProjects(dropped urls: [URL]) -> Bool {
        let directories = urls.filter { url in
            var isDirectory: ObjCBool = false
            return url.isFileURL && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        guard !directories.isEmpty else { return false }
        for directory in directories { openProject(directory: directory) }
        return true
    }

    func rename(folder id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { layout.rename(id, to: trimmed) }
        renaming = nil
    }

    ///
    func chooseCwd(for folder: String) { chooseCwd(for: .folder(folder)) }

    func chooseCwd(for owner: BindingOwner) {
        MainThreadStallMonitor.shared.noteContext("action:chooseCwd owner:\(owner.id)")
        afterMenusClose { [weak self] in self?.presentCwdPanel(for: owner) }
    }

    func name(of owner: BindingOwner) -> String {
        switch owner {
        case let .folder(id): layout.folder(id)?.name ?? ""
        case let .workspace(id): workspaces[id]?.name ?? ""
        }
    }

    func boundCwd(of owner: BindingOwner, on remote: String? = nil) -> String? {
        switch owner {
        case let .folder(id):
            remote.map { layout.folder(id)?.remoteCwds?[$0] } ?? layout.folder(id)?.cwd
        case let .workspace(id):
            workspaces[id]?.defaultCwd(on: remote)
        }
    }

    func setCwd(_ path: String?, for owner: BindingOwner, on remote: String? = nil) {
        switch owner {
        case let .folder(id): layout.setCwd(path, for: id, on: remote)
        case let .workspace(id): workspaces.setCwd(path, for: id, on: remote)
        }
    }

    ///
    ///
    func afterMenusClose(_ work: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated(work) }
    }

    private func presentCwdPanel(for owner: BindingOwner) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.tr("Use as project directory")
        panel.message = message(forCwdOf: owner)
        if let current = boundCwd(of: owner) {
            panel.directoryURL = URL(fileURLWithPath: current)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setCwd(url.path, for: owner)
    }

    func clearCwd(for folder: String) { clearCwd(for: .folder(folder)) }
    func clearCwd(for owner: BindingOwner) { setCwd(nil, for: owner) }

    ///
    func message(forCwdOf owner: BindingOwner) -> String {
        switch owner {
        case .folder:
            L10n.tr("New sessions in “%@” start in this directory", name(of: owner))
        case .workspace:
            L10n.tr("New sessions in “%@” use this directory by default. ", name(of: owner))
                + L10n.tr("Groups with their own directory keep that setting.")
        }
    }

    @Published var remoteCwdPick: RemoteCwdPick? {
        didSet { if remoteCwdPick == nil { afterRemoteCwdPick = nil } }
    }

    struct RemoteCwdPick: Identifiable {
        let owner: BindingOwner
        let ownerName: String
        let remote: String
        let current: String
        let client: BrokerClient
        var purpose: Purpose = .bind

        enum Purpose: Equatable {
            case bind
            case beforeCreate
            case newProject
        }

        var id: String { "\(remote)/\(owner.id)" }
    }

    ///
    ///
    func chooseRemoteCwd(for folder: String, on remote: String) {
        chooseRemoteCwd(for: .folder(folder), on: remote)
    }

    func chooseRemoteCwd(for owner: BindingOwner, on remote: String, purpose: RemoteCwdPick.Purpose = .bind) {
        afterMenusClose { [weak self] in
            guard let self else { return }
            guard let client = self.remoteClients[remote] else {
                self.fail(L10n.tr("%@ is disconnected. Reconnect to list its folders.", remote))
                return
            }
            self.remoteCwdPick = RemoteCwdPick(
                owner: owner,
                ownerName: self.name(of: owner),
                remote: remote,
                current: self.boundCwd(of: owner, on: remote) ?? "",
                client: client,
                purpose: purpose
            )
        }
    }

    func setRemoteCwd(_ path: String?, for owner: BindingOwner, on remote: String) {
        if let pending = afterRemoteCwdPick, pending.owner == owner, pending.remote == remote {
            afterRemoteCwdPick = nil
            if pending.consumesPick {
                if let path { pending.run(path) }
                return
            }
            setCwd(path, for: owner, on: remote)
            if let path { pending.run(path) }
            return
        }
        setCwd(path, for: owner, on: remote)
    }

    private var afterRemoteCwdPick: (owner: BindingOwner, remote: String, consumesPick: Bool,
                                     run: @MainActor (String) -> Void)?

    func projectFolder(containing folder: String?, in workspace: String) -> String? {
        guard let layout = workspaces[workspace]?.layout else { return nil }
        var current = folder
        for _ in 0 ... layout.folders.count {
            guard let id = current, let node = layout.folder(id) else { return nil }
            if node.isProject { return id }
            current = node.parent
        }
        return nil
    }

    ///
    /// (2026-09-02).
    ///
    func requestRemoveFolder(_ id: String) {
        let impact = layout.removalImpact(of: id)
        guard impact.folders > 0 || impact.contents > 0 else {
            if let folder = layout.folder(id), folder.isProject {
                let index = layout.orderedChildren(in: folder.parent, sessions: manualSessionOrder)
                    .firstIndex { $0.id == id } ?? 0
                removeFolder(id)
                offerUndo(L10n.tr("Removed project “%@”. Its files remain on disk.", folder.name)) { [weak self] in
                    self?.restoreFolder(folder, at: index)
                }
            } else {
                removeFolder(id)
            }
            return
        }
        folderConfirmation = .init(
            id: id, name: layout.folder(id)?.name ?? "",
            folders: impact.folders, contents: impact.contents,
            isProject: layout.folder(id)?.isProject ?? false
        )
    }

    func restoreFolder(_ folder: SidebarLayout.Folder, at index: Int) {
        guard layout.folder(folder.id) == nil,
              folder.parent.map({ layout.folder($0) != nil }) ?? true else { return }
        let order = manualSessionOrder
        updateLayout { layout in
            layout.addFolder(name: folder.name, parent: folder.parent, id: folder.id, cwd: folder.cwd)
            for (remote, path) in folder.remoteCwds ?? [:] { layout.setCwd(path, for: folder.id, on: remote) }
            layout.move(folder.id, kind: .folder, to: folder.parent, index: index,
                        among: layout.orderedChildren(in: folder.parent, sessions: order))
        }
    }

    func confirmRemoveFolder() {
        guard let pending = folderConfirmation else { return }
        folderConfirmation = nil
        removeFolder(pending.id)
    }

    private var intentionallyRemovedFolders: Set<String> = []
    func removeFolder(_ id: String) {
        let original = layout(in: activeWindow)
        intentionallyRemovedFolders = Set(original.folders.filter { original.isWithin($0.id, id) }.map(\.id))
        defer { intentionallyRemovedFolders = [] }
        updateLayout { layout in
            let displaced = layout.removeFolder(id)
            for id in displaced where id.hasPrefix("external:") {
                layout.arrange(external: id, atRoot: true)
            }
        }
    }

    func toggleCollapsed(_ id: String, in window: WindowState? = nil) {
        updateLayout(in: window) { $0.toggleCollapsed(id) }
    }

    ///
    ///
    func drop(_ payload: DragPayload, onto target: TreeNode?, slot: DropSlot) {
        if case let .session(draggedID) = payload, case let .session(hit) = target {
            if hit.id == draggedID || SessionHierarchy.attachedDescendants(
                of: draggedID, in: currentSessions, layout: layout
            ).contains(where: { $0.id == hit.id }) {
                return
            }
        }
        let ordered = manualSessionOrder
        let temporary: Bool
        if case let .session(session) = target { temporary = layout.isTemporary(session.id) }
        else { temporary = false }
        let entersTemporary: Bool
        if case .session = payload { entersTemporary = temporary }
        else { entersTemporary = false }
        apply(layout.plan(drop: payload, onto: target, slot: slot, sessions: ordered), payload, ordered,
              temporary: entersTemporary)
    }

    func setTemporary(_ temporary: Bool, session id: String) {
        let payload = DragPayload.session(id)
        let ordered = manualSessionOrder
        let plan = layout.plan(move: payload, into: nil, sessions: ordered)
        if apply(plan, payload, ordered, temporary: temporary) {
            scrollTarget = payload.text
        }
    }

    ///
    ///
    func move(_ payload: DragPayload, intoFolder folder: String?) {
        let alreadyThere = layout.container(of: payload) == folder
            && !layout.isTemporary(payload.id)
        guard !alreadyThere else { return }
        let ordered = manualSessionOrder
        let plan = layout.plan(move: payload, into: folder, sessions: ordered)
        let landed = apply(plan, payload, ordered)
        if landed, let folder { layout.reveal(folder) }
    }

    ///
    private var manualSessionOrder: [String] {
        let leaves = currentSessions.map { (seconds: $0.createdAt, id: $0.id) }
        return leaves.sorted { ($0.seconds, $0.id) < ($1.seconds, $1.id) }.map(\.id)
    }

    @discardableResult
    private func apply(_ plan: DropPlan, _ payload: DragPayload, _ ordered: [String], temporary: Bool = false) -> Bool {
        let previousTargets = workspaceMoveTargets
        defer { workspaceMoveTargets = previousTargets }
        if case .folder = payload, payload.id == plan.container { return false }
        let descendants: [String]
        if case let .session(id) = payload {
            descendants = SessionHierarchy.attachedDescendants(
                of: id, in: currentSessions, layout: layout
            ).map(\.id)
        } else {
            descendants = []
        }
        var next = layout
        let moved = next.moveWithDescendants(
            payload.id, kind: payload.kind, to: plan.container, index: plan.index,
            sessions: ordered, attachedDescendants: descendants, temporary: temporary
        )
        guard !moved.isEmpty else {
            if payload.kind == .folder { fail(L10n.tr("A group cannot be moved into itself")) }
            return false
        }
        if case .session = payload {
            for id in moved {
                if let target = operationTarget(.session(id)) { workspaceMoveTargets.insert(target) }
                creationPlacementOverrides.insert(id)
            }
        } else if let target = operationTarget(payload) {
            workspaceMoveTargets.insert(target)
        }
        if case .external = payload {
            next.arrange(external: payload.id, atRoot: plan.container == nil)
        }
        layout = next
        return true
    }



    ///
    @Published private(set) var expandedSessions: Set<String> = []
    @Published private(set) var documentExpansion: [String: Bool] = [:]

    struct ChangeSession: Equatable {
        let id: String
        let title: String
        let directory: String?
        let origin: RemoteOrigin?
        let createdAt: UInt64
        let touched: [String]
        let isAgentSession: Bool

        init(_ session: Session) {
            id = session.id
            title = session.displayName
            directory = session.directory
            origin = session.origin
            createdAt = session.createdAt
            touched = session.touched
            isAgentSession = session.isAgentSession
        }
    }

    /// These are also the complete inputs to the computation, so unrelated
    /// title/state updates cannot evict an otherwise valid answer.
    private struct ChangeQuery: Equatable {
        let directory: String?
        let origin: String?
        let since: UInt64
        let touched: [String]
        let isAgentSession: Bool

        init(_ session: ChangeSession) {
            directory = session.directory
            origin = session.origin?.name
            since = session.createdAt / 1000
            touched = session.touched
            isAgentSession = session.isAgentSession
        }
    }

    // Path parsing is derived from file-related inputs, not title/activity.
    // Pruned to the live refresh inventory; repository/status answers are not cached here.
    private var changeSourcesCache: [String: (query: ChangeQuery, sources: GitChangeSources)] = [:]
    private(set) var changeSourceBuildCount = 0
    var changeSourceCacheCount: Int { changeSourcesCache.count }

    private func changeSources(for session: ChangeSession) -> GitChangeSources {
        let query = ChangeQuery(session)
        if let cached = changeSourcesCache[session.id], cached.query == query { return cached.sources }
        let sources = GitChangeSources(directory: query.directory, touched: query.touched)
        changeSourcesCache[session.id] = (query, sources)
        changeSourceBuildCount &+= 1
        return sources
    }

    private func changeSession(_ id: String) -> ChangeSession? {
        self.session(withID: id).map(ChangeSession.init)
    }

    func changeTitle(_ id: String) -> String { changeSession(id)?.title ?? "Changes" }

    @Published private(set) var openedChange: OpenedChange?

    @Published private(set) var openedSubagent: OpenedSubagent?

    @Published private(set) var subagentsBySession: [String: [AgentBackgroundTask]] = [:]

    struct OpenedSubagent: Equatable, Sendable {
        let session: String
        let taskID: String
    }

    ///
    struct OpenedChange: Equatable, Sendable {
        let session: String
        let directory: String
        let path: String
    }

    @Published private var diffModels: [MachinePath: DiffModel] = [:]
    private var changeTicker: Task<Void, Never>?
    private var changeRefreshTask: Task<Void, Never>?
    private var changeRefreshID: UUID?
    private var changeRefreshAll = false
    private var changeDirtyRepos: Set<MachinePath> = []
    private var changeWatchOrigins: Set<String> = []
    private var changeRefreshGeneration = 0
    private var changeRefreshRequested:UInt64 = 0
    private var changeRefreshCompleted:UInt64 = 0
    private var reconcileCommitHistory = false
    /// Query input metadata only; visible history remains committedByRepo.
    private var committedRevisions: [CommitWindow: String] = [:]

    func diff(forCwd cwd: String, on origin: String?) -> DiffModel? {
        diffModels[MachinePath(origin: origin, path: cwd)]
    }

    func prepareDiff(forCwd cwd: String, on origin: String?) {
        let key = MachinePath(origin: origin, path: cwd)
        guard diffModels[key] == nil else { return }
        diffModels[key] = DiffModel(cwd: cwd, client: brokerClient(forOrigin: origin))
    }

    /// Native repository events drive updates. The minute reconciliation covers
    /// old remote cores, network filesystems and dropped notifications.
    private func startCountingChanges() {
        changeTicker?.cancel()
        changeRefreshGeneration += 1
        committedRevisions.removeAll()
        requestChangeRefresh()
        changeTicker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                // Retry negative discoveries (git init) without spawning one
                // rev-parse per previously known source directory every minute.
                self?.repoRootOfDir = self?.repoRootOfDir.filter { !$0.value.isEmpty } ?? [:]
                self?.requestChangeRefresh(reconcileHistory: true)
            }
        }
    }

    private func requestChangeRefresh(for session: Session) {
        let origin = session.origin?.name
        var dirs = Set(session.touched.map { ($0 as NSString).deletingLastPathComponent })
        if let directory = session.directory { dirs.insert(directory) }
        var dirty: Set<MachinePath> = []
        for directory in dirs {
            guard let repo = repoRootOfDir[MachinePath(origin: origin, path: directory)] else {
                requestChangeRefresh(); return
            }
            if !repo.isEmpty { dirty.insert(MachinePath(origin: origin, path: repo)) }
        }
        if session.archived { requestChangeRefresh() }
        else { requestChangeRefresh(dirty) }
    }

    /// One worker serializes refreshes. Events received during an await stay in
    /// the next batch; repeated writes are bounded to one batch per 500 ms.
    @discardableResult
    private func requestChangeRefresh(_ dirty: Set<MachinePath>? = nil, reconcileHistory: Bool = false) -> UInt64 {
        guard client != nil,changeRefreshRequested<UInt64.max else { return 0 }
        changeRefreshRequested += 1
        let requested=changeRefreshRequested
        if reconcileHistory { reconcileCommitHistory = true }
        if let dirty { changeDirtyRepos.formUnion(dirty) } else { changeRefreshAll = true }
        guard changeRefreshTask == nil else { return requested }
        let refreshID = UUID()
        changeRefreshID = refreshID
        changeRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
                guard let self else { return }
                guard self.changeRefreshAll || !self.changeDirtyRepos.isEmpty else { break }
                let dirty = self.changeRefreshAll ? nil : self.changeDirtyRepos
                let reconcileHistory = self.reconcileCommitHistory
                self.changeRefreshAll = false
                self.changeDirtyRepos.removeAll()
                self.reconcileCommitHistory = false
                let requested=self.changeRefreshRequested,generation=self.changeRefreshGeneration
                await self.refreshChanges(dirty: dirty, reconcileHistory: reconcileHistory)
                if generation==self.changeRefreshGeneration {self.changeRefreshCompleted=max(self.changeRefreshCompleted,requested)}
            }
            if self?.changeRefreshID == refreshID {
                self?.changeRefreshTask = nil
                self?.changeRefreshID = nil
            }
        }
        return requested
    }

    ///
    struct MachinePath: Hashable {
        let origin: String?
        let path: String
    }

    ///
    struct CommitWindow: Hashable {
        let origin: String?
        let repo: String
        let since: UInt64
    }

    private func refreshChanges(dirty: Set<MachinePath>?, reconcileHistory: Bool) async {
        let generation = changeRefreshGeneration
        let live = sidebarSessions.map(ChangeSession.init)

        let liveIDs = Set(live.map(\.id))
        for id in changeSourcesCache.keys.filter({ !liveIDs.contains($0) }) {
            changeSourcesCache.removeValue(forKey: id)
        }
        let inputs = live.map { (session: $0, sources: changeSources(for: $0)) }

        // Include cwd and touched-file directories: task copies can be independent
        // repositories outside cwd. Reuse parsing while still checking existence
        // on the owning machine every round, including deletion/recreation.
        var sourceDirs: Set<MachinePath> = []
        for (session, sources) in inputs {
            for path in sources.directories {
                sourceDirs.insert(MachinePath(origin: session.origin?.name, path: path))
            }
        }
        var byMachine = Dictionary(grouping: sourceDirs, by: \.origin)
        // Send an empty watch set when the last session on a machine disappears.
        for key in changeWatchOrigins {
            let origin: String? = key.isEmpty ? nil : key
            if byMachine[origin] == nil { byMachine[origin] = [] }
        }

        var gone: Set<MachinePath> = []
        var roots = repoRootOfDir
        var found = statusByRepo

        for (origin, dirs) in byMachine {
            guard let client = brokerClient(forOrigin: origin) else {
                continue
            }

            let fileOnly = Array(dirs)
            if !fileOnly.isEmpty,
               let flags = try? await client.pathsExist(fileOnly.map(\.path))
            {
                for (dir, exists) in zip(fileOnly, flags) where !exists { gone.insert(dir) }
            }

            //
            let now = Date().timeIntervalSince1970
            for dir in dirs where !gone.contains(dir) {
                if let known = roots[dir], !known.isEmpty { continue }
                if let next = rootRetryAfter[dir], next > now { continue }
                roots[dir] = await Git.root(of: dir.path, on: client) ?? ""
                if roots[dir]?.isEmpty == false { rootRetryAfter.removeValue(forKey: dir) }
                else { rootRetryAfter[dir] = now + 5 }
            }

            var repos: Set<String> = []
            for dir in dirs where !gone.contains(dir) {
                if let repo = roots[dir], !repo.isEmpty { repos.insert(repo) }
            }
            // Install coverage before taking the snapshot, closing the setup race.
            // Unsupported/failed watches retain the minute fallback; no fast retry.
            _ = try? await client.request(.watchGit(paths: repos.sorted()))
            if repos.isEmpty { changeWatchOrigins.remove(origin ?? "") }
            else { changeWatchOrigins.insert(origin ?? "") }
            found = found.filter { $0.key.origin != origin || repos.contains($0.key.path) }
            for repo in repos {
                let key = MachinePath(origin: origin, path: repo)
                if (dirty?.contains(key) ?? true) || found[key] == nil {
                    found[key] = await Git.changes(in: repo, on: client)
                }
            }
        }

        //
        var changedPaths: [MachinePath: Set<String>] = [:]
        var windows: Set<CommitWindow> = []
        for (session, sources) in inputs where session.isAgentSession && !session.touched.isEmpty {
            let origin = session.origin?.name
            let repos = sources.unresolvedRepositories(
                repositoryForDirectory: { roots[MachinePath(origin: origin, path: $0)] },
                changedPaths: { repo in
                    let key = MachinePath(origin: origin, path: repo)
                    if let paths = changedPaths[key] { return paths }
                    let paths = Set((found[key] ?? []).map(\.path))
                    changedPaths[key] = paths
                    return paths
                }
            )
            for repo in repos {
                windows.insert(CommitWindow(origin: origin, repo: repo, since: session.createdAt / 1000))
            }
        }
        var history = committedByRepo.filter { windows.contains($0.key) }
        var revisions = committedRevisions.filter { windows.contains($0.key) }
        var heads: [MachinePath: String] = [:]
        var checkedHeads: Set<MachinePath> = []
        for window in windows {
            let key = MachinePath(origin: window.origin, path: window.repo)
            guard reconcileHistory || (dirty?.contains(key) ?? true) || history[window] == nil else { continue }
            guard let client = brokerClient(forOrigin: window.origin) else { continue }
            if checkedHeads.insert(key).inserted {
                heads[key] = await Git.head(in: window.repo, on: client)
            }
            let head = heads[key]
            // File/index writes change status, not immutable commit history.
            // Reconcile once a minute for shallow/replace/config changes and
            // old remote cores; a failed HEAD lookup never suppresses queries.
            if !reconcileHistory, let head, revisions[window] == head, history[window] != nil { continue }
            guard let files = await Git.committedSnapshot(
                in: window.repo, since: window.since, on: client, revision: head ?? "HEAD"
            ) else {
                revisions.removeValue(forKey: window)
                continue
            }
            history[window] = files
            revisions[window] = head
        }

        // A reconnect invalidates results from the previous request connection.
        guard generation == changeRefreshGeneration else { requestChangeRefresh(); return }
        committedRevisions = revisions
        // Match cached answers against their actual directory/repository inputs.
        // A write in repo A must not evict unrelated answers for repo B.
        for dir in gone { roots.removeValue(forKey: dir); rootRetryAfter.removeValue(forKey: dir) }
        let changedDirectories = missingDirs.symmetricDifference(gone).union(
            Set(repoRootOfDir.keys).union(roots.keys).filter { repoRootOfDir[$0] != roots[$0] })
        let changedStatus = Set(statusByRepo.keys).union(found.keys).filter { statusByRepo[$0] != found[$0] }
        let changedHistory = Set(committedByRepo.keys).union(history.keys).filter { committedByRepo[$0] != history[$0] }
        let invalid = changesCache.compactMap { id, cached -> String? in
            if !cached.dependencies.directories.isDisjoint(with: changedDirectories) { return id }
            if changedStatus.contains(where: { cached.dependencies.observes($0) }) { return id }
            if cached.query.isAgentSession, changedHistory.contains(where: {
                $0.since == cached.query.since && cached.dependencies.observes(MachinePath(origin: $0.origin, path: $0.repo))
            }) { return id }
            return nil
        }
        for id in invalid { changesCache.removeValue(forKey: id) }
        if missingDirs != gone { missingDirs = gone }
        if repoRootOfDir != roots { repoRootOfDir = roots }
        if statusByRepo != found { statusByRepo = found }
        if committedByRepo != history { committedByRepo = history }

        if let opened = openedChange,
           let session = changeSession(opened.session),
           !changes(for: session).contains(where: { matches($0, opened: opened) })
        {
            openedChange = nil
        }
    }

    ///
    @Published private var repoRootOfDir: [MachinePath: String] = [:]

    private var rootRetryAfter: [MachinePath: TimeInterval] = [:]

    @Published private var statusByRepo: [MachinePath: [FileChange]] = [:]

    ///
    @Published private var missingDirs: Set<MachinePath> = []

    @Published private var committedByRepo: [CommitWindow: [FileChange]] = [:]

    func changes(for session: Session) -> [FileChange] { changes(for: ChangeSession(session)) }

    ///
    /// File-related query inputs form the cache key. Git table changes clear the
    /// cache; path, machine, time-window and touched-file changes miss the key.
    /// Title and activity changes retain the same answer.
    private struct ChangeDependencies {
        let origin: String?
        let directories: Set<MachinePath>
        var repositories: Set<MachinePath>
        let unresolved: [String]
        func observes(_ repo: MachinePath) -> Bool {
            repo.origin == origin && (repositories.contains(repo) || unresolved.contains { $0.hasPrefix(repo.path + "/") })
        }
    }
    private struct CachedChanges {
        let query: ChangeQuery
        let files: [FileChange]
        let dependencies: ChangeDependencies
    }
    private var changesCache: [String: CachedChanges] = [:]
    private(set) var changeCalculationCount = 0
    private(set) var paneOwnershipCheckCount = 0

    private func changes(for session: ChangeSession) -> [FileChange] {
        let query = ChangeQuery(session)
        if let cached = changesCache[session.id], cached.query == query { return cached.files }
        changeCalculationCount &+= 1
        let origin = query.origin
        let sources = changeSources(for: session)
        let directories = Set(sources.directories.map { MachinePath(origin: origin, path: $0) })
        let unresolved = query.isAgentSession ? query.touched.filter { path in
            let key = MachinePath(origin: origin, path: (path as NSString).deletingLastPathComponent)
            return missingDirs.contains(key) || repoRootOfDir[key]?.isEmpty != false
        } : []
        var dependencies = ChangeDependencies(origin: origin, directories: directories,
            repositories: Set(directories.compactMap { key in
                repoRootOfDir[key].flatMap { $0.isEmpty ? nil : MachinePath(origin: origin, path: $0) }
            }), unresolved: unresolved)
        // A removed subdirectory can still be reported as deleted by an ancestor repo.
        for key in statusByRepo.keys where key.origin == origin && dependencies.observes(key) {
            dependencies.repositories.insert(key)
        }
        let computed = computeChanges(for: query, dependencies: dependencies)
        changesCache[session.id] = CachedChanges(query: query, files: computed, dependencies: dependencies)
        return computed
    }

    private func computeChanges(for session: ChangeQuery, dependencies: ChangeDependencies) -> [FileChange] {
        guard let dir = session.directory else { return [] }
        let origin = session.origin
        return SessionChanges.visible(
            touched: session.isAgentSession ? session.touched : nil,
            inDirectory: statusOf(directory: dir, on: origin),
            repoOfFile: repoOfTouched(session),
            statusByRepo: Dictionary(uniqueKeysWithValues: dependencies.repositories.compactMap { key in
                statusByRepo[key].map { (key.path, $0) }
            }),
            missingDirs: Set(dependencies.directories.filter { missingDirs.contains($0) }.map(\.path)),
            committedByRepo: Dictionary(uniqueKeysWithValues: dependencies.repositories.compactMap { key in
                committedByRepo[CommitWindow(origin: origin, repo: key.path, since: session.since)].map { (key.path, $0) }
            })
        )
    }

    func originOfSession(_ id: String) -> String? {
        self.session(withID: id)?.origin?.name
    }

    ///
    private func brokerClient(forOrigin origin: String?) -> BrokerClient? {
        guard let origin else { return client }
        return remoteClients[origin]
    }

    private func statusOf(directory: String, on origin: String?) -> [FileChange] {
        let key = MachinePath(origin: origin, path: directory)
        guard let repo = repoRootOfDir[key], !repo.isEmpty else { return [] }
        return statusByRepo[MachinePath(origin: origin, path: repo)] ?? []
    }

    ///
    private func repoOfTouched(_ session: ChangeQuery) -> [String: String] {
        let origin = session.origin
        var out: [String: String] = [:]
        for path in session.touched {
            let dir = (path as NSString).deletingLastPathComponent
            let key = MachinePath(origin: origin, path: dir)
            if let repo = repoRootOfDir[key] { out[path] = repo }
        }
        return out
    }

    ///
    ///
    func changeCounts(for session: Session) -> (total: Int, pending: Int, unmanaged: Int) {
        let files = changes(for: session)
        return (files.count, files.lazy.filter(\.isPending).count, files.lazy.filter { $0.status == .unmanaged }.count)
    }

    func file(of opened: OpenedChange) -> FileChange? {
        guard let session = changeSession(opened.session) else { return nil }
        return changes(for: session).first { matches($0, opened: opened) }
    }

    private func matches(_ file: FileChange, opened: OpenedChange) -> Bool {
        file.path == opened.path && (file.repoRoot == nil || file.repoRoot == opened.directory)
    }

    ///
    ///
    @Published private var featuresByMachine: [String?: Set<String>] = [:]

    ///
    func changesNeedNewerCore(_ session: Session) -> Bool {
        guard session.directory != nil else { return false }
        guard let features = featuresByMachine[session.origin?.name] else { return false }
        return !features.contains("run_git")
    }

    func changesNeedHooks(_ session: Session) -> Bool {
        guard case .terminal = session.kind, session.isAgentSession, session.touched.isEmpty,
              let dir = session.directory
        else { return false }
        return !statusOf(directory: dir, on: session.origin?.name).isEmpty
    }

    func requestClearTouched(_ session: Session, confirm: @MainActor (Session) -> Bool = EditConfirmation.clearTouched) {
        func currentTarget() -> Session? {
            guard let live = self.session(withID: session.id), live.isAgentSession, !live.archived,
                  live.createdAt == session.createdAt, live.hostIdentity == session.hostIdentity,
                  live.origin == session.origin, !live.touched.isEmpty else { return nil }
            return live
        }
        // AppKit continues to receive broker events while the modal confirmation is open.
        guard let shown = currentTarget(), confirm(shown),
              let live = currentTarget(), live.touched == shown.touched else { return }

        beginClearTouchedFiles(for: live)
    }

    private func beginClearTouchedFiles(for live: Session) {
        let id = live.id
        guard let token = sessionOperationFeedback.beginClearTouched(sessionID: id) else { return }
        let wasExpanded = expandedSessions.remove(id) != nil
        let previousOpened = openedChange?.session == id ? openedChange : nil
        if previousOpened != nil { openedChange = nil }
        Task { [weak self] in
            await self?.performClearTouchedFiles(
                session: live, token: token, wasExpanded: wasExpanded, previousOpened: previousOpened
            )
        }
    }

    private func performClearTouchedFiles(
        session live: Session, token: UUID, wasExpanded: Bool, previousOpened: OpenedChange?
    ) async {
        let id = live.id
        defer { sessionOperationFeedback.finishClearTouched(sessionID: id, token: token) }
        let errorSource = "clear-touched:\(id)"
        let scope = feedbackScope(session: id)
        do {
            guard let route = route(id) else { throw BrokerClient.ClientError.failed(L10n.tr("Origin machine disconnected")) }
            guard case .ok = try await route.client.request(.clearTouchedFiles(session: route.id)) else {
                throw BrokerClient.ClientError.failed(L10n.tr("Clearing was not acknowledged"))
            }
            if var current = self.session(withID: id), current.createdAt == live.createdAt, !current.touched.isEmpty {
                current.touched = []
                storeSession(current)
                if let origin = current.origin {
                    recordRemoteEvent(.sessionChanged(current), from: origin)
                    persistRemoteDirectory()
                }
            }
            feedback.resolve(source: errorSource)
        } catch {
            guard !FeedbackText.isCancellation(error) else { return }
            guard let current = self.session(withID: id), !current.touched.isEmpty else {
                feedback.resolve(source: errorSource)
                return
            }
            if wasExpanded { expandedSessions.insert(id) }
            if let previousOpened, openedChange == nil { openedChange = previousOpened }
            fail(L10n.tr("Could not clear change history: %@", String(describing: error)), source: errorSource, scope: scope,
                 title: L10n.tr("Could not clear change history"),
                 guidance: L10n.tr("The change history for “%@” is visible again. Reconnect and try again.", current.displayName),
                 recoveryTitle: "Retry") { [weak self] in
                     guard let self, let retryTarget = self.session(withID: id),
                           !retryTarget.archived, !retryTarget.touched.isEmpty else { return }
                     self.beginClearTouchedFiles(for: retryTarget)
                 }
        }
    }

    func toggleExpanded(_ session: Session) { toggleExpanded(sessionID: session.id) }

    func toggleExpanded(sessionID: String) {
        Breadcrumb.note("toggleExpanded \(sessionID) → \(!expandedSessions.contains(sessionID))")
        if expandedSessions.contains(sessionID) {
            expandedSessions.remove(sessionID)
            if openedChange?.session == sessionID { openedChange = nil }
        } else {
            expandedSessions.insert(sessionID)
        }
    }

    func toggleDocuments(_ session: Session, in window: WindowState? = nil) {
        let target = window ?? activeWindow
        let children = sidebarDocuments(in: target)[session.id] ?? []
        let hasSubagents = !(subagentsBySession[session.id] ?? []).isEmpty
        let next = !SessionHierarchy.childrenExpanded(
            children, hasSubagents: hasSubagents, override: documentExpansion[session.id]
        )
        documentExpansion[session.id] = next
        if !next, openedSubagent?.session == session.id {
            openedSubagent = nil
        }
    }

    func openSubagent(_ task: AgentBackgroundTask, of sessionID: String, in window: WindowState? = nil) {
        Breadcrumb.note("openSubagent \(sessionID) \(task.id)")
        let target = window ?? activeWindow
        openedChange = nil
        if let actual = session(withID: sessionID), !actual.archived {
            preparePanel(for: actual)
        }
        target.focusedColumn = sessionID == rightSessionID(in: target) ? .right : .left
        select(DragPayload.session(sessionID).text, in: target)
        openedSubagent = OpenedSubagent(session: sessionID, taskID: task.id)
    }

    func closeSubagent() {
        guard let opened = openedSubagent else { return }
        Breadcrumb.note("closeSubagent")
        openedSubagent = nil
        if let session = session(withID: opened.session) {
            acknowledgeFocusedReview(in: activeWindow, incoming: session)
        }
    }

    func subagentTask(for opened: OpenedSubagent) -> AgentBackgroundTask? {
        subagentsBySession[opened.session]?.first(where: { $0.id == opened.taskID })
    }

    ///
    func openChange(_ file: FileChange, of sessionID: String) {
        Breadcrumb.note("openChange \(sessionID) \(file.repoRoot ?? "-") \(file.path)")
        guard let session = changeSession(sessionID),
              let dir = session.directory else { return }
        let cwd = file.repoRoot ?? dir
        prepareDiff(forCwd: cwd, on: session.origin?.name)
        openedSubagent = nil
        if let actual = self.session(withID: sessionID), !actual.archived {
            preparePanel(for: actual)
        }
        selection = DragPayload.session(sessionID).text
        openedChange = OpenedChange(session: sessionID, directory: cwd, path: file.path)
    }

    func closeChange() {
        guard let opened = openedChange else { return }
        Breadcrumb.note("closeChange")
        openedChange = nil
        if let session = session(withID: opened.session) {
            acknowledgeFocusedReview(in: activeWindow, incoming: session)
        }
    }

    ///
    private func absolutePath(of file: FileChange, in sessionID: String) async -> String? {
        if (file.path as NSString).isAbsolutePath { return file.path }
        if let repo = file.repoRoot {
            return (repo as NSString).appendingPathComponent(file.path)
        }
        guard let session = changeSession(sessionID),
              let dir = session.directory,
              let client = brokerClient(forOrigin: session.origin?.name) else { return nil }
        return await Git.absolutePath(of: file, in: dir, on: client)
    }

    func revealInFinder(_ file: FileChange, of sessionID: String) {
        Task {
            guard let path = await absolutePath(of: file, in: sessionID) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    func copyPath(of file: FileChange, in sessionID: String) {
        Task {
            guard let path = await absolutePath(of: file, in: sessionID) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }
    }

    ///
    private var changesBySession: [String: [FileChange]] {
        var out: [String: [FileChange]] = [:]
        for id in expandedSessions {
            guard let session = self.session(withID: id), !session.archived else { continue }
            out[id] = changes(for: presentedSession(session))
        }
        return out
    }


    @Published private var browsers: [String: FileBrowser] = [:]

    func browser(for session: Session) -> FileBrowser? { browsers[session.id] }

    func prepareBrowser(for session: Session) {
        guard case let .file(path) = session.kind, browsers[session.id] == nil else { return }
        browsers[session.id] = FileBrowser(path: path)
    }


    ///
    func pane(for session: Session) -> TerminalPane? { paneCoordinator.terminals[session.id] }

    func prepareTerminalPane(for session: Session) {
        guard case .terminal = session.kind else { return }
        //
        paneUse[session.id] = nextPaneUse()
        if let existing = paneCoordinator.terminals[session.id] {
            existing.reattach(to: session)
            return
        }
        let pane = TerminalPane(session: session)
        let id = session.id
        pane.onOpenURL = { [weak self] url in self?.openLinkFromPane(url, session: id) }
        paneCoordinator.terminals[session.id] = pane
    }

    ///
    ///
    func openLinkFromPane(_ raw: String, session: String?) {
        let source = session.flatMap { self.session(withID: $0) }
        let directory: String? = source.flatMap { session in
            if let cwd = agentStreamModel(for: session)?.cwd, cwd.hasPrefix("/") { return cwd }
            return SessionPlace.directory(of: session)
        }
        guard let normalized = WebAddress.normalizePaneLink(raw, directory: directory) else {
            fail(raw, scope: feedbackScope(session: session),
                 title: L10n.tr("Could not open %@", (raw as NSString).lastPathComponent),
                 guidance: L10n.tr("The session directory is unavailable. Use an absolute file path."))
            return
        }
        guard let url = URL(string: normalized) else { return }
        let scheme = url.scheme?.lowercased()
        if scheme == "file" {
            if let remote = source?.origin?.name {
                Task { await openRemoteFile(url, remote: remote, from: session) }
                return
            }
            openLocalFile(url, from: session)
            return
        }
        guard scheme == "http" || scheme == "https" else {
            NSWorkspace.shared.open(url)
            return
        }
        peekWeb(normalized, from: session)
    }

    ///
    ///
    private func openLocalFile(_ url: URL, from session: String?) {
        Task {
            let (location, target) = await Task.detached {
                let location = Files.locate(path: url.path, fragment: url.fragment)
                return (location, Files.openTarget(path: location.path))
            }.value
            let file = location.path == url.path ? url : URL(fileURLWithPath: location.path)
            switch target {
            case .files:
                peekFile(location.path, line: location.line, from: session)
            case .web:
                peekWeb(file.absoluteString, from: session, engine: nil)
            case .system:
                NSWorkspace.shared.open(file)
            }
        }
    }

    ///
    func openFileSession(at path: String, in folder: String?) async {
        let absolute = URL(fileURLWithPath: path).standardizedFileURL.path
        if let existing = sessions.fileSession(at: absolute) {
            selection = DragPayload.session(existing.id).text
            scrollTarget = selection
            return
        }
        await openFile(at: absolute, in: folder)
    }

    ///
    func peekFile(_ path: String, line: Int? = nil, from session: String? = nil) {
        peek.present(
            file: path,
            line: line,
            origin: WebPeek.Origin(folder: session.flatMap { layout.placement[$0] }, owner: session)
        )
    }

    ///
    private var peekSyncPending = false
    private var peekSyncSink: AnyCancellable?

    private func schedulePeekSync() {
        guard !peekSyncPending else { return }
        peekSyncPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            peekSyncPending = false
            syncPeekToOwner()
        }
    }

    private func syncPeekToOwner() {
        guard let owner = peek.origin.owner, peek.window != nil else { return }
        guard self.session(withID: owner) != nil else {
            peek.close()
            return
        }
        peek.setOwnerShown(visibleSessionIDs.contains(owner))
    }

    private var paneUse: [String: Int] = [:]
    private var paneClock = 0

    private func nextPaneUse() -> Int {
        paneClock += 1
        return paneClock
    }

    ///
    ///
    private static let terminalDeckLimit = 8

    private static let terminalDeckSpare = 2

    ///
    ///
    private func residentPanes(
        among ids: [String], limit: Int, spare: Int, in window: WindowState
    ) -> Set<String> {
        let onScreen: Set<String> = windows.isEmpty
            ? [workspaceID(of: window)]
            : Set(windows.compactMap(\.workspaceID))
        var byWorkspace: [String: [String]] = [:]
        for id in ids {
            guard let owner = workspaces.owner(of: id) else { continue }
            byWorkspace[owner, default: []].append(id)
        }
        var resident: Set<String> = []
        for (owner, list) in byWorkspace {
            resident.formUnion(
                list.sorted { (paneUse[$0] ?? 0) > (paneUse[$1] ?? 0) }
                    .prefix(onScreen.contains(owner) ? limit : spare)
            )
        }
        // Keep pending-close surfaces alive for failure recovery, while their
        // presentation column is nil. Only confirmed removal disposes them.
        resident.formUnion(ids.filter { sessionOperationFeedback.hiddenSessionIDs.contains($0) })
        return resident
    }

    ///
    ///
    var liveTerminalPanes: [(session: Session, pane: TerminalPane)] {
        liveTerminalPanes(in: activeWindow)
    }

    private func visibleExecutionIDs(in window: WindowState) -> Set<String> {
        Set([leftSession(in: window), rightSession(in: window)].compactMap { anchor in
            guard let anchor, let actual = presentedExecution(for: anchor, in: window), actual.id != anchor.id else { return nil }
            return actual.id
        })
    }

    func liveTerminalPanes(in window: WindowState) -> [(session: Session, pane: TerminalPane)] {
        var resident = residentPanes(
            among: Array(paneCoordinator.terminals.keys),
            limit: Self.terminalDeckLimit,
            spare: Self.terminalDeckSpare,
            in: window
        )
        for id in visibleSessionIDs where paneCoordinator.terminals[id] != nil { resident.insert(id) }
        let executionIDs = visibleExecutionIDs(in: window)
        resident.formUnion(executionIDs)
        let standby = tuiViewStandbyIDs(in: window).filter { paneCoordinator.terminals[$0] != nil }
        resident.formUnion(standby)
        let live: [(session: Session, pane: TerminalPane)] = resident
            .compactMap { id in
                guard let session = self.session(withID: id),
                      executionIDs.contains(id) || standby.contains(id) || hostsPanes(of: id, in: window),
                      let pane = paneCoordinator.terminals[session.id]
                else { return nil }
                return (session: session, pane: pane)
            }
            .sorted { $0.session.id < $1.session.id }
        Breadcrumb.deck("terminal", in: window, ids: live.map { $0.session.id })
        return live
    }

    ///
    ///
    func liveAgentPanes(in window: WindowState) -> [(session: Session, stream: AgentStreamModel)] {
        var resident = residentPanes(
            among: Array(paneCoordinator.agents.keys),
            limit: Self.agentDeckLimit,
            spare: Self.agentDeckSpare,
            in: window
        )
        for id in visibleSessionIDs where paneCoordinator.agents[id] != nil { resident.insert(id) }
        let executionIDs = visibleExecutionIDs(in: window)
        resident.formUnion(executionIDs)
        let live: [(session: Session, stream: AgentStreamModel)] = resident
            .compactMap { id in
                guard let session = self.session(withID: id), executionIDs.contains(id) || hostsPanes(of: id, in: window),
                      let stream = paneCoordinator.agents[session.id]
                else { return nil }
                return (session: session, stream: stream)
            }
            .sorted { $0.session.id < $1.session.id }
        Breadcrumb.deck("agent", in: window, ids: live.map { $0.session.id })
        return live
    }

    private static let agentDeckLimit = 6

    private static let agentDeckSpare = 2


    /// Four newest, newest first. A linear top-k pass: the welcome projection
    /// asks on every session event, and the former full sort (plus a deep
    /// comparison of the whole inventory to validate its cache) ran each time.
    var recentSessions: [Session] {
        let hidden = sessionOperationFeedback.hiddenSessionIDs
        var top: [Session] = []
        top.reserveCapacity(5)
        for session in sidebarSessions where !hidden.contains(session.id) {
            guard top.count < 4 || session.createdAt > top[top.count - 1].createdAt else { continue }
            let index = top.firstIndex { session.createdAt > $0.createdAt } ?? top.count
            top.insert(session, at: index)
            if top.count > 4 { top.removeLast() }
        }
        return top
    }


    func webDeckSnapshot(in window: WindowState) -> WebDeckSnapshot {
        let right = rightSession(in: window)?.id
        let left = leftSession(in: window)?.id
        let entries = liveWebPanes(in: window).map { entry -> WebDeckSnapshot.Entry in
            let column = paneColumn(
                of: entry.session, right: right, left: left, yieldsToDiff: false
            ) { session in
                if case .web = session.kind { return true } else { return false }
            }
            return WebDeckSnapshot.Entry(
                sessionID: entry.session.id,
                pane: entry.pane,
                column: column,
                profileName: entry.session.webProfile.map { settings.webProfileName(token: $0) },
                engineLabel: entry.pane.engine == defaultWebEngine ? nil : entry.pane.engine.label,
                isFocused: column != nil && column == window.focusedColumn
            )
        }
        return WebDeckSnapshot(entries: entries, focusRequests: paneFocusRequests)
    }

    func terminalDeckSnapshot(in window: WindowState) -> TerminalDeckSnapshot {
        let rightAnchor = rightSession(in: window)
        let leftAnchor = leftSession(in: window)
        let right = deckExecutionID(for: rightAnchor, in: window)
        let left = deckExecutionID(for: leftAnchor, in: window)
        let entries = liveTerminalPanes(in: window).map { entry -> TerminalDeckSnapshot.Entry in
            let column = paneColumn(
                of: entry.session, right: right, left: left, yieldsToDiff: true
            ) { session in
                if case .terminal = session.kind { return true } else { return false }
            }
            let anchorSession = (entry.session.id == right ? rightAnchor
                : entry.session.id == left ? leftAnchor : nil) ?? entry.session
            return TerminalDeckSnapshot.Entry(
                sessionID: entry.session.id,
                session: entry.session,
                pane: entry.pane,
                column: column,
                isFocused: column != nil && column == window.focusedColumn,
                isRestarting: isRestarting(entry.session),
                restoresAgent: entry.session.agent.flatMap { $0.tool.resumable ? $0.tool : nil },
                hasLoopBanner: loopTask(for: anchorSession.id) != nil,
                hasTaskBanner: controlPlaneTask(for: anchorSession.id) != nil,
                inspectorSessionID: anchorSession.id,
                supportsInspector: anchorSession.supportsInspector
            )
        }
        return TerminalDeckSnapshot(entries: entries, focusRequests: paneFocusRequests)
    }

    func agentDeckSnapshot(in window: WindowState) -> AgentDeckSnapshot {
        let rightAnchor = rightSession(in: window)
        let leftAnchor = leftSession(in: window)
        let right = deckExecutionID(for: rightAnchor, in: window)
        let left = deckExecutionID(for: leftAnchor, in: window)
        let entries = liveAgentPanes(in: window).map { entry in
            AgentDeckSnapshot.Entry(
                sessionID: entry.session.id,
                stream: entry.stream,
                column: paneColumn(
                    of: entry.session, right: right, left: left, yieldsToDiff: true
                ) { session in
                    if case .agentStream = session.kind { return true } else { return false }
                },
                hasLoopBanner: loopTask(for: entry.session.id) != nil,
                hasTaskBanner: controlPlaneTask(for: entry.session.id) != nil
            )
        }
        return AgentDeckSnapshot(entries: entries)
    }

    private func deckExecutionID(for anchor: Session?, in window: WindowState) -> String? {
        guard let anchor, let runtime = presentedExecution(for: anchor, in: window) else { return nil }
        if let opened = openedChange, opened.session == anchor.id, file(of: opened) != nil {
            return nil
        }
        if let opened = openedSubagent, opened.session == anchor.id, subagentTask(for: opened) != nil {
            return nil
        }
        return runtime.id
    }

    ///
    private func paneColumn(
        of session: Session, right: String?, left: String?,
        yieldsToDiff: Bool, kind: (Session) -> Bool
    ) -> PaneColumn? {
        guard !session.archived, kind(session) else { return nil }
        if yieldsToDiff, let opened = openedChange, opened.session == session.id,
           file(of: opened) != nil { return nil }
        if yieldsToDiff, let opened = openedSubagent, opened.session == session.id,
           subagentTask(for: opened) != nil { return nil }
        if session.id == right { return .right }
        if session.id == left { return .left }
        return nil
    }

    func topBarSnapshot(in window: WindowState) -> SidebarTopBarSnapshot {
        SidebarTopBarSnapshot(
            filter: filter(in: window),
            sort: sort(in: window),
            knownTags: layout(in: window).allTags,
            tagColors: layout(in: window).colors(for: Set(layout(in: window).allTags))
        )
    }

    func controlsSnapshot(in window: WindowState) -> SidebarControlsSnapshot {
        SidebarControlsSnapshot(
            text: filter(in: window).text, searchFocusRequests: searchFocusRequests
        )
    }

    ///
    func workspaceBarSnapshot(in window: WindowState, summaries: [String: InboxCounts]? = nil) -> WorkspaceBarSnapshot {
        let counts = sessionCountsByWorkspace
        let waiting = summaries ?? inboxCounts
        let here = (workspaces[workspaceID(of: window)] ?? workspaces.current).id
        let chips = workspaces.list.enumerated().map { index, workspace in
            WorkspaceBarSnapshot.Chip(
                workspace: workspace,
                isCurrent: workspace.id == here,
                shortcut: index < 9 ? index + 1 : nil,
                sessions: counts[workspace.id] ?? 0,
                waiting: waiting[workspace.id]?.total ?? 0,
                highWaiting: (waiting[workspace.id]?.high ?? 0) > 0,
                inOtherWindow: self.window(showing: workspace.id).map { $0 !== window } ?? false,
                renaming: renamingWorkspace == workspace.id
            )
        }
        return WorkspaceBarSnapshot(chips: chips, currentID: here, renaming: renamingWorkspace)
    }

    /// What the row context needs from `sidebarDocuments`: per parent, how many
    /// document children it has and whether any of them is an agent session
    /// (`SessionHierarchy.childrenExpanded` reads nothing else).
    struct SidebarDocumentSummary: Equatable {
        var counts: [String: Int] = [:]
        var agentParents: Set<String> = []
    }

    func sidebarDocumentSummary(in window: WindowState) -> SidebarDocumentSummary {
        var summary = SidebarDocumentSummary()
        for (parent, children) in sidebarDocuments(in: window) {
            summary.counts[parent] = children.count
            if children.contains(where: { $0.isAgentSession }) { summary.agentParents.insert(parent) }
        }
        return summary
    }

    func sidebarRowContext(in window: WindowState) -> SidebarRowContext {
        sidebarRowContext(in: window, documents: sidebarDocumentSummary(in: window))
    }

    /// Row context from an already known document summary (incremental list
    /// captures reuse it while no document-relevant session field changed).
    func sidebarRowContext(in window: WindowState, documents: SidebarDocumentSummary) -> SidebarRowContext {
        let parentIDs = Set(documents.counts.keys).union(subagentsBySession.keys)
        var associatedCounts: [String: Int] = [:]
        var expandedDocuments: Set<String> = []
        for id in parentIDs {
            let children = documents.counts[id] ?? 0
            let tasks = subagentsBySession[id] ?? []
            let total = children + tasks.count
            if total > 0 { associatedCounts[id] = total }
            if documentExpansion[id] ?? (!tasks.isEmpty || documents.agentParents.contains(id)) {
                expandedDocuments.insert(id)
            }
        }
        return SidebarRowContext(layout: layout(in: window), selection: window.selection,
            rightSessionID: rightSessionID(in: window), expanded: expandedSessions,
            expandedDocuments: expandedDocuments,
            associatedCounts: associatedCounts,
            renaming: renaming, renamingSession: renamingSession, notingSession: notingSession,
            attention: attention, labels: remoteLabels, directoryRemotes: directoryRemotes, offline: offlineRemotes,
            connectedRemotes: Set(remoteClients.keys), features: featuresByMachine, settings: settings,
            roots: repoRootOfDir, status: statusByRepo, missing: missingDirs, committed: committedByRepo,
            opened: openedChange,
            openedSubagent: openedSubagent, subagents: subagentsBySession,
            runtimeModels: Dictionary(uniqueKeysWithValues: paneCoordinator.agents.compactMap { id, stream in
                stream.selectedModel.map { (id, $0) }
            }),
            restartingSessions: restartingSessions,
            linkedTasks: Dictionary(uniqueKeysWithValues: controlPlaneTasksBySession.map { ($0.key, SidebarLinkedTask(task: $0.value)) }))
    }

    private let skipsSidebarSnapshotMaterial = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_NOSNAP"] != nil

    func sessionCardInfo(_ sessionID: String, in window: WindowState) -> SessionCardInfo? {
        guard let session = session(withID: sessionID) else { return nil }
        let snapshot = rowSnapshot(Tree.Row(node: .session(session), depth: 0), in: window)
        return SidebarNativeRowView.cardInfo(session, snapshot: snapshot)
    }

    func rowSnapshot(_ row: Tree.Row, in window: WindowState, associatedCount: Int? = nil,
                     associatedExpanded: Bool? = nil) -> SidebarRowSnapshot {
        if skipsSidebarSnapshotMaterial {
            return SidebarRowSnapshot(
                row: row, note: "", showsOpenedChange: false, selected: false,
                changeCount: 0, pendingCount: 0, expanded: false, inRightColumn: false,
                session: nil, machineLabel: nil, folder: nil
            )
        }
        var note = ""
        var changeCount = 0
        var pendingCount = 0
        var unmanagedCount = 0
        var expanded = false
        var documentCount = 0
        var documentsExpanded = false
        var inRightColumn = false
        var showsOpenedChange = false
        var showsOpenedSubagent = false
        var bits: SidebarRowSnapshot.SessionBits?
        var machineLabel: String?
        var folderBits: SidebarRowSnapshot.FolderBits?

        switch row.node {
        case let .session(session):
            note = layout(in: window).noteText(of: session.id)
            let counts = changeCounts(for: session)
            changeCount = counts.total
            pendingCount = counts.pending
            unmanagedCount = counts.unmanaged
            expanded = expandedSessions.contains(session.id)
            if let associatedCount, let associatedExpanded {
                // The list ViewModel already derived these from one documents pass;
                // recomputing every session's documents here for one row was the
                // largest single cost of a status update.
                documentCount = associatedCount
                documentsExpanded = associatedExpanded
            } else {
                let children = sidebarDocuments(in: window)[session.id] ?? []
                let tasks = subagentsBySession[session.id] ?? []
                documentCount = associatedCount ?? (children.count + tasks.count)
                documentsExpanded = associatedExpanded ?? SessionHierarchy.childrenExpanded(
                    children, hasSubagents: !tasks.isEmpty, override: documentExpansion[session.id])
            }
            inRightColumn = session.id == rightSessionID(in: window)
            let sheet = layout(in: window)
            bits = .init(
                renaming: renamingSession == session.id,
                noting: notingSession == session.id,
                note: sheet.note(of: session.id),
                priority: sheet.priorityOf(session.id),
                tags: sheet.tags(of: session.id),
                tagColors: sheet.colors(for: sheet.tags(of: session.id)),
                status: sheet.statusOf(session.id),
                suspended: sheet.isSuspended(session.id),
                interrupted: isRemoteOffline(session),
                restarting: isRestarting(session),
                wantsAttention: wantsAttention(session),
                needsNewerCore: changesNeedNewerCore(session),
                needsHooks: changesNeedHooks(session),
                webProfileName: session.webProfile.map { settings.webProfileName(token: $0) },
                linkedTask: controlPlaneTask(for: session.id).map(SidebarLinkedTask.init)
            )
            machineLabel = remoteLabel(forSession: session)
            var routedModel: String?
            if session.parent != nil && session.isAgentSession {
                let command: [String]
                switch session.kind {
                case let .agentStream(argv, _, _, _), let .terminal(argv, _, _, _): command = argv
                default: command = []
                }
                let initial = command.firstIndex(of: "--model").flatMap { command.dropFirst($0 + 1).first }
                    ?? command.first(where: { $0.hasPrefix("--model=") }).map { String($0.dropFirst(8)) }
                routedModel = agentStreamModel(for: session)?.selectedModel ?? initial
                bits?.runtimeProgress = SidebarSessionMetadata.progress(for: session.state)
            }
            bits?.runtimeMetadata = SidebarSessionMetadata(
                machine: machineLabel == nil ? nil : session.origin?.name,
                machineName: machineLabel, model: routedModel
            )
        case let .folder(folder, _):
            let sheet = layout(in: window)
            folderBits = .init(
                renaming: renaming == folder.id,
                priority: sheet.priorityOf(folder.id),
                tags: sheet.tags(of: folder.id),
                tagColors: sheet.colors(for: sheet.tags(of: folder.id)),
                status: sheet.statusOf(folder.id),
                directories: DirectoryBindingPresentation(bindings: folder.bound, remotes: directoryRemotes,
                    home: FileManager.default.homeDirectoryForCurrentUser.path),
                count: row.memberCount
            )
        case let .change(file, session):
            if let opened = openedChange {
                showsOpenedChange = opened.session == session && opened.path == file.path
                    && (file.repoRoot == nil || opened.directory == file.repoRoot)
            }
        case let .subagent(task, session):
            if let opened = openedSubagent {
                showsOpenedSubagent = opened.session == session && opened.taskID == task.id
            }
        default:
            break
        }

        return SidebarRowSnapshot(
            row: row, note: note, showsOpenedChange: showsOpenedChange,
            showsOpenedSubagent: showsOpenedSubagent,
            selected: window.selection == row.id,
            changeCount: changeCount, pendingCount: pendingCount, unmanagedCount: unmanagedCount,
            expanded: expanded, documentCount: documentCount,
            documentsExpanded: documentsExpanded, inRightColumn: inRightColumn,
            session: bits, machineLabel: machineLabel, folder: folderBits
        )
    }

    /// Native resources start after the selection commit and outside SwiftUI
    /// view updates. Obsolete preparation cannot block a later selected tab.
    private func schedulePanelPreparation(_ session: Session, in window: WindowState) {
        RunLoop.main.perform(inModes: [.default]) { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, let window,
                      window.leftSessionID == session.id || self.rightSessionID(in: window) == session.id,
                      let current = self.session(withID: session.id), current.hostIdentity == session.hostIdentity else { return }
                self.preparePanel(for: current)
            }
        }
    }

    func preparePanel(for session: Session) {
        guard !isRemoteOffline(session) else { return }
        switch session.kind {
        case .terminal:
            prepareTerminalPane(for: session)
        case .web: prepareWebPane(for: session)
        case .file: prepareBrowser(for: session)
        case .page: break
        case .agentStream: prepareAgentStreamPane(for: session)
        }
    }

    func agentStreamModel(for session: Session) -> AgentStreamModel? {
        paneCoordinator.agents[session.id]
    }

    func agentHistoryAccess(for session: Session) -> AgentHistoryAccess? {
        guard let replica = sync.agentHistoryReplica(),
              let identity = workspaceSyncIdentity.canonical(session.id) else { return nil }
        return AgentHistoryAccess(identity: identity, replica: replica)
    }
    private(set) var historyAccessRefreshCount = 0
    private func refreshAgentHistoryAccess() {
        historyAccessRefreshCount += 1
        compositionChanges.send()
        for (id, stream) in paneCoordinator.agents {
            stream.setHistoryAccess(session(withID: id).flatMap { agentHistoryAccess(for: $0) })
        }
        if let replica = sync.agentHistoryReplica() { Task { try? await replica.flushPending() } }
    }

    func refreshCtxAgentConfiguration(path: String) {
        NativeBusinessHost.current?.configurationSaved(path:path)
        for stream in paneCoordinator.agents.values where stream.agentRemote == nil {
            stream.reloadCtxAgentConfiguration(path: path)
        }
    }

    private func prepareAgentStreamPane(for session: Session) {
        guard session.attachTarget != nil, let identity = session.hostIdentity else { return }
        let target = AttachTarget.viaBroker(socket: session.origin?.socket ?? Paths.brokerSocket(), session: session.rawID)
        paneUse[session.id] = nextPaneUse()
        if let existing = paneCoordinator.agents[session.id], existing.hostIdentity == identity { return }
        paneCoordinator.agents.removeValue(forKey: session.id)?.detach()
        let browserHost: AgentBrowserHost? = session.origin == nil ? AgentBrowserHost(session: session.id) { [weak self] browser in
            guard let self, self.visibleSessionIDs.contains(session.id) else { return false }
            self.peek.present(agent: browser, origin: .init(owner: session.id))
            return true
        } : nil
        paneCoordinator.agents[session.id] = AgentStreamModel(
            sessionID: session.id,
            hostIdentity: identity,
            taskSessionCreated:session.createdAt,
            target: target,
            agentTool: session.agentTool,
            agentRemote: session.origin?.name,
            browserHost: browserHost,
            computerHost: session.origin == nil ? AgentComputerHost() : nil,
            historyReplica: agentHistoryAccess(for: session)?.replica,
            historyIdentity: agentHistoryAccess(for: session)?.identity,
            remoteFiles: remoteFiles,
            quotaModel: quotaModel
        )
        if session.agentTool != nil { AgentTools.forRemote(session.origin?.name).start() }
        watchAgentHistoryFailure(paneCoordinator.agents[session.id], session: session)
    }

    ///
    private var agentModelWatches: [String: AnyCancellable] = [:]
    private var agentFailureWatches: [String: AnyCancellable] = [:]
    private var agentBackgroundTaskWatches: [String: AnyCancellable] = [:]
    private func watchAgentHistoryFailure(_ model: AgentStreamModel?, session: Session) {
        guard let model else { return }
        let source = "agent-history:\(session.id)"
        agentModelWatches[session.id] = model.$selectedModel.removeDuplicates().dropFirst().sink { [weak self] _ in self?.sidebarChanges.send() }
        syncSubagents(model.backgroundTasks, for: session.id)
        agentBackgroundTaskWatches[session.id] = model.$backgroundTasks
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] tasks in
                Task { @MainActor [weak self] in
                    self?.syncSubagents(tasks, for: session.id)
                }
            }
        agentFailureWatches[session.id] = model.$historyError
            .removeDuplicates()
            .sink { [weak self] message in
                Task { @MainActor [weak self] in
                    self?.applyAgentHistoryFailure(source: source, session: session.id, message: message)
                }
            }
    }

    private func syncSubagents(_ tasks: [AgentBackgroundTask], for sessionID: String) {
        if tasks.isEmpty {
            if subagentsBySession[sessionID] != nil {
                subagentsBySession.removeValue(forKey: sessionID)
            }
            if openedSubagent?.session == sessionID {
                openedSubagent = nil
            }
            return
        }
        if subagentsBySession[sessionID] != tasks {
            subagentsBySession[sessionID] = tasks
        }
        if let opened = openedSubagent, opened.session == sessionID,
           !tasks.contains(where: { $0.id == opened.taskID })
        {
            openedSubagent = nil
        }
    }

    func applyAgentHistoryFailure(source: String, session: String, message: String?) {
        guard let message, !message.isEmpty else {
            feedback.resolve(source: source)
            return
        }
        feedback.report(
            source: source, scope: feedbackScope(session: session),
            title: L10n.tr("Could not resume conversation history sync"),
            message: L10n.tr("The panel may be out of date. Expand details or reopen the session if needed."),
            diagnostics: message
        )
    }

    ///
    func webPane(for session: Session) -> WebPane? { paneCoordinator.web[session.id] }

    ///
    ///
    var liveWebPanes: [(session: Session, pane: WebPane)] { liveWebPanes(in: activeWindow) }

    func liveWebPanes(in window: WindowState) -> [(session: Session, pane: WebPane)] {
        let live: [(session: Session, pane: WebPane)] = paneCoordinator.web.keys
            .compactMap { id in
                guard let session = self.session(withID: id),
                      let pane = paneCoordinator.web[id], hostsPanes(of: id, in: window) else { return nil }
                return (session: session, pane: pane)
            }
            .sorted { $0.session.id < $1.session.id }
        Breadcrumb.deck("web", in: window, ids: live.map { $0.session.id })
        return live
    }

    func prepareWebPane(for session: Session) {
        guard !session.archived, !sessionIndex.archivedIDs.contains(session.id),
              case let .web(url, profile, _) = session.kind else { return }
        if let existing = paneCoordinator.web[session.id] {
            existing.touch()
            existing.restore()
            return
        }
        makeWebPane(id: session.id, url: url, profile: profile)
    }

    /// An archive acknowledgement or another client's broadcast can arrive first.
    private func retireArchivedPage(_ id: String) {
        guard paneCoordinator.web[id] != nil else { return }
        paneCoordinator.web.removeValue(forKey: id)?.retireForProfileChange()
    }

    ///
    ///
    private func syncWebPane(_ session: Session) {
        guard !session.archived, case let .web(url, profile, _) = session.kind,
              let pane = paneCoordinator.web[session.id], pane.profile != profile
        else { return }
        let current = pane.currentURL
        pane.retireForProfileChange()
        paneCoordinator.web.removeValue(forKey: session.id)
        makeWebPane(
            id: session.id, url: current.isEmpty ? url : current, profile: profile
        )
    }

    private func makeWebPane(id sessionID: String, url: String, profile: String?) {
        guard !sessionIndex.archivedIDs.contains(sessionID), paneCoordinator.web[sessionID] == nil else { return }
        let pane = WebPane(
            sessionID: sessionID, url: url, profile: profile,
            engine: WebEngine.resolve(url: url, settings: settings)
        )
        let id = sessionID
        pane.onManualNavigation = { [weak self] in
            guard let self, let environment = self.browserEnvironments.environment(forSession: id) else { return }
            try? self.browserEnvironments.setPaused(true, environment: environment.id)
        }
        pane.onNavigate = { [weak self] url in
            self?.report(id) { .setSessionURL(session: $0, url: url) }
        }
        pane.onTitle = { [weak self] title in
            self?.report(id) { .setSessionContentTitle(session: $0, title: title) }
        }
        pane.onLoadingChanged = { [weak self] loading in
            self?.report(id) { .setSessionState(session: $0, state: loading ? .busy(what: "加载中") : .idle) }
        }
        pane.onFaviconCandidates = { [weak self] candidates, page in
            self?.favicons.discover(candidates, page: page, session: id)
        }
        pane.onOpenNewWindow = { [weak self] url in
            self?.peekWeb(url, from: id)
        }
        pane.preferredEngine = { [weak self] url in
            self.map { WebEngine.listed(url: url, settings: $0.settings) } ?? nil
        }
        pane.onEngineMismatch = { [weak self] url in
            DispatchQueue.main.async { self?.swapWebPane(id, to: url) }
        }
        pane.autoPictureInPicture.enabled = settings.webAutoPictureInPicture
        pane.autoPictureInPicture.onReturnToTab = { [weak self] in
            self?.returnFromPictureInPicture(to: id)
        }
        paneCoordinator.web[sessionID] = pane
        pane.start()
        startIdleSweepIfNeeded()
    }

    ///
    private func swapWebPane(_ sessionID: String, to url: String) {
        guard let session = self.session(withID: sessionID),
              case let .web(_, profile, _) = session.kind
        else { return }
        paneCoordinator.web.removeValue(forKey: sessionID)
        makeWebPane(id: sessionID, url: url, profile: profile)
        report(sessionID) { .setSessionURL(session: $0, url: url) }
        if let engine = paneCoordinator.web[sessionID]?.engine {
            flash(L10n.tr("Switched this page to %@", engine.label))
        }
    }

    var defaultWebEngine: WebEngine { WebEngine.preferred(settings: settings) }

    private func returnFromPictureInPicture(to sessionID: String) {
        guard !NativeBusinessHost.isHeadless else {return}
        guard let session = self.session(withID: sessionID) else { return }
        reveal(session)
        NSApp.activate(ignoringOtherApps: true)
        let main = NSApp.mainWindow.flatMap { $0 is NSPanel ? nil : $0 }
            ?? NSApp.windows.first { $0.isVisible && !($0 is NSPanel) }
        main?.makeKeyAndOrderFront(nil)
    }


    let peek = WebPeek()

    let floatingBrowser = FloatingBrowser()
    @Published private(set) var floatingBrowserIsKey = false

    func openInFloatingBrowser(_ session: Session, in window: WindowState? = nil) {
        guard let session = self.session(withID: session.id),
              case .web = session.kind else { return }
        let target = window ?? activeWindow
        let pane = webPane(for: session)
        let url = pane?.currentURL ?? session.url ?? WebAddress.blank
        let profile = if let pane { pane.profile } else { session.webProfile }
        floatingBrowser.open(url: url, in: target, host: windowCoordinator.host(for: target),
            context: FloatingBrowserContext(
                profile: profile, profileName: profile.map { settings.webProfileName(token: $0) },
                settings: settings), engine: pane?.engine)
    }

    func documentSessions(for sessionID: String) -> [Session] {
        sessions.filter { session in
            guard !session.archived, session.parent == sessionID, case .web = session.kind else { return false }
            return true
        }.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
    }

    func agentDocumentsBySession() -> [String: [AgentDocument]] {
        let saved = sidebarSessions.filter { session in
            guard !session.archived, session.parent != nil, case .web = session.kind else { return false }
            return true
        }.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
        var result: [String: [AgentDocument]] = [:]
        var savedURLs: [String: Set<String>] = [:]
        for session in saved {
            guard let parent = session.parent else { continue }
            result[parent, default: []].append(AgentDocument(
                id: "session:\(session.id)", title: session.displayName,
                url: session.url ?? "", session: session))
            savedURLs[parent, default: []].insert(session.url ?? "")
        }
        for tab in floatingBrowser.tabs {
            guard let parent = tab.agentSessionID,
                  savedURLs[parent]?.contains(tab.pane.currentURL) != true else { continue }
            let title = tab.title.isEmpty
                ? (URL(string: tab.pane.currentURL)?.host ?? L10n.tr("New document")) : tab.title
            result[parent, default: []].append(AgentDocument(
                id: "floating:\(tab.id)", title: title, url: tab.pane.currentURL,
                floatingTabID: tab.id))
        }
        return result
    }

    func agentDocuments(for sessionID: String) -> [AgentDocument] {
        agentDocumentsBySession()[sessionID] ?? []
    }

    func openAgentDocument(_ document: AgentDocument, of sessionID: String, in window: WindowState? = nil) {
        let target = window ?? activeWindow
        if let session = document.session {
            open(session, in: target)
        } else {
            if let tabID = document.floatingTabID { floatingBrowser.selectTab(tabID) }
            openDocuments(for: sessionID, in: target)
        }
        bringToFront(target)
    }

    func openDocuments(for sessionID: String, in window: WindowState? = nil) {
        guard let session = session(withID: sessionID), case .agentStream = session.kind else { return }
        let target = window ?? activeWindow
        let folder = layout(in: target).placement[sessionID]
        let profile = workspaces.list.first(where: { $0.id == target.workspaceID })?
            .resolvedWebProfile(of: folder)
        floatingBrowser.showDocuments(in: target, host: windowCoordinator.host(for: target), context: FloatingBrowserContext(
            profile: profile, profileName: profile.map { settings.webProfileName(token: $0) },
            settings: settings, agentSessionID: sessionID))
    }

    private func insertDocumentReference(_ reference: FloatingBrowserReference) -> Bool {
        guard let session = session(withID: reference.agentSessionID),
              case .agentStream = session.kind else { return false }
        let target = windows.first(where: { $0.id == floatingBrowser.ownerID }) ?? activeWindow
        preparePanel(for: session)
        guard let stream = agentStreamModel(for: session) else { return false }
        open(session, in: target)
        stream.composer.append(reference.draftText)
        return true
    }

    func saveDocument(_ document: FloatingBrowserSave) {
        let target = windows.first(where: { $0.id == floatingBrowser.ownerID }) ?? activeWindow
        let parent = document.agentSessionID.flatMap { session(withID: $0)?.id }
        let folder = parent.flatMap { layout(in: target).placement[$0] } ?? focusedFolder(in: target)
        Task {
            await newWebSession(
                url: document.url, in: folder, parent: parent, profile: .some(document.profile),
                at: creationDestination(in: folder, window: target))
        }
    }


    func toggleFloatingTerminal(in window: WindowState? = nil) {
        let target = window ?? activeWindow
        if floatingTerminal.isShown(in: target) { floatingTerminal.hide(); return }
        floatingTerminal.show(in: target, host: windowCoordinator.host(for: target))
    }

    private func floatingTerminalDirectory() -> String? {
        guard let session = selectedSession(in: activeWindow), session.origin == nil,
              case let .terminal(_, cwd, _, _) = session.kind else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        return cwd
    }

    func toggleFloatingBrowser(in window: WindowState? = nil) {
        let target = window ?? activeWindow
        if floatingBrowser.isShown(in: target) { floatingBrowser.hide(); return }
        showFloatingBrowser(in: target)
    }

    private func showFloatingBrowser(in target: WindowState) {
        let source = selectedSession(in: target)
        let folder = focusedFolder(in: target)
        let profile: String?
        if case .web = source?.kind {
            profile = source?.webProfile
        } else {
            profile = workspaces.list.first(where: { $0.id == target.workspaceID })?
                .resolvedWebProfile(of: folder)
        }
        floatingBrowser.show(in: target, host: windowCoordinator.host(for: target), context: FloatingBrowserContext(
            profile: profile, profileName: profile.map { settings.webProfileName(token: $0) },
            settings: settings))
    }

    let floatingTerminal = FloatingTerminal()
    @Published private(set) var floatingTerminalIsKey = false

    ///
    @Published private(set) var peekIsKey = false

    ///
    func peekWeb(_ url: String, from session: String? = nil, engine: WebEngine? = nil) {
        let folder = session.flatMap { layout.placement[$0] }
        let source = session.flatMap { id in self.session(withID: id) }
        let isWeb = if case .web = source?.kind { true } else { false }
        let parent = isWeb ? source?.id : nil
        let profile = isWeb
            ? source?.webProfile
            : workspaces.current.resolvedWebProfile(of: folder)
        peek.present(url: url, origin: WebPeek.Origin(
            folder: folder,
            parent: parent,
            profile: profile,
            profileName: profile.map { settings.webProfileName(token: $0) },
            engine: engine ?? WebEngine.resolve(url: url, settings: settings),
            owner: session
        ))
    }

    init(agentTools: @escaping @MainActor (String?) -> AgentTools = AgentTools.forRemote,
         initialWorkspaces: (() -> Workspaces?)? = nil,
         reloadInitialWorkspaces: @escaping @Sendable () -> Workspaces? = { WorkspacesStore.loadForStartup() },
         storedInitialLayoutHasContent: @escaping @Sendable () -> Bool? = { WorkspacesStore.storedLayoutHasContent() },
         initialWorkspaceNow: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
         waitForInitialWorkspaceLoad: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(20)) }) {
        // A losing replica may read for error presentation, but must not migrate
        // or repair the owning replica's business file during initialization.
        let initial:Workspaces?
        if let initialWorkspaces { initial = initialWorkspaces() }
        else if workspaceCommandOwner != nil {
            // A service root is a complete identity. Do not seed it from the
            // ambient user's Library migration directory before any request.
            if NativeBusinessHost.isHeadless {initial=WorkspacesStore.loadForStartup(legacy:SidebarLayoutStore.load())}
            else {initial=WorkspacesStore.loadForStartup()}
        }
        else {initial = WorkspacesStore.load()}
        // Initialize the published value once. Assigning through its setter later in
        // init can run didSet and construct the writer before migration is ready.
        let restoredView = SidebarViewStateStore.load()
        let initialLayout = initial ?? Workspaces()
        _workspaces = Published(initialValue: restoredView.layout?.applying(to: initialLayout) ?? initialLayout)
        initialWorkspaceLoadComplete = initial.map { $0.hasLayoutContent || storedInitialLayoutHasContent() == false } ?? false
        self.reloadInitialWorkspaces = reloadInitialWorkspaces
        self.storedInitialLayoutHasContent = storedInitialLayoutHasContent
        self.initialWorkspaceNow = initialWorkspaceNow
        self.waitForInitialWorkspaceLoad = waitForInitialWorkspaceLoad
        self.agentTools = agentTools
        _sorts = Published(initialValue: restoredView.sorts)
        _filters = Published(initialValue: restoredView.filters)
        let detached = WindowState()
        defaultWindow = detached
        activeWindow = detached
        let loaded = AppSettingsStore.load()
        settings = loaded
        if let local=restoredView.layout {
            localLayoutState=local
            localPresentationReady=true
        } else {
            let local=WorkspaceLocalViewState(workspaces)
            // Do not strip the only copy of old presentation until its new home is durable.
            let migrated=SidebarViewState(filters:filters,sorts:sorts,layout:local)
            localPresentationReady=workspaceCommandOwner != nil && SidebarViewStateStore.save(migrated)
            localLayoutState = localPresentationReady ? local : nil
        }
        layoutIdentityChanges = sync.$account.removeDuplicates().dropFirst().sink { [weak self] _ in
            guard let self else {return}
            self.layoutCommandGeneration &+= 1
            self.archiveCommands.invalidateAccountScope()
        }
        paneChanges = paneCoordinator.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send(); self?.compositionChanges.send()
        }
        // Only optimistic presentation changes invalidate workspace presentation;
        // ordinary progress updates remain isolated from the sidebar and pane decks.
        sessionVisibilityChanges = sessionOperationFeedback.presentationChanges.sink { [weak self] in
            self?.sidebarPresentationReadiness.invalidate()
            self?.objectWillChange.send()
            self?.sidebarChanges.send()
        }
        WebCredentialVault.shared.seedProfiles(from: loaded.webProfiles)

        sync.onVaultChanged = { [weak self] changes in
            guard let self else { return }
            // A domain batch can contain A-B-A with the same final values.
            // This display revision observes that source transition too.
            if !changes.intersection([.remotes, .workspaces, .sidebars]).isEmpty {
                sidebarPresentationReadiness.invalidate()
            }
            if changes.contains(.remotes) { workspaceSyncIdentityCache = nil }
            // Each consumer reads only its own changed domain. An empty pull
            // sends no notification; credential/task traffic cannot reload history.
            if !changes.intersection([.historyAccess, .remotes]).isEmpty { refreshAgentHistoryAccess() }
            if changes.contains(.profiles) { adoptSyncedProfiles() }
            // A sync batch can contain A-B-A and project the same final value.
            // Observe the operation-domain notification, not a content hash.
            if changes.contains(.workspaces) {layoutCommandGeneration &+= 1}
            if !changes.intersection([.workspaces, .sidebars, .remotes]).isEmpty { adoptSyncedWorkspaces() }
            if changes.contains(.remotes) {
                refreshRemoteLabels()
                Task { await self.adoptSyncedRemotes() }
            }
            if !changes.intersection([.tasks, .tabs, .sidebars]).isEmpty {
                objectWillChange.send()
            }
        }
        sync.onHistoryGenerationResolved = { [weak self] in
            self?.refreshAgentHistoryAccess()
        }
        sync.onSignedOut = { [weak self] in
            guard let self else { return }
            self.sidebarPresentationReadiness.invalidate()
            self.refreshAgentHistoryAccess()
        }
        sync.onRelayChanged = { [weak self] in
            Task {
                guard let self, let client = self.client else { return }
                _ = try? await client.request(.reloadRelay)
                await self.refreshRemotes()
            }
        }
        windowSinks[detached.id] = detached.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        peek.onKeyChanged = { [weak self] isKey in self?.peekIsKey = isKey }
        floatingTerminal.onFocusChanged = { [weak self] isKey in self?.floatingTerminalIsKey = isKey }
        floatingTerminal.defaultDirectory = { [weak self] in self?.floatingTerminalDirectory() }
        floatingTerminal.onPromote = { [weak self] directory in
            Task { await self?.newSession(in: nil, program: .shell, cwd: directory) }
        }
        floatingTerminal.onRestoreFocus = { [weak self] in self?.focusPane() }
        floatingBrowser.onFocusChanged = { [weak self] isKey in self?.floatingBrowserIsKey = isKey }
        floatingBrowser.onRestoreFocus = { [weak self] in self?.focusPane() }
        floatingBrowser.updateSettings(settings)
        floatingBrowser.onCreateProfile = { [weak self] name in self?.addWebProfile(name: name) }
        floatingBrowser.onReference = { [weak self] reference in
            self?.insertDocumentReference(reference) ?? false
        }
        floatingBrowser.onSave = { [weak self] document in self?.saveDocument(document) }
        floatingBrowser.objectWillChange.sink { [weak self] _ in self?.compositionChanges.send() }
            .store(in: &sidebarSubscriptions)
        peekSyncSink = objectWillChange.sink { [weak self] _ in self?.schedulePeekSync() }
        peek.onPromote = { [weak self] url, origin in
            guard let self else { return }
            Task {
                await self.newWebSession(
                    url: url, in: origin.folder, parent: origin.parent,
                    profile: .some(origin.profile)
                )
            }
        }
        peek.onPromoteFile = { [weak self] path, origin in
            guard let self else { return }
            Task { await self.openFileSession(at: path, in: origin.folder) }
        }
        peek.onNewTerminal = { [weak self] directory in
            guard let self else { return }
            Task { await self.newSession(in: self.focusedFolder, cwd: directory) }
        }
        peek.onEditFile = { [weak self] path in
            guard let self else { return }
            self.peek.close()
            Task { await self.openFileSession(at: path, in: self.focusedFolder) }
        }
        sync.onCollectTasks = { [weak self] in self?.tasksForSync() ?? [] }
        sync.onCollectTabs = { [weak self] in self?.tabsForSync() }
        sync.onCollectSidebars = { [weak self] in self?.sidebarsForSync() }
        sync.onCollectWorkspaces = { [weak self] in self?.publishWorkspaceLayout() }
        sync.configure(server: loaded.syncServerURL)
        let remoteArchiveIDs = Set(remoteArchives.entries.keys)
        let offlineRows = (try? remoteDirectory.allSessions()) ?? []
        inventory = offlineRows.filter { !remoteArchiveIDs.contains($0.id) } + remoteArchives.sessions
        journalSessionChange(nil)
        sessionIndex.replace(inventory)
        syncSessionRevisions.replace(inventory)
        archivedLayoutIDs = localArchivedIDs.union(sessionIndex.archivedIDs)
        let beforeArchiveMigration = workspaces
        normalizeArchivedSidebar()
        if workspaces != beforeArchiveMigration {
            // Normalization suppresses didSet; its initial write still needs a
            // revision so disk watching/sync cannot adopt before it completes.
            workspaceLayoutGeneration &+= 1
            persistWorkspaceChange(from: beforeArchiveMigration, normalizingStartupArchives: true)
        }
        offlineRemotes = Set(sessions.compactMap { $0.origin?.name })
        $settings.map(\.syncServer).removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.sidebarPresentationReadiness.invalidate()
        }.store(in: &sidebarSubscriptions)
        for publisher in [$workspaces.map { _ in () }.eraseToAnyPublisher(),
                          $attention.map { _ in () }.eraseToAnyPublisher(),
                          $remoteLabels.map { _ in () }.eraseToAnyPublisher(),
                          $offlineRemotes.map { _ in () }.eraseToAnyPublisher()] {
            publisher.dropFirst().sink { [weak self] in self?.sidebarPresentationReadiness.invalidate() }
                .store(in: &sidebarSubscriptions)
        }
        bindSidebarSources()
        if NativeBusinessHost.isHeadless,workspaceCommandOwner != nil {adoptSyncedProfiles()}
    }


    private static let idleSweepInterval: Duration = .seconds(60)

    private var idleSweep: Task<Void, Never>?

    private var memoryPressure: DispatchSourceMemoryPressure?

    private var sweeping = false

    private func startIdleSweepIfNeeded() {
        guard idleSweep == nil else { return }
        idleSweep = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.idleSweepInterval)
                guard !Task.isCancelled, let self else { return }
                await self.sweepIdleWebPanes()
            }
        }

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .main
        )
        source.setEventHandler {
            MainActor.assumeIsolated { [weak self] in
                guard let self, let event = self.memoryPressure?.data else { return }
                self.handleMemoryPressure(event)
            }
        }
        memoryPressure = source
        source.activate()
    }

    private func handleMemoryPressure(_ event: DispatchSource.MemoryPressureEvent) {
        let level: WebMemoryPressure = event.contains(.critical) ? .critical : .warning
        Self.logger.notice("Memory pressure \(String(describing: level), privacy: .public); sweeping web panes")
        Task { [weak self] in await self?.sweepIdleWebPanes(pressure: level) }
    }

    ///
    ///
    ///
    func sweepIdleWebPanes(now: Date = Date(), pressure: WebMemoryPressure = .normal) async {
        guard !sweeping else { return }
        sweeping = true
        defer { sweeping = false }

        let visible = visibleSessionIDs
        for id in visible { paneCoordinator.web[id]?.touch(now) }
        for id in expiredWebPanes(now: now, visible: visible, pressure: pressure) {
            guard let pane = paneCoordinator.web[id] else { continue }
            if await pane.isPlayingMedia() {
                pane.touch(now)
                continue
            }
            guard paneCoordinator.web[id] === pane,
                  expiredWebPanes(now: Date(), visible: visibleSessionIDs, pressure: pressure)
                  .contains(id)
            else { continue }
            pane.discard()
        }
    }

    private func expiredWebPanes(
        now: Date, visible: Set<String>, pressure: WebMemoryPressure
    ) -> [String] {
        WebIdle.expired(
            paneCoordinator.web.map { id, pane in
                WebIdleCandidate(
                    id: id,
                    lastActive: pane.lastActive,
                    discarded: pane.isDiscarded,
                    restorable: pane.isRestorable
                )
            },
            visible: visible.union(sessionOperationFeedback.hiddenSessionIDs),
            now: now,
            timeout: WebIdle.timeout(base: settings.webIdleTimeout, pressure: pressure)
        )
    }

    ///
    private func report(_ key: String, _ make: @escaping (String) -> BrokerRequest) {
        guard let route = route(key) else { return }
        Task { _ = try? await route.client.request(make(route.id)) }
    }

    ///
    ///
    func restart(_ session: Session, in sourceWindow: WindowState? = nil) async {
        let window = sourceWindow ?? activeWindow
        let originalSelection = window.selection
        let scope = feedbackScope(in: window, session: session.id)
        guard !session.archived else { return }
        guard let route = route(session.id) else {
            if !isRemoteOffline(session) {
                fail(L10n.tr("Could not reopen the session. The origin machine is disconnected."), source: "restart:\(session.id)", scope: scope,
                     title: L10n.tr("Could not reopen “%@”", session.displayName), guidance: L10n.tr("The session is preserved. Reconnect and try again."),
                     recoveryTitle: "Retry") { [weak self, weak window] in
                         guard let self, let current = self.session(withID: session.id), !current.archived, current.isDead else { return }
                         Task { await self.restart(current, in: window) }
                     }
            }
            return
        }
        guard restartingSessions.insert(session.id).inserted else { return }
        defer { restartingSessions.remove(session.id) }
        do {
            //
            let grid = paneCoordinator.terminals[session.id]?.measuredViewport
            let response = try await route.client.request(
                .restartSession(session: route.id, cols: grid?.cols, rows: grid?.rows)
            )
            switch response {
            case let .session(raw):
                apply(.sessionChanged(raw), from: session.origin)
            case .ok:
                break
            default:
                throw BrokerClient.ClientError.failed(L10n.tr("No status received after reopening the session"))
            }
            feedback.resolve(source: "restart:\(session.id)")
            if window.selection == originalSelection, workspaceID(of: window) == scope.workspace {
                select(DragPayload.session(session.id).text, in: window)
            }
        } catch {
            guard !FeedbackText.isCancellation(error) else { return }
            if let memoryNotice = HostMemoryNotice.parse(
                String(describing: error),
                machineLabel: session.origin.map { remoteLabel($0.name) }
            ) {
                reportHostMemoryNotice(
                    memoryNotice,
                    remote: session.origin?.name,
                    scope: scope,
                    diagnostics: L10n.tr("Could not reopen: %@", String(describing: error))
                )
            } else {
                fail(L10n.tr("Could not reopen: %@", String(describing: error)), source: "restart:\(session.id)", scope: scope,
                     title: L10n.tr("Reopen unconfirmed"), guidance: L10n.tr("The original state was restored. Check the session before retrying."),
                     recoveryTitle: "Retry") { [weak self, weak window] in
                         guard let self, let current = self.session(withID: session.id), !current.archived, current.isDead else { return }
                         Task { await self.restart(current, in: window) }
                     }
            }
        }
    }

    ///
    var restorableAgentSessionCount: Int {
        currentSessions.count { !$0.archived && $0.isDead && $0.agent != nil }
    }

    var restorableAgentSessions: [Session] {
        currentSessions
            .filter { !$0.archived && $0.isDead && $0.agent != nil }
            .sorted {
                (layout.order[$0.id] ?? 0, $0.createdAt) < (layout.order[$1.id] ?? 0, $1.createdAt)
            }
    }

    ///
    func restoreAllAgentSessions() async {
        for session in restorableAgentSessions {
            await restart(session)
        }
    }

    ///
    var selectedSessionID: String? { selectedSessionID(in: activeWindow) }

    func selectedSessionID(in window: WindowState) -> String? {
        guard case let .session(id)? = window.selection.flatMap(DragPayload.init(text:)) else {
            return nil
        }
        return isSessionPresented(id) ? id : nil
    }

    var selectedSession: Session? { selectedSession(in: activeWindow) }

    func selectedSession(in window: WindowState) -> Session? {
        guard let id = selectedSessionID(in: window) else { return nil }
        return self.session(withID: id)
    }

    var focusedFolder: String? { focusedFolder(in: activeWindow) }

    func focusedFolder(in window: WindowState) -> String? {
        if let tab = window.selection.flatMap({ pendingSessionTabs[$0] }),
           tab.workspace == workspaceID(of: window) {
            return tab.folder.flatMap { layout(in: window).folder($0)?.id }
        }
        return switch window.selection.flatMap(DragPayload.init(text:)) {
        case let .folder(id)?: id
        case let .session(id)?, let .external(id)?: layout(in: window).placement[id]
        case nil: nil
        }
    }
}

extension SidebarLayout.Folder {
    var isProject: Bool {
        !(cwd ?? "").isEmpty || (remoteCwds ?? [:]).values.contains { !$0.isEmpty }
    }
}
