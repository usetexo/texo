import AppKit
import UniformTypeIdentifiers

/// Keep AppKit's file-service handshake outside SwiftUI's button/update stack.
/// Capture the originating window before deferring; a later key window is unrelated.
@MainActor
final class AgentAttachmentPicker {
    private var request: UUID?
    private(set) var panel: NSOpenPanel?
    private let makePanel: () -> NSOpenPanel

    init(makePanel: @escaping () -> NSOpenPanel = { NSOpenPanel() }) {
        self.makePanel = makePanel
    }

    func show(in window: NSWindow?, supportsFiles: Bool, message: String,
              onSelect: @escaping @MainActor ([URL]) -> Void) {
        guard request == nil, let window, window.attachedSheet == nil else { return }
        let id = UUID()
        request = id
        RunLoop.main.perform(inModes: [.default]) { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, self.request == id else { return }
                guard let window, window.isVisible, window.attachedSheet == nil else {
                    self.request = nil
                    return
                }
                let panel = self.makePanel()
                // Initialization may run a nested loop. Cancellation or closing the
                // source window during that handshake must not reopen a stale picker.
                guard self.request == id else { return }
                guard window.isVisible, window.attachedSheet == nil else {
                    self.request = nil
                    return
                }
                self.panel = panel
                if !supportsFiles { panel.allowedContentTypes = [.image] }
                panel.allowsMultipleSelection = true
                panel.canChooseDirectories = false
                panel.message = message
                panel.beginSheetModal(for: window) { [weak self, weak panel] response in
                    guard let self, self.request == id else { return }
                    let urls = response == .OK ? panel?.urls : nil
                    self.panel = nil
                    self.request = nil
                    if let urls { onSelect(urls) }
                }
            }
        }
    }

    func cancel() {
        request = nil
        let previous = panel
        panel = nil
        previous?.cancel(nil)
    }
}
