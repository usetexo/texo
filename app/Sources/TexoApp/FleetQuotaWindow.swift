import AppKit

///
///
@MainActor
enum FleetQuotaWindow {
    private static var controller: FleetQuotaWindowController?

    static func show(model: WorkspaceModel) {
        if controller == nil { controller = FleetQuotaWindowController(model: model) }
        controller?.present()
    }
}

@MainActor
private final class FleetQuotaWindowController: NSWindowController, NSWindowDelegate {
    private let model: WorkspaceModel

    init(model: WorkspaceModel) {
        self.model = model
        let window = ToolWindow.make(title: "Machines and Quotas", size: NSSize(width: 480, height: 600),
            minSize: NSSize(width: 420, height: 420))
        super.init(window: window)
        window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present() {
        if let window, window.contentViewController == nil {
            let frame = window.frame
            window.contentViewController = FleetQuotaViewController(workspace: model)
            window.setFrame(frame, display: false)
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window else { return }
        let frame = window.frame
        window.contentViewController = nil
        window.setFrame(frame, display: false)
    }
}
