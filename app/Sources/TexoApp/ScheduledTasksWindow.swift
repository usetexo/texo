import AppKit
import Combine
import TexoCore

/// A single task manager, reached directly from each workspace's sidebar.
@MainActor
enum ScheduledTasksWindow {
    private static var controller: ScheduledTasksWindowController?

    @discardableResult
    static func show(model: WorkspaceModel, from source: WindowState) -> NSWindow {
        if controller == nil { controller = ScheduledTasksWindowController(model: model, source: source) }
        controller!.present(from: source)
        return controller!.window!
    }
}

@MainActor
private final class ScheduledTasksWindowController: NSWindowController, NSWindowDelegate {
    private let model: WorkspaceModel
    private let context: ScheduledTasksContextViewModel

    init(model: WorkspaceModel, source: WindowState) {
        self.model = model
        context = ScheduledTasksContextViewModel(model: model, source: source)
        let window = ToolWindow.make(title: L10n.tr("Scheduled Tasks"), size: NSSize(width: 480, height: 600),
            minSize: NSSize(width: 420, height: 420))
        super.init(window: window)
        window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present(from source: WindowState) {
        context.retarget(model: model, source: source)
        if let window, window.contentViewController == nil {
            // The window owns its size, including when its polling page is
            // detached and installed again after closing.
            let frame = window.frame
            window.contentViewController = ScheduledTasksViewController(
                model: model, context: context, presentation: model.scheduledTasksPresentation)
            window.setFrame(frame, display: false)
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        // Detach the page so a closed manager does not keep polling. Drafts and errors
        // remain in the shared presentation and are restored when opened again.
        if let window {
            let frame = window.frame
            window.contentViewController = nil
            window.setFrame(frame, display: false)
        }
    }
}

struct ScheduledTasksContextSnapshot: Equatable {
    let workspaces: [ScheduleWorkspaceChoice]
    let workspace: String
    let workspaceName: String
    let cwd: String

    @MainActor static func capture(model: WorkspaceModel, source: WindowState) -> Self {
        let id = model.workspaceID(of: source)
        let workspace = model.workspaces.workspace(id)
        return Self(workspaces: model.workspaces.list.map { .init(id: $0.id, name: $0.name) },
            workspace: id, workspaceName: workspace?.name ?? "Current Workspace",
            cwd: workspace?.defaultCwd() ?? NSHomeDirectory())
    }
}

@MainActor
final class ScheduledTasksContextViewModel: ObservableObject {
    private var projection: PresentationProjection<ScheduledTasksContextSnapshot>
    private var forwarding: AnyCancellable?
    var snapshot: ScheduledTasksContextSnapshot { projection.value }

    init(model: WorkspaceModel, source: WindowState) {
        projection = Self.project(model: model, source: source)
        forwardChanges()
    }
    func retarget(model: WorkspaceModel, source: WindowState) {
        forwarding = nil
        projection = Self.project(model: model, source: source)
        forwardChanges()
        objectWillChange.send()
    }
    private func forwardChanges() {
        forwarding = projection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    private static func project(model: WorkspaceModel, source: WindowState)
        -> PresentationProjection<ScheduledTasksContextSnapshot> {
        let projection = PresentationProjection { ScheduledTasksContextSnapshot.capture(model: model, source: source) }
        projection.observe(model.$workspaces.map { _ in () }.eraseToAnyPublisher())
        projection.observe(source.objectWillChange.eraseToAnyPublisher())
        return projection
    }
}
