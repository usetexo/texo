import Combine
import TexoCore
import Foundation

struct WorkspacePresentationIdentity: Hashable {
    let model: ObjectIdentifier
    let window: UUID
}

struct WelcomeSnapshot: Equatable {
    let recentSessions: [Session]
    let directory: String
    var showOnboarding: Bool = false
    var syncSignedIn: Bool = false
    var hasProjects: Bool = true
}

/// Native pane references stay at the View/coordinator boundary. They are never
/// imported into a business ViewModel or the scroll reducer.
struct WorkspaceRootSnapshot: Equatable {
    struct DirectoryPicker: Equatable {
        let owner: String
        let ownerName: String
        let machineName: String
        let remote: String
        let current: String
        let client: ObjectIdentifier
    }
    let hostID: UUID
    let pending: NativeReference<PendingSessionTab>?
    let selectedTask: ControlPlaneTask?
    let selectedTaskFolderName: String?
    let selectedTaskDirectory: String?
    let left: Session?
    let right: Session?
    let rightFraction: Double?
    let web: WebDeckSnapshot
    let terminals: TerminalDeckSnapshot
    let agents: AgentDeckSnapshot
    let welcome: WelcomeSnapshot
    let sessionConfirmation: WorkspaceModel.SessionConfirmation?
    let folderConfirmation: WorkspaceModel.FolderConfirmation?
    let directoryPicker: DirectoryPicker?
    let launch: ObjectIdentifier?
}

/// One native composition projection per window. Source invalidations do not
/// automatically reconstruct the root or re-layout the persistent pane decks.
@MainActor
final class WorkspaceRootCoordinator: ObservableObject {
    private let projection: PresentationProjection<WorkspaceRootSnapshot>
    private var forwarding: AnyCancellable?
    var snapshot: WorkspaceRootSnapshot { projection.value }

    init(model: WorkspaceModel, window: WindowState?) {
        projection = PresentationProjection {
            let host = window ?? model.activeWindow
            let left = model.leftSession(in: host)
            let selectedTask = model.selectedControlPlaneTask(in: host)
            let ws = model.workspaces[model.workspaceID(of: host)]
            let selectedTaskFolderName = selectedTask?.folder.flatMap { ws?.layout.folder($0)?.name }
            let selectedTaskDirectory: String? = selectedTask.flatMap { task in
                if let folderID = task.folder, let resolved = ws?.resolvedCwd(of: folderID) { return resolved }
                return ws?.defaultCwd()
            }
            let pick = model.remoteCwdPick.map {
                WorkspaceRootSnapshot.DirectoryPicker(owner: $0.owner.id, ownerName: $0.ownerName, machineName: model.remoteLabel($0.remote),
                    remote: $0.remote, current: $0.current, client: ObjectIdentifier($0.client))
            }
            return WorkspaceRootSnapshot(
                hostID: host.id,
                pending: host.selection.flatMap { model.pendingSessionTabs[$0] }
                    .flatMap { $0.workspace == model.workspaceID(of: host) ? NativeReference(value: $0) : nil },
                selectedTask: selectedTask,
                selectedTaskFolderName: selectedTaskFolderName,
                selectedTaskDirectory: selectedTaskDirectory,
                left: left, right: model.rightSession(in: host),
                rightFraction: model.rightColumnFraction(in: host),
                web: model.webDeckSnapshot(in: host), terminals: model.terminalDeckSnapshot(in: host),
                agents: model.agentDeckSnapshot(in: host),
                welcome: WelcomeSnapshot(recentSessions: left == nil ? model.recentSessions : [],
                    directory: left == nil ? model.localDirectory(for: model.focusedFolder(in: host), in: host) : "",
                    showOnboarding: left == nil && model.sessions.isEmpty && !model.settings.onboardingCompleted,
                    syncSignedIn: model.sync.account != nil,
                    hasProjects: model.hasProjects(in: model.workspaceID(of: host))),
                sessionConfirmation: model.sessionConfirmation,
                folderConfirmation: model.folderConfirmation, directoryPicker: pick,
                launch: host.agentLaunch.map(ObjectIdentifier.init))
        }
        projection.observe(model.compositionChanges.eraseToAnyPublisher())
        projection.observe((window ?? model.activeWindow).objectWillChange.eraseToAnyPublisher())
        forwarding = projection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

@MainActor
final class WorkspaceWindowViewModel: ObservableObject {
    struct Snapshot: Equatable {
        let workspaceID: String?
        let title: String
    }
    private let projection: PresentationProjection<Snapshot>
    private var forwarding: AnyCancellable?
    var snapshot: Snapshot { projection.value }

    init(model: WorkspaceModel, window: WindowState) {
        projection = PresentationProjection {
            Snapshot(workspaceID: window.workspaceID,
                     title: model.workspaces[model.workspaceID(of: window)]?.name ?? Build.productName)
        }
        projection.observe(model.compositionChanges.eraseToAnyPublisher())
        projection.observe(window.objectWillChange.eraseToAnyPublisher())
        forwarding = projection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}
