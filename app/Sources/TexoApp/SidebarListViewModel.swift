import Combine
import TexoCore
import Foundation

/// Immutable row inputs. Content changes invalidate material; interaction-only
/// changes retain the tree and the unaffected row presentations.
struct SidebarRowContext: Equatable {
    let layout: SidebarLayout
    let selection: String?
    let rightSessionID: String?
    let expanded: Set<String>
    let expandedDocuments: Set<String>
    let associatedCounts: [String: Int]
    let renaming: String?
    let renamingSession: String?
    let notingSession: String?
    let attention: Attention
    let labels: [String: String]
    var directoryRemotes: [DirectoryBindingPresentation.ActiveRemote] = []
    let offline: Set<String>
    let connectedRemotes: Set<String>
    let features: [String?: Set<String>]
    let settings: AppSettings
    let roots: [WorkspaceModel.MachinePath: String]
    let status: [WorkspaceModel.MachinePath: [FileChange]]
    let missing: Set<WorkspaceModel.MachinePath>
    let committed: [WorkspaceModel.CommitWindow: [FileChange]]
    let opened: WorkspaceModel.OpenedChange?
    var openedSubagent: WorkspaceModel.OpenedSubagent? = nil
    var subagents: [String: [AgentBackgroundTask]] = [:]
    var runtimeModels: [String: String] = [:]
    var restartingSessions: Set<String> = []
    var linkedTasks: [String: SidebarLinkedTask] = [:]

    /// Changes that can affect any row's content or file-change children. Compare
    /// once per capture; selection, editing and attention are checked per row.
    func hasSameMaterial(as other: Self) -> Bool {
        layout == other.layout && labels == other.labels && directoryRemotes == other.directoryRemotes
            && offline == other.offline
            && connectedRemotes == other.connectedRemotes && features == other.features
            && settings == other.settings && roots == other.roots && status == other.status
            && missing == other.missing && committed == other.committed
    }

    func affects(_ row: Tree.Row, comparedTo old: Self) -> Bool {
        if (selection == row.id) != (old.selection == row.id) { return true }
        switch row.node {
        case let .session(session):
            let id = session.id
            return runtimeModels[id] != old.runtimeModels[id]
                || restartingSessions.contains(id) != old.restartingSessions.contains(id)
                || linkedTasks[id] != old.linkedTasks[id]
                || associatedCounts[id] != old.associatedCounts[id]
                || (rightSessionID == id) != (old.rightSessionID == id)
                || expanded.contains(id) != old.expanded.contains(id)
                || expandedDocuments.contains(id) != old.expandedDocuments.contains(id)
                || (renamingSession == id) != (old.renamingSession == id)
                || (notingSession == id) != (old.notingSession == id)
                || attention.wantsAttention(session) != old.attention.wantsAttention(session)
        case let .folder(folder, _):
            return (renaming == folder.id) != (old.renaming == folder.id)
        case .change:
            return opened != old.opened
        case let .subagent(_, session):
            return openedSubagent != old.openedSubagent || subagents[session] != old.subagents[session]
        case .external:
            return false
        }
    }
}

struct SidebarListSnapshot: Equatable {
    /// Advances with every derivation. Declared first so comparing two
    /// different derivations stops here instead of walking every row.
    var contentRevision: UInt64 = 0
    struct Creation: Equatable {
        let id: String
        let title: String
        let selected: Bool
        let folder: String?
        var before: String? = nil
        var depth = 0
        var indent = 0
    }
    struct TaskRow: Equatable {
        let task: ControlPlaneTask
        let selected: Bool
        let folder: String?
        var depth = 0
        var indent = 0
        var id: String { ControlPlaneSidebarProjection.selectionID(for: task.entityId) }
    }
    enum Entry: Equatable, Identifiable {
        case row(SidebarRowSnapshot)
        case creation(Creation)
        case task(TaskRow)
        case temporaryHeader
        var id: String {
            switch self {
            case let .row(snapshot): snapshot.row.id
            case let .creation(tab): tab.id
            case let .task(row): row.id
            case .temporaryHeader: "temporary-section"
            }
        }
    }
    let workspaceID: String
    let rows: [Tree.Row]
    let entries: [Entry]
    let placed: Set<String>
    let hasTemporaryRows: Bool
    let scrollTarget: String?
    var sectionRevision: UInt64 = 0
    /// Changes whenever the identity/order of `entries` may have changed. Equal
    /// revisions guarantee the same entry ids, so consumers can skip a per-row
    /// identity comparison on content-only updates.
    var entriesRevision: UInt64 = 0
    /// Indices into `entries` that differ from the previous snapshot when only
    /// sessions changed in place; `nil` means "unknown, treat all as changed".
    var changedEntries: [Int]? = nil
}

