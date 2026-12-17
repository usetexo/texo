import AppKit
import GhosttyTerminal

/// Keep the same Ghostty surface mounted as the session changes foreground jobs.
@MainActor
final class ShellCommandTerminalHost: NSView {
    let terminalView = TerminalView(frame: .zero)

    init() {
        super.init(frame: .zero)
        addSubview(terminalView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        terminalView.frame = bounds
    }
}
