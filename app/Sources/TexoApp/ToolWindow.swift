import AppKit
import SwiftUI

///
final class ToolWindow: NSWindow {
    static func make(title: String, size: NSSize, minSize: NSSize) -> ToolWindow {
        let window = ToolWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.minSize = minSize
        window.isReleasedWhenClosed = false
        applyChrome(to: window)
        window.center()
        return window
    }

    static func applyChrome(to window: NSWindow) {
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(AppTheme.toolCanvas)
        window.titlebarSeparatorStyle = .line
        window.collectionBehavior.insert(.fullScreenNone)
        window.collectionBehavior.remove(.fullScreenPrimary)
    }

    override func cancelOperation(_ sender: Any?) {
        guard attachedSheet == nil else { return }
        performClose(sender)
    }
}
