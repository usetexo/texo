import AppKit
import SwiftUI
import TexoCore

///
@MainActor
final class AttentionInboxPanelController: NSObject, NSWindowDelegate {
    private var panel: InboxPanel?

    var isShown: Bool { panel != nil }

    func toggle(model: WorkspaceModel) {
        if panel != nil { dismiss() } else { show(model: model) }
    }

    func show(model: WorkspaceModel) {
        dismiss()
        let parent = NSApp.keyWindow.flatMap { $0 is NSPanel ? $0.parent : $0 } ?? NSApp.mainWindow
        let content = AttentionInboxView(model: model) { [weak self] in self?.dismiss() }
            .modifier(AttentionInboxPanelChrome())
        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        let panel = InboxPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: max(size.width, 360), height: size.height)),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.dismiss() }
        panel.contentView = host
        panel.setAccessibilityTitle("Waiting on Me")
        self.panel = panel
        place(panel, over: parent)
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        guard let panel else { return }
        self.panel = nil
        panel.delegate = nil
        let parent = panel.parent
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        parent?.makeKeyAndOrderFront(nil)
    }

    private func place(_ panel: NSPanel, over parent: NSWindow?) {
        guard let parent else { panel.center(); return }
        let frame = parent.frame
        let size = panel.frame.size
        var origin = NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - 96 - size.height)
        if let screen = parent.screen?.visibleFrame {
            origin.x = min(max(origin.x, screen.minX + 8), screen.maxX - size.width - 8)
            origin.y = min(max(origin.y, screen.minY + 8), screen.maxY - size.height - 8)
        }
        panel.setFrameOrigin(origin)
        parent.addChildWindow(panel, ordered: .above)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === panel else { return }
        dismiss()
    }
}

private final class InboxPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

private struct AttentionInboxPanelChrome: ViewModifier {
    func body(content: Content) -> some View {
        let radius = CGFloat(DesignTokens.Radius.large)
        if MacShell.glass {
            content
                .background(MacGlassBackground(radius: radius))
                .clipShape(RoundedRectangle(cornerRadius: radius))
        } else {
            content
                .background(AppTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: radius))
                .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(AppTheme.hairline, lineWidth: 1))
        }
    }
}