/// Owns presentation derivation and index subscriptions for one window. View
/// evaluation never builds a tree or feeds derived data back into the workspace.
@MainActor
final class SidebarListViewModel: ObservableObject {
    private let projection: PresentationProjection<SidebarListSnapshot>
    private var forwarding: AnyCancellable?
    private let source: SidebarListSource
    var captureCount: Int { source.captureCount }
    var derivationCount: Int { source.derivationCount }
    var rowCalculationCount: Int { source.rowCalculationCount }
    var treeCalculationCount: Int { source.treeCalculationCount }
    var incrementalCount: Int { source.incrementalCount }
    var snapshot: SidebarListSnapshot { projection.value }

    init(model: WorkspaceModel, window: WindowState) {
        let source = SidebarListSource(model: model, window: window)
        self.source = source
        projection = PresentationProjection { source.capture() }
        for publisher in [model.sidebarChanges.eraseToAnyPublisher(),
                          window.objectWillChange.eraseToAnyPublisher()] {
            projection.observe(publisher)
        }
        forwarding = projection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func start() {
        source.start()
        projection.refresh()
    }

    /// Committed snapshots for a non-SwiftUI consumer: the current value, then
    /// each new value as it is committed (already coalesced per run-loop turn).
    var snapshots: AnyPublisher<SidebarListSnapshot, Never> { projection.$value.eraseToAnyPublisher() }
}

/// Adapter to existing repositories/application actions. Initial capture is pure;
/// the drag/drop read model is committed only after appearance or a source event.
@MainActor
private final class SidebarListSource {
    private static let projectsFolderRows = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_FOLDER_PROJECTION"] != "0"
    let model: WorkspaceModel
    let window: WindowState
    private struct Input: Equatable {
        let workspace: String
        let context: SidebarRowContext
        let sessions: [Session]
        let hidden: Set<String>
        let filter: SessionFilter
        let sort: SortMode
        let target: String?
        let creations: [SidebarListSnapshot.Creation]
        let tasks: [SidebarListSnapshot.TaskRow]
    }
    /// Values that can change membership/order or expanded file children. A
    /// progress/title update in manual order does not rebuild the business tree.
    private struct SessionStructure: Equatable {
        let id: String
        let created: UInt64
        let parent: String?
        let name: String?
        let matches: Bool
        let agentID: String?
        let agentTool: AgentTool?
        let directory: String?
        let remote: String?
        let expandedContent: Session?
    }
    // Only descendants that contribute to a visible folded header can invalidate
    // its aggregate. A nil kind is tracked too, so the first new approval is seen.
    private var foldedKinds: [String: CollapsedAttention.Kind?] = [:]
    private var lastStructure: [SessionStructure] = []
    private var entriesRevision: UInt64 = 0
    private var contentRevision: UInt64 = 0
    private var lastFirstTemporary: Int?
    // Incremental capture state (rebuilt by every full pass).
    private struct DocumentKey: Equatable {
        let archived: Bool, agent: Bool, web: Bool, matches: Bool
        let parent: String?, parentSession: String?
    }
    private var journalRevision: UInt64?
    private var documentSummary: (key: DocumentSummaryKey, value: WorkspaceModel.SidebarDocumentSummary)?
    private struct DocumentSummaryKey: Equatable {
        let workspace: String
        let layout: SidebarLayout
        let filter: SessionFilter
        let hidden: Set<String>
    }
    private var documentKeys: [String: DocumentKey] = [:]
    private var localIndex: [String: Int] = [:]
    private var rowIndices: [String: [Int]] = [:]
    private var entryIndexOfRow: [Int] = []
    private static let incremental = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_INCREMENTAL"] != "0"
    private var lastInput: Input?
    private var lastSnapshot: SidebarListSnapshot?
    private var rowContext: SidebarRowContext?
    private var rowCache: [String: SidebarRowSnapshot] = [:]
    private var inventory: [Session]?
    private var members: Set<String>?
    private var overrides = SessionOperationFeedback.SessionOverrides()
    private var localSessions: [Session] = []
    private(set) var captureCount = 0
    private(set) var derivationCount = 0
    private(set) var rowCalculationCount = 0
    private(set) var treeCalculationCount = 0
    private(set) var incrementalCount = 0
    private var started = false

