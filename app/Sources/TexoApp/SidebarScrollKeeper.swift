import AppKit
import SwiftUI

///
///
///
struct SidebarScrollKeeper: NSViewRepresentable {
    let model: WorkspaceModel
    let window: WindowState
    let workspace: String

    func makeCoordinator() -> Keeper { Keeper(model: model, window: window, workspace: workspace) }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSView {
        let view = Probe()
        let keeper = context.coordinator
        DispatchQueue.main.async { keeper.adopt(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: NSViewRepresentableContext<Self>) {
        context.coordinator.adopt(from: nsView)
        context.coordinator.moved(to: workspace)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Keeper) {
        coordinator.stop()
    }

    private final class Probe: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Keeper {
        private let model: WorkspaceModel
        private let window: WindowState
        private let host: WorkspaceWindowHost
        private var workspace: String
        private weak var scroller: NSScrollView?
        private var restoring: Task<Void, Never>?
        private var token: NSObjectProtocol?
        private let scrollOwner = UUID()

        init(model: WorkspaceModel, window: WindowState, workspace: String) {
            self.model = model
            self.window = window
            self.host = model.windowCoordinator.host(for: window)
            self.workspace = workspace
        }

        func adopt(from view: NSView) {
            guard let found = view.enclosingScrollView, found !== scroller else { return }
            scroller = found
            host.bindSidebarScroll(owner: scrollOwner) { [weak found] in
                found?.contentView.bounds.origin.y ?? 0
            }
            token = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification, object: found, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.restoring?.cancel() }
            }
        }

        func stop() {
            restoring?.cancel()
            token.map(NotificationCenter.default.removeObserver)
            token = nil
            host.unbindSidebarScroll(owner: scrollOwner)
            scroller = nil
        }

        ///
        func moved(to id: String) {
            guard id != workspace else { return }
            workspace = id
            guard let target = model.sidebarScroll(of: id) else { return }
            guard model.scrollTarget == nil else { return }
            restore(to: target)
        }

        ///
        ///
        ///
        private func restore(to y: CGFloat) {
            restoring?.cancel()
            apply(y)
            beforeNextCommit { [weak self] in
                guard let self, let scroller = self.scroller else { return }
                scroller.layoutSubtreeIfNeeded()
                let landed = self.apply(y)
                if ProcessInfo.processInfo.environment["TEXO_SCROLL_TRACE"] != nil {
                    let doc = scroller.documentView?.frame.height ?? 0
                    FileHandle.standardError.write(
                        Data("[keeper] 提交前落在 \(Int(landed))（文档 \(Int(doc))）\n".utf8))
                }
            }
            restoring = Task { @MainActor [weak self] in
                var hits = 0
                for _ in 0..<24 {
                    try? await Task.sleep(nanoseconds: 16_000_000)
                    guard !Task.isCancelled, let self else { return }
                    guard self.model.scrollTarget == nil else { return }
                    hits = self.apply(y) >= y ? hits + 1 : 0
                    if hits >= 2 { return }
                }
            }
        }

        ///
        private func beforeNextCommit(_ work: @escaping () -> Void) {
            var observer: CFRunLoopObserver?
            observer = CFRunLoopObserverCreateWithHandler(
                nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 0
            ) { _, _ in
                if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                MainActor.assumeIsolated { work() }
            }
            guard let observer else { return }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }

        @discardableResult
        private func apply(_ y: CGFloat) -> CGFloat {
            guard let scroller else { return 0 }
            let reach = max(
                0, (scroller.documentView?.frame.height ?? 0) - scroller.contentView.bounds.height
            )
            let landed = min(y, reach)
            scroller.contentView.scroll(to: NSPoint(x: 0, y: landed))
            scroller.reflectScrolledClipView(scroller.contentView)
            return landed
        }
    }
}
