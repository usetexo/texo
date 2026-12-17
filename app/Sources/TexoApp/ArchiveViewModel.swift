import Combine
import TexoCore
import Foundation

struct ArchiveSnapshot: Equatable {
    let sessions: [Session]
    let ids: [String]
    let workspaceNames: [String: String]
    let notes: [String: String]
    let documents: [String: [AgentDocument]]
    let connected: Bool
    let connectedSources: Set<String>
    let pending: Set<String>
}

@MainActor
final class ArchiveViewModel: ObservableObject {
    private let source: ArchiveSource
    private let projection: PresentationProjection<ArchiveSnapshot>
    private var forwarding: AnyCancellable?
    var snapshot: ArchiveSnapshot { projection.value }
    var derivationCount: Int { source.derivationCount }

    init(model: WorkspaceModel) {
        let source = ArchiveSource(model: model)
        self.source = source
        projection = PresentationProjection { source.capture() }
        projection.observe(model.objectWillChange.eraseToAnyPublisher())
        projection.observe(model.compositionChanges.eraseToAnyPublisher())
        forwarding = projection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func refreshForProbe() { projection.refresh() }
}

@MainActor
private final class ArchiveSource {
    private struct Input: Equatable {
        let revision: Int
        let hidden: Set<String>
        let names: [String: String]
        let documents: [String: [AgentDocument]]
        let connected: Bool
        let connectedSources: Set<String>
        let pending: Set<String>
    }
    private let model: WorkspaceModel
    private var input: Input?
    private var value: ArchiveSnapshot?
    private(set) var derivationCount = 0

    init(model: WorkspaceModel) { self.model = model }

    func capture() -> ArchiveSnapshot {
        // Key the cache by sparse document links. Sorting the archive and
        // materializing empty document arrays belong on the cache miss path.
        let ids = model.archivedSessionIDs
        let hidden = Set(model.presentedHiddenSessionIDs.filter { ids.contains($0) })
        let links = model.agentDocumentsBySession().filter { ids.contains($0.key) && !hidden.contains($0.key) }
        let next = Input(revision: model.archiveInventoryRevision, hidden: hidden,
            names: Dictionary(uniqueKeysWithValues: model.workspaces.list.map { ($0.id, $0.name) }),
            documents: links, connected: model.brokerLink.isConnected,
            connectedSources: model.archiveConnectedSources, pending: model.pendingRemoteArchiveIDs)
        if next == input, let value { return value }
        derivationCount += 1
        let sessions = model.archivedSessions
        let documents = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, links[$0.id] ?? []) })
        let snapshot = ArchiveSnapshot(sessions: sessions, ids: sessions.map(\.id),
            workspaceNames: Dictionary(uniqueKeysWithValues: sessions.compactMap { session in
                model.archivedWorkspaceName(session.id).map { (session.id, $0) }
            }),
            notes: Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, model.archivedNoteText($0.id)) }),
            documents: documents, connected: next.connected,
            connectedSources: next.connectedSources, pending: next.pending)
        input = next
        value = snapshot
        return snapshot
    }
}