    init(model: WorkspaceModel, window: WindowState) {
        self.model = model; self.window = window
    }

    func start() {
        guard !started else { return }
        started = true
    }

    /// `TEXO_SIDEBAR_CARRIED_ROWS=0` restores the per-row deep comparison for
    /// controlled same-build comparisons.
    private static let trustsCarriedRows = ProcessInfo.processInfo.environment["TEXO_SIDEBAR_CARRIED_ROWS"] != "0"

    private static func isReplaced(_ row: Tree.Row, _ replaced: Set<String>) -> Bool {
        guard !replaced.isEmpty, case let .session(session) = row.node else { return false }
        return replaced.contains(session.id)
    }

    private func documentKey(_ session: Session, matches: Bool) -> DocumentKey {
        let web: Bool = { if case .web = session.kind { true } else { false } }()
        return DocumentKey(archived: session.archived, agent: session.isAgentSession, web: web, matches: matches,
                           parent: session.parent, parentSession: session.parentSessionID)
    }

    private func matches(_ session: Session, layout: SidebarLayout, filter: SessionFilter) -> Bool {
        filter.matches(session, priority: layout.priorityOf(session.id), tags: layout.tags(of: session.id),
                       suspended: layout.isSuspended(session.id)) && filter.statusMatches(layout.statusOf(session.id))
    }

    private func structure(of session: Session, layout: SidebarLayout, filter: SessionFilter, sort: SortMode,
                           expanded: Set<String>) -> SessionStructure {
        SessionStructure(id: session.id, created: session.createdAt, parent: session.parentSessionID,
            name: sort == .name ? session.displayName : nil,
            matches: matches(session, layout: layout, filter: filter),
            agentID: session.agent?.id, agentTool: session.agent?.tool,
            directory: session.directory, remote: session.origin?.name,
            expandedContent: expanded.contains(session.id) ? session : nil)
    }

