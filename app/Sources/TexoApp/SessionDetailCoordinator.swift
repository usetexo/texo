import Combine
import TexoCore

/// Identity comparison for native resources. Content changes remain subscribed
/// within the owning pane, not at the workspace composition boundary.
struct NativeReference<Value: AnyObject>: Equatable {
    let value: Value
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.value === rhs.value }
}

struct SessionDetailSnapshot: Equatable {
    let session: Session
    let execution: SupervisionExecution?
    let loopTask: ScheduledTaskRow?
    let controlPlaneTask: ControlPlaneTask?
    let browser: NativeReference<FileBrowser>?
    let stream: NativeReference<AgentStreamModel>?
    let diff: NativeReference<DiffModel>?
    let file: FileChange?
    let opened: WorkspaceModel.OpenedChange?
    let openedSubagent: WorkspaceModel.OpenedSubagent?
    let subagentTask: AgentBackgroundTask?
    let focusedColumn: WorkspaceModel.PaneColumn
    let inAgentDeck: Bool
    let hasTerminal: Bool
    let offline: Bool
    let restarting: Bool
    let remoteLabels: [String: String]
    let documents: [AgentDocument]
    let historyAccess: AgentHistoryAccess?
    let tuiViewRequest: String?
    let tuiViewMode: TUIViewMode?
    let splitOpen: Bool
}

@MainActor
final class SessionDetailCoordinator: ObservableObject {
    private let projection: PresentationProjection<SessionDetailSnapshot>
    private var forwarding: AnyCancellable?
    var snapshot: SessionDetailSnapshot { projection.value }

    init(model: WorkspaceModel, window: WindowState, session seed: Session) {
        projection = PresentationProjection {
            let session = model.presentedSession(model.session(withID: seed.id) ?? seed)
            let opened = model.openedChange.flatMap { $0.session == session.id ? $0 : nil }
            let openedSubagent = model.openedSubagent.flatMap { $0.session == session.id ? $0 : nil }
            let subagentTask = openedSubagent.flatMap { model.subagentTask(for: $0) }
            let diff = opened.flatMap { model.diff(forCwd: $0.directory, on: model.originOfSession($0.session)) }
            let execution = model.paneExecution(for: session, in: window)
            let runtime = execution?.session ?? session
            let loopTask = model.loopTask(for: session.id)
            let controlPlaneTask = model.controlPlaneTask(for: session.id)
            return SessionDetailSnapshot(session: session, execution: execution, loopTask: loopTask,
                controlPlaneTask: controlPlaneTask,
                browser: model.browser(for: session).map(NativeReference.init),
                stream: model.agentStreamModel(for: runtime).map(NativeReference.init),
                diff: diff.map(NativeReference.init), file: opened.flatMap { model.file(of: $0) }, opened: opened,
                openedSubagent: openedSubagent, subagentTask: subagentTask,
                focusedColumn: window.focusedColumn,
                inAgentDeck: model.liveAgentPanes(in: window).contains { $0.session.id == runtime.id },
                hasTerminal: model.pane(for: runtime) != nil,
                offline: model.isRemoteOffline(runtime), restarting: model.isRestarting(runtime),
                remoteLabels: model.remoteLabels, documents: model.agentDocuments(for: session.id),
                historyAccess: model.agentHistoryAccess(for: session),
                tuiViewRequest: model.tuiViewRequest(for: session, in: window),
                tuiViewMode: session.offersTUIView ? model.tuiViewMode(of: session.id, in: window) : nil,
                splitOpen: model.rightSession(in: window) != nil)
        }
        projection.observe(model.compositionChanges.eraseToAnyPublisher())
        projection.observe(window.objectWillChange.eraseToAnyPublisher())
        forwarding = projection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}
