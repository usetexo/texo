import AppKit
import TexoCore

@MainActor
final class OmnibarCreationRow: NSView {
    private let main = NativeCustomButton(frame: .zero)
    private let terminal = NativeCustomButton(frame: .zero)
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var selected = false
    private var compact = false
    private var highlightTerminal = false
    private var muted = false
    private var choice: Omnibar.Creation?

    override init(frame: NSRect) {
        super.init(frame: frame)
        NotificationCenter.default.addObserver(self, selector: #selector(agentIconsChanged),
                                               name: AgentIconStore.changed, object: nil)
        main.lineBreakMode = .byTruncatingTail
        terminal.titleText = "TUI"
        terminal.titleFont = .systemFont(ofSize: MacType.secondary)
        terminal.iconImage = NativePanePalette.symbol("terminal", size: MacType.secondary)
        terminal.horizontalPadding = MacSpace.x10
        terminal.spacing = MacSpace.x6
        terminal.hoverTitleColor = NativePanePalette.text
        addSubview(main)
        addSubview(terminal)
    }

    @objc private func agentIconsChanged() {
        main.iconImage = choice?.icon.image
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(choice: Omnibar.Creation, compact: Bool, selected: Bool,
                   emphasizeTUI: Bool, enabled: Bool, muted: Bool = false, help: String, tuiHelp: String?,
                   create: @escaping (Omnibar.Creation) -> Void) {
        let tui = choice.tui
        main.onTap = { create(choice) }
        terminal.onTap = tui.map { alternative in { create(alternative) } }
        let highlight = emphasizeTUI && tui != nil && enabled
        let changed = self.choice != choice || self.compact != compact
        guard changed || self.selected != selected || main.isEnabled != enabled
                || highlightTerminal != highlight || self.muted != muted else { return }
        if changed {
            self.choice = choice
            self.compact = compact
            main.horizontalPadding = MacSpace.x10
            main.iconImage = choice.icon.image
            main.spacing = compact ? MacSpace.x8 : max(MacSpace.x2, MacSpace.x24 - ceil(main.iconImage?.size.width ?? 0))
            main.titleText = L10n.tr(compact && choice == .openTextFile ? "Open File…" : choice.name)
            main.titleFont = .systemFont(ofSize: compact ? MacType.secondary : MacType.list)
            main.accessibilityCustomLabel = choice == .web ? L10n.tr("Enter a web address") : L10n.tr(choice.name)
            main.setAccessibilityIdentifier("omnibar-create-\(choice.name)")
            terminal.isHidden = tui == nil
            if let tui {
                terminal.accessibilityCustomLabel = tui.name
                terminal.setAccessibilityIdentifier("omnibar-create-\(tui.name)")
                terminal.toolTip = tuiHelp.map { "\($0) (⇧↵)" }
            }
        }
        self.selected = selected
        highlightTerminal = highlight
        self.muted = muted
        main.alphaValue = muted ? 0.45 : 1
        terminal.alphaValue = muted ? 0.45 : 1
        main.toolTip = L10n.tr(muted ? "Not installed on this machine" : help)
        main.isEnabled = enabled
        terminal.isEnabled = enabled
        main.trailingIconImage = selected && !highlight && !compact
            ? NativePanePalette.symbol("return", size: MacType.secondary, color: NativePanePalette.mutedText) : nil
        updateTint()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        var width = bounds.width
        if !terminal.isHidden {
            let buttonWidth = terminal.fittingWidth()
            width = max(0, width - buttonWidth - MacSpace.x4)
            terminal.frame = NSRect(x: width, y: (bounds.height - MacControl.regular) / 2,
                                    width: buttonWidth, height: MacControl.regular)
        }
        main.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        if compact {
            main.horizontalPadding = max(MacSpace.x4, main.horizontalPadding + (width - main.fittingWidth()) / 2)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; updateTint() }
    override func mouseExited(with event: NSEvent) { hovered = false; updateTint() }

    private func updateTint() {
        let hover = hovered && main.isEnabled
        let emphasis = selected ? NativePanePalette.surfaceHover : NSColor(AppTheme.surfaceSelected)
        terminal.hoverFill = emphasis
        terminal.normalFill = highlightTerminal || hover ? emphasis : .clear
        terminal.titleColor = highlightTerminal || hover ? NativePanePalette.text : NativePanePalette.mutedText
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard selected || (hovered && main.isEnabled) else { return }
        (selected ? NSColor(AppTheme.surfaceSelected) : NativePanePalette.surfaceHover).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: MacRadius.medium, yRadius: MacRadius.medium).fill()
    }
}
