import AppKit
import SwiftUI

/// Native window capabilities belong to the View layer. WindowState only stores
/// presentation selection; it never owns responders, scroll views or window APIs.
@MainActor
final class WorkspaceWindowHost {
    private(set) weak var window: NSWindow?
    private var windowOwner: UUID?
    func bindWindow(_ window: NSWindow, owner: UUID) {
        windowOwner = owner
        self.window = window
    }
    func unbindWindow(owner: UUID) {
        guard windowOwner == owner else { return }
        windowOwner = nil
        window = nil
    }
    private var scrollOwner: UUID?
    private var readSidebarScroll: (() -> CGFloat)?

    var sidebarScrollY: CGFloat? { readSidebarScroll?() }
    func bindSidebarScroll(owner: UUID, read: @escaping () -> CGFloat) {
        scrollOwner = owner
        readSidebarScroll = read
    }
    func unbindSidebarScroll(owner: UUID) {
        guard scrollOwner == owner else { return }
        scrollOwner = nil
        readSidebarScroll = nil
    }
    func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class WorkspaceWindowCoordinator {
    private var hosts: [UUID: WorkspaceWindowHost] = [:]
    func host(for state: WindowState) -> WorkspaceWindowHost {
        if let host = hosts[state.id] { return host }
        let host = WorkspaceWindowHost()
        hosts[state.id] = host
        return host
    }
    func existingHost(for state: WindowState) -> WorkspaceWindowHost? { hosts[state.id] }
    func remove(_ state: WindowState) { hosts.removeValue(forKey: state.id) }
}


private struct WindowStateKey: EnvironmentKey {
    static let defaultValue: WindowState? = nil
}

extension EnvironmentValues {
    /// `windowState ?? model.activeWindow`.
    var windowState: WindowState? {
        get { self[WindowStateKey.self] }
        set { self[WindowStateKey.self] = newValue }
    }
}


///
struct WindowBinder: NSViewRepresentable {
    let model: WorkspaceModel
    let window: WindowState

    final class Probe: NSView {
        var model: WorkspaceModel?
        var state: WindowState?
        private var tokens: [NSObjectProtocol] = []
        private weak var boundHost: WorkspaceWindowHost?
        private let bindingOwner = UUID()

        func detach() {
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            boundHost?.unbindWindow(owner: bindingOwner)
            boundHost = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let nsWindow = window, let model, let state else { return }
            let host = model.windowCoordinator.host(for: state)
            host.bindWindow(nsWindow, owner: bindingOwner)
            boundHost = host
            if nsWindow.isKeyWindow { model.activate(state) }
            tokens.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: nsWindow, queue: .main
            ) { [weak model, weak state] _ in
                guard let model, let state else { return }
                MainActor.assumeIsolated { model.activate(state) }
            })
            tokens.append(NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: nsWindow, queue: .main
            ) { [weak model, weak state] _ in
                guard let model, let state else { return }
                MainActor.assumeIsolated { model.unregister(state) }
            })
        }

    }

    func makeNSView(context _: NSViewRepresentableContext<Self>) -> Probe {
        let probe = Probe()
        probe.model = model
        probe.state = window
        return probe
    }

    static func dismantleNSView(_ probe: Probe, coordinator: ()) { probe.detach() }

    func updateNSView(_ probe: Probe, context _: NSViewRepresentableContext<Self>) {
        probe.model = model
        probe.state = window
    }
}