    /// Incremental capture for in-place session updates (an agent changing state
    /// or title). Applies only when the model's journal reports in-place changes
    /// and every other input equals the previous capture; then only the changed
    /// sessions' rows and entries are rebuilt. Any doubt returns nil and the
    /// caller does the full pass, so this never trades correctness for speed.
    private func incrementalCapture(workspace: String, members nextMembers: Set<String>) -> SidebarListSnapshot? {
        guard Self.projectsFolderRows, let last = lastInput, let previous = lastSnapshot,
              let since = journalRevision, workspace == last.workspace,
              let members, members == nextMembers,
              model.sessionOperationFeedback.sessionOverrides == overrides,
              let changed = model.changedSessionIDs(since: since) else { return nil }
        let filter = model.filter(in: window)
        let layout = model.layout(in: window)
        let hidden = model.presentedHiddenSessionIDs
        let sort = model.sort(in: window)
        guard filter == last.filter, hidden == last.hidden, sort == last.sort,
              model.scrollTarget == nil, last.target == nil,
              let cached = documentSummary,
              cached.key == DocumentSummaryKey(workspace: workspace, layout: layout, filter: filter, hidden: hidden)
        else { return nil }
        let context = model.sidebarRowContext(in: window, documents: cached.value)
        guard context == last.context else { return nil }
        let visibleSessionIDs = Set(localSessions.map(\.id))
        let nextTasks = model.unattachedControlPlaneTasks(in: workspace, visibleSessionIDs: visibleSessionIDs).map { task in
            SidebarListSnapshot.TaskRow(
                task: task,
                selected: window.selection == ControlPlaneSidebarProjection.selectionID(for: task.entityId),
                folder: task.folder.flatMap { layout.folder($0)?.id }
            )
        }
        guard nextTasks == last.tasks else { return nil }
        var updates: [(index: Int, session: Session)] = []
        for id in changed {
            guard let rawSession = model.session(withID: id) else { return nil }
            let session = overrides.isEmpty ? rawSession : model.presentedSession(rawSession)
            if let oldKind = foldedKinds[id], oldKind != .forSession(session) { return nil }
            guard let index = localIndex[id] else {
                // Outside this list (another workspace, or an archived member that
                // stayed archived). Only document links could reach into the list.
                if session.parent != nil || session.parentSessionID != nil { return nil }
                continue
            }
            let old = localSessions[index]
            if old == session { continue }
            let next = structure(of: session, layout: layout, filter: filter, sort: sort, expanded: context.expanded)
            guard !session.archived, next == lastStructure[index],
                  documentKey(session, matches: next.matches) == documentKeys[id],
                  // No row (collapsed group, filtered) is fine: same structure keeps it hidden.
                  (rowIndices[id] ?? []).allSatisfy({ $0 < entryIndexOfRow.count && entryIndexOfRow[$0] >= 0 })
            else { return nil }
            updates.append((index, session))
        }
        let creations = model.pendingTabPlacements(in: workspace, layout: context.layout).map {
            SidebarListSnapshot.Creation(id: $0.tab.id, title: $0.tab.title, selected: window.selection == $0.tab.id,
                folder: $0.tab.folder.flatMap { context.layout.folder($0)?.id }, before: $0.before)
        }
        guard creations == last.creations else { return nil }

        // Commit: nothing above mutated state.
        incrementalCount += 1
        journalRevision = model.sessionJournalRevision
        inventory = model.sidebarSessions
        guard !updates.isEmpty else {
            return previous
        }
        var rows = previous.rows
        var entries = previous.entries
        var changedEntries: [Int] = []
        for (index, session) in updates {
            localSessions[index] = session
            for row in rowIndices[session.id] ?? [] {
                rows[row] = rows[row].replacingNode(.session(session))
                rowCalculationCount += 1
                let snapshot = model.rowSnapshot(rows[row], in: window,
                    associatedCount: context.associatedCounts[session.id] ?? 0,
                    associatedExpanded: context.expandedDocuments.contains(session.id))
                rowCache[rows[row].id] = snapshot
                let entry = entryIndexOfRow[row]
                entries[entry] = .row(snapshot)
                changedEntries.append(entry)
            }
        }
        rowContext = context
        lastInput = Input(workspace: workspace, context: context, sessions: localSessions, hidden: hidden,
                          filter: filter, sort: sort, target: nil, creations: last.creations, tasks: last.tasks)
        guard !changedEntries.isEmpty else {
            // Only sessions without a visible row (collapsed group, filtered)
            // changed: the presentation is identical, publish nothing.
            return previous
        }
        derivationCount += 1
        contentRevision &+= 1
        let snapshot = SidebarListSnapshot(contentRevision: contentRevision,
            workspaceID: previous.workspaceID, rows: rows, entries: entries,
            placed: previous.placed, hasTemporaryRows: previous.hasTemporaryRows,
            scrollTarget: nil, sectionRevision: previous.sectionRevision,
            entriesRevision: previous.entriesRevision, changedEntries: changedEntries.sorted())
        lastSnapshot = snapshot
        return snapshot
    }

