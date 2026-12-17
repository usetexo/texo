import AppKit
import SwiftUI

/// One AppKit control owns both title and enabled state across hosted row reuse.
struct TranscriptHistoryButton: NSViewRepresentable {
    let loading: Bool
    let error: String?
    let color: Color
    let activate: () -> Void

    func makeNSView(context: NSViewRepresentableContext<Self>) -> Control { Control() }

    func updateNSView(_ button: Control, context: NSViewRepresentableContext<Self>) {
        button.title = loading ? "Loading…" : error == nil ? "Load Earlier Messages" : "Failed to load; click to retry"
        button.isEnabled = !loading && context.environment.isEnabled
        button.contentTintColor = NSColor(color)
        button.toolTip = error ?? "Scroll up to load earlier messages, or click to load"
        button.activate = activate
    }

    final class Control: NSButton {
        var activate: (() -> Void)?
        init() {
            super.init(frame: .zero)
            identifier = .init("agent-load-earlier")
            setAccessibilityIdentifier("agent-load-earlier")
            isBordered = false
            setButtonType(.momentaryPushIn)
            font = .systemFont(ofSize: MacType.secondary)
            alignment = .center
            target = self
            action = #selector(loadEarlier)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func loadEarlier() { if isEnabled { activate?() } }
    }
}
