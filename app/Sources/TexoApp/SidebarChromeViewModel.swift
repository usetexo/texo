import Combine
import TexoCore
import Foundation

struct SidebarChromeSnapshot: Equatable {
    let inbox: InboxCounts
    let elsewhere: Int
    let topBar: SidebarTopBarSnapshot
    let controls: SidebarControlsSnapshot
    let workspaces: WorkspaceBarSnapshot
    let restorable: Int
    let isTagging: Bool
    let tagColors: [String: String]
}

@MainActor
final class SidebarChromeViewModel: ObservableObject {
    private let projection: PresentationProjection<SidebarChromeSnapshot>
    private var forwarding: AnyCancellable?
    private let source: SidebarChromeSource
    var snapshot: SidebarChromeSnapshot { projection.value }
    var derivationCount: Int { source.derivationCount }
    var captureCount: Int { source.captureCount }
    init(model: WorkspaceModel, window: WindowState) {
        let source = SidebarChromeSource(model: model, window: window)
        self.source = source
        projection = PresentationProjection { source.capture() }
        projection.observe(model.sidebarChromeChanges.eraseToAnyPublisher())
        projection.observe(window.objectWillChange.eraseToAnyPublisher())
        forwarding = projection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

@MainActor
private final class SidebarChromeSource {
    private struct Window: Equatable {
        let id: UUID
        let workspace: String?
    }
    private struct Input: Equatable {
        let workspaces: Workspaces
        let hidden: Set<String>
        let attention: Attention
        let workspace: String
        let windows: [Window]
        let filter: SessionFilter
        let sort: SortMode
        let renaming: String?
        let search: Int
        let isTagging: Bool
    }
    private let model: WorkspaceModel
    private let window: WindowState
    private var input: Input?
    private var value: SidebarChromeSnapshot?
    /// The only session facts this chrome derives from (counts, inbox,
    /// restorable). In-place updates that keep them equal reuse the value.
    private struct SessionKey: Equatable {
        let archived: Bool, agentSession: Bool, attention: Bool, dead: Bool, hasAgent: Bool
        /// Inbox priority can be inherited from the parent session.
        let parent: String?
        init(_ session: Session) {
            parent = session.parentSessionID
            archived = session.archived
            agentSession = session.isAgentSession
            attention = AttentionQueue.kind(of: session.state) != nil
            dead = session.isDead
            hasAgent = session.agent != nil
        }
    }
    private var sessionKeys: [String: SessionKey] = [:]
    private var journalRevision: UInt64?
    private(set) var reuseCount = 0
    private(set) var derivationCount = 0
    private(set) var captureCount = 0

    init(model: WorkspaceModel, window: WindowState) { self.model = model; self.window = window }
    func capture() -> SidebarChromeSnapshot {
        captureCount += 1
        let journal = model.sessionJournalRevision
        let next = Input(workspaces: model.workspaces,
            hidden: model.presentedHiddenSessionIDs, attention: model.attention,
            workspace: model.workspaceID(of: window),
            windows: model.windows.map { Window(id: $0.id, workspace: $0.workspaceID) },
            filter: model.filter(in: window), sort: model.sort(in: window), renaming: model.renamingWorkspace,
            search: model.searchFocusRequests,
            isTagging: model.taggingSession != nil && model.taggingWindowID == window.id)
        if next == input, let value, let since = journalRevision,
           let changed = model.changedSessionIDs(since: since),
           changed.allSatisfy({ id in
               guard let known = sessionKeys[id], let session = model.session(withID: id) else { return false }
               return SessionKey(session) == known
           }) {
            if !changed.isEmpty { reuseCount += 1 }
            journalRevision = journal
            return value
        }
        derivationCount += 1
        let counts = model.inboxCounts
        let elsewhere = next.workspaces.list.reduce(0) { total, workspace in
            total + (workspace.id == next.workspace ? 0 : counts[workspace.id]?.total ?? 0)
        }
        let snapshot = SidebarChromeSnapshot(inbox: counts[next.workspace] ?? InboxCounts(),
            elsewhere: elsewhere, topBar: model.topBarSnapshot(in: window),
            controls: model.controlsSnapshot(in: window), workspaces: model.workspaceBarSnapshot(in: window, summaries: counts),
            restorable: model.sessions(in: window).count { !$0.archived && $0.isDead && $0.agent != nil },
            isTagging: next.isTagging, tagColors: model.layout(in: window).tagColors ?? [:])
        input = next; value = snapshot
        journalRevision = journal
        sessionKeys = Dictionary(model.sessions.map { ($0.id, SessionKey($0)) }, uniquingKeysWith: { a, _ in a })
        return snapshot
    }
}