    func capture() -> SidebarListSnapshot {
        captureCount += 1
        let workspace = model.workspaceID(of: window)
        let nextMembers = model.workspaces[workspace]?.members ?? []
        if Self.incremental, let snapshot = incrementalCapture(workspace: workspace, members: nextMembers) {
            return snapshot
        }
        let journal = model.sessionJournalRevision
        // Array equality has a shared-storage fast path. Do not filter/copy the
        // full inventory again for unrelated application invalidations.
        let nextOverrides = model.sessionOperationFeedback.sessionOverrides
        if inventory != model.sidebarSessions || members != nextMembers || overrides != nextOverrides {
            inventory = model.sidebarSessions
            members = nextMembers
            overrides = nextOverrides
            localSessions = model.sidebarSessions.compactMap { session in
                guard !session.archived && nextMembers.contains(session.id) else { return nil }
                return nextOverrides.isEmpty ? session : model.presentedSession(session)
            }
        }
        let filter = model.filter(in: window)
        let summaryKey = DocumentSummaryKey(workspace: workspace, layout: model.layout(in: window), filter: filter,
                                            hidden: model.presentedHiddenSessionIDs)
        let summary = model.sidebarDocumentSummary(in: window)
        documentSummary = (summaryKey, summary)
        let context = model.sidebarRowContext(in: window, documents: summary)
        let visibleSessionIDs = Set(localSessions.map(\.id))
        let unattachedTasks: [SidebarListSnapshot.TaskRow] = filter.onlyWeb ? [] : model
            .unattachedControlPlaneTasks(in: workspace, visibleSessionIDs: visibleSessionIDs)
            .filter { task in
                guard !filter.text.isEmpty else { return true }
                let q = filter.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return q.isEmpty
                    || task.title.localizedCaseInsensitiveContains(q)
                    || task.prompt.localizedCaseInsensitiveContains(q)
                    || (task.waitingReason?.localizedCaseInsensitiveContains(q) ?? false)
            }
            .map { task in
                SidebarListSnapshot.TaskRow(
                    task: task,
                    selected: window.selection == ControlPlaneSidebarProjection.selectionID(for: task.entityId),
                    folder: task.folder.flatMap { context.layout.folder($0)?.id }
                )
            }
        let input = Input(workspace: workspace, context: context, sessions: localSessions,
                          hidden: model.presentedHiddenSessionIDs,
                          filter: filter, sort: model.sort(in: window), target: model.scrollTarget,
                          creations: model.pendingTabPlacements(in: workspace, layout: context.layout).map {
                            .init(id: $0.tab.id, title: $0.tab.title, selected: window.selection == $0.tab.id,
                                  folder: $0.tab.folder.flatMap { context.layout.folder($0)?.id },
                                  before: $0.before)
                          },
                          tasks: unattachedTasks)
        let sameFoldedKinds = foldedKinds.allSatisfy { id, kind in
            model.session(withID: id).flatMap(CollapsedAttention.Kind.forSession) == kind
        }
        if sameFoldedKinds, input == lastInput, let snapshot = lastSnapshot {
            journalRevision = journal
            return snapshot
        }
        derivationCount += 1
        let layout = context.layout
        let sessions = localSessions
        let sameMaterial = rowContext.map { context.hasSameMaterial(as: $0) } ?? false
        let structure = sessions.map { session in
            self.structure(of: session, layout: layout, filter: filter, sort: input.sort, expanded: context.expanded)
        }
        let reuseTree = sameMaterial && sameFoldedKinds && lastInput.map {
            $0.workspace == input.workspace && lastStructure == structure
                && (Self.projectsFolderRows || $0.sessions == input.sessions)
                && $0.hidden == input.hidden
                && $0.filter == input.filter && $0.sort == input.sort
                && $0.context.expanded == context.expanded
                && $0.context.expandedDocuments == context.expandedDocuments
                && $0.context.subagents == context.subagents
        } == true
        let placed: Set<String>
        var rows: [Tree.Row]
        /// Rows carried over unchanged from the previous capture (tree reuse).
        /// Their cached presentation was built from this exact row value, so the
        /// per-row deep comparison below can be skipped for them.
        var carried = false
        var replaced = Set<String>()
        if reuseTree, let previous = lastSnapshot {
            placed = previous.placed
            let current = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
            carried = Self.trustsCarriedRows
            rows = previous.rows.map { row in
                guard case let .session(old) = row.node, let session = current[old.id], session != old else { return row }
                replaced.insert(old.id)
                return row.replacingNode(.session(session))
            }
        } else {
            treeCalculationCount += 1
            let nodes = Tree.build(layout: layout, sessions: sessions, externals: [],
                                   sort: model.sort(in: window), filter: filter,
                                   documents: model.sidebarDocuments(in: window))
            foldedKinds.removeAll(keepingCapacity: true)
            rows = model.rows(of: nodes, in: window) { id, kind in
                self.foldedKinds.updateValue(kind, forKey: id)
            }
            placed = []
            // Flattening/sorting still consumes the complete business tree.
            // A displayed folder consumes only its own fields, not descendant
            // Session values that would invalidate every ancestor on churn.
            if Self.projectsFolderRows {
                rows = rows.map { row in
                    guard case let .folder(folder, _) = row.node else { return row }
                    return row.replacingNode(.folder(folder, children: []))
                }
            }
        }
        // The complete, filtered row projection owns the hierarchy geometry.
        // Row Views consume these values without looking up mutable sessions.
        if !reuseTree { rows = Tree.projectingSessionGuides(rows) }
        let firstTemporary = rows.firstIndex {
            // Temporary children stay inside their parent's visible subtree.
            // Only root rows can start the separate temporary section.
            guard $0.depth == 0 else { return false }
            if case let .session(session) = $0.node { return layout.isTemporary(session.id) }
            return false
        } ?? rows.endIndex
        if !sameMaterial { rowCache.removeAll(keepingCapacity: true) }
        let previousContext = rowContext
        rowContext = context
        let snapshots = rows.map { row -> SidebarRowSnapshot in
            if let cached = rowCache[row.id],
               carried ? !Self.isReplaced(row, replaced) : cached.row == row,
               let previousContext, !context.affects(row, comparedTo: previousContext) { return cached }
            rowCalculationCount += 1
            let associatedCount: Int?
            let associatedExpanded: Bool?
            if case let .session(session) = row.node {
                associatedCount = context.associatedCounts[session.id] ?? 0
                associatedExpanded = context.expandedDocuments.contains(session.id)
            } else {
                associatedCount = nil
                associatedExpanded = nil
            }
            let snapshot = model.rowSnapshot(row, in: window, associatedCount: associatedCount,
                associatedExpanded: associatedExpanded)
            rowCache[row.id] = snapshot
            return snapshot
        }
        if !reuseTree {
            let live = Set(rows.map(\.id))
            rowCache = rowCache.filter { live.contains($0.key) }
        }
        var entries = snapshots[..<firstTemporary].map(SidebarListSnapshot.Entry.row)
            + [.temporaryHeader] + snapshots[firstTemporary...].map(SidebarListSnapshot.Entry.row)
        // A local tab occupies its destination before any broker response. It
        // remains a presentation entry, never a fabricated session/tree node.
        // Insert oldest first. Tabs sharing a successor stay in request order.
        for var creation in input.creations {
            var insertion = entries.endIndex
            if let folder = creation.folder,
               let index = entries.firstIndex(where: { $0.id == "f:" + folder }),
               case let .row(parent) = entries[index] {
                creation.depth = parent.row.depth + 1
                creation.indent = parent.row.indent
                // Stop at the next sibling of the parent, past all expanded
                // descendants (including pending tabs in nested groups).
                insertion = entries[(index + 1)...].firstIndex {
                    switch $0 {
                    case let .row(row): row.row.depth < creation.depth
                    case let .creation(tab): tab.depth < creation.depth
                    case let .task(task): task.depth < creation.depth
                    case .temporaryHeader: true
                    }
                } ?? entries.endIndex
            }
            if let before = creation.before, let index = entries.firstIndex(where: { $0.id == before }) {
                insertion = index
            }
            entries.insert(.creation(creation), at: insertion)
        }
        // Unattached active Control Plane tasks sit right inside their bound folder
        // (or below the temporary header when unbound) until dispatched into a live session.
        for var taskRow in input.tasks.reversed() {
            if let folder = taskRow.folder,
               let index = entries.firstIndex(where: { $0.id == "f:" + folder }),
               case let .row(parent) = entries[index] {
                if context.layout.folder(folder)?.collapsed != true {
                    taskRow.depth = parent.row.depth + 1
                    taskRow.indent = parent.row.indent
                    entries.insert(.task(taskRow), at: index + 1)
                }
            } else {
                let header = entries.firstIndex { $0.id == "temporary-section" }!
                entries.insert(.task(taskRow), at: header + 1)
            }
        }
        let sameEntries = reuseTree && lastInput?.workspace == input.workspace
            && lastInput?.creations == input.creations
            && lastInput?.tasks == input.tasks
            && lastFirstTemporary == firstTemporary
        if !sameEntries { entriesRevision &+= 1 }
        lastFirstTemporary = firstTemporary
        contentRevision &+= 1
        // Incremental bookkeeping for the next capture.
        journalRevision = journal
        localIndex = Dictionary(localSessions.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        documentKeys = Dictionary(zip(localSessions, structure).map { ($0.id, documentKey($0, matches: $1.matches)) },
                                  uniquingKeysWith: { a, _ in a })
        var rowsBySession: [String: [Int]] = [:]
        for (index, row) in rows.enumerated() {
            if case let .session(session) = row.node { rowsBySession[session.id, default: []].append(index) }
        }
        rowIndices = rowsBySession
        var entryOfRow = Array(repeating: -1, count: rows.count)
        var rowCursor = 0
        for (index, entry) in entries.enumerated() {
            guard case .row = entry, rowCursor < rows.count else { continue }
            entryOfRow[rowCursor] = index
            rowCursor += 1
        }
        entryIndexOfRow = entryOfRow
        let snapshot = SidebarListSnapshot(contentRevision: contentRevision,
            workspaceID: model.workspaceID(of: window), rows: rows, entries: entries,
            placed: placed, hasTemporaryRows: firstTemporary != rows.endIndex || input.creations.contains { $0.folder == nil },
            scrollTarget: model.scrollTarget,
            entriesRevision: entriesRevision)
        lastInput = input
        lastStructure = structure
        lastSnapshot = snapshot
        return snapshot
    }
}
