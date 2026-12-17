import AppKit
import TexoCore

@MainActor
final class NativeInboxButton: NSButton {
    var open: (() -> Void)?
    private let tasksButton: NSButton? = BuildEdition.current.showsTasksAndApprovals ? NSButton() : nil
    private struct Content: Equatable {
        let counts: InboxCounts
        let elsewhere: Int
        let centered: Bool
        let floating: Bool
    }
    private var content: Content?
    private var titleLine = NSAttributedString()
    private var priorities = NSAttributedString()
    private var hint = NSAttributedString()
    private var tray: NSImage?
    private var badgeText = NSAttributedString()
    private var badgeSize = NSSize.zero
    private var titleSize = NSSize.zero
    private var prioritySize = NSSize.zero
    private var hintSize = NSSize.zero

    /// Same 32-point pitch as the session rows below it (design spec v2.5).
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: SidebarNativeMetrics.row + 1) }
    override init(frame: NSRect) {
        super.init(frame: frame)
        if let tasksButton {
            tasksButton.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: "Tasks and Approvals")
            tasksButton.isBordered = false; tasksButton.toolTip = "Tasks and Approvals"
            tasksButton.target = self; tasksButton.action = #selector(openControlPlane)
            tasksButton.setAccessibilityIdentifier("control-plane-open")
            addSubview(tasksButton)
        }
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        isBordered = false
        title = ""
        target = self
        action = #selector(activate)
        setAccessibilityIdentifier("attention-inbox")
        setContentHuggingPriority(.required, for: .vertical)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func activate() { open?() }
    @objc private func openControlPlane() { WorkspaceApplicationDelegate.workspace?.openControlPlane() }
    override func layout() {
        super.layout()
        tasksButton?.frame = NSRect(x: max(0, bounds.width - 28), y: (bounds.height - 26) / 2, width: 26, height: 26)
    }

    func configure(counts: InboxCounts, elsewhere: Int, centered: Bool, floating: Bool) {
        let next = Content(counts: counts, elsewhere: elsewhere, centered: centered, floating: floating)
        guard content != next else { return }
        content = next
        rebuild()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuild()
    }

    private func rebuild() {
        guard let content else { return }
        let counts = content.counts
        let color = counts.high > 0 ? SidebarInk.priorityHigh : (counts.total > 0 ? SidebarInk.stateWaiting : SidebarInk.muted)
        tray = NSImage(systemSymbolName: counts.high > 0 ? "tray.fill" : "tray", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [color]))
        titleLine = NSAttributedString(string: "Waiting on Me", attributes: [.foregroundColor: SidebarInk.text,
            .font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.list)])
        let badges = NSMutableAttributedString()
        let font = NSFont.monospacedDigitSystemFont(ofSize: DesignTokens.TypeScale.footnote, weight: .semibold)
        for (label, n, tint) in [("High", counts.high, SidebarInk.priorityHigh), ("Medium", counts.normal, SidebarInk.priorityNormal),
                                 ("Low", counts.low, SidebarInk.priorityLow)] where n > 0 {
            badges.append(NSAttributedString(string: label + Self.count(n) + " ", attributes: [.font: font, .foregroundColor: tint]))
        }
        priorities = badges
        hint = NSAttributedString(string: [content.elsewhere > 0 ? L10n.tr("Elsewhere: %lld", content.elsewhere) : "", counts.total > 0 ? "⌘J" : ""]
            .filter { !$0.isEmpty }.joined(separator: " "), attributes: [.font: font, .foregroundColor: SidebarInk.muted])
        badgeText = NSAttributedString(string: Self.count(counts.total), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: DesignTokens.TypeScale.footnote, weight: .bold),
            .foregroundColor: SidebarInk.sidebar])
        badgeSize = badgeText.size()
        titleSize = titleLine.size()
        prioritySize = priorities.size()
        hintSize = hint.size()
        setAccessibilityLabel(L10n.tr("Waiting for me: %lld, high: %lld, medium: %lld, low: %lld", counts.total, counts.high, counts.normal, counts.low))
        needsDisplay = true
    }

    private static func count(_ value: Int) -> String { value > 99 ? "99+" : String(value) }

    var badgeWidth: CGFloat { max(14, badgeSize.width + DesignTokens.Space.tight) }

    var titleOffset: CGFloat {
        // Text starts where every sidebar row's text starts: 16-point icon + 8.
        guard let content, content.counts.total > 0 else { return 24 }
        // The badge sits on the tray's top-right corner; only a wide count ("99+")
        // pushes the text right.
        return max(24, DesignTokens.Space.small + badgeWidth + 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        let bounds = NSRect(x: 0, y: 0, width: max(0, self.bounds.width - 30), height: self.bounds.height)
        let pad = DesignTokens.Space.small
        let available = bounds.width - 2 * pad
        let mainWidth = titleOffset + titleSize.width
        let showHint = mainWidth + prioritySize.width + hintSize.width + 3 * pad <= available
        let trailingWidth = prioritySize.width + (showHint ? hintSize.width : 0)
        let x = content.centered ? max(pad, (bounds.width - mainWidth - trailingWidth - pad) / 2) : DesignTokens.Space.regular
        if content.floating || isHighlighted {
            (isHighlighted ? SidebarInk.surfaceSelected : NSColor(AppTheme.surface)).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: DesignTokens.Radius.medium, yRadius: DesignTokens.Radius.medium).fill()
        }
        tray?.draw(in: NSRect(x: x, y: bounds.midY - 8, width: 18, height: 16))
        if content.counts.total > 0 {
            let badge = NSRect(x: x + pad, y: isFlipped ? 1 : bounds.height - 15, width: badgeWidth, height: 14)
            (content.counts.high > 0 ? SidebarInk.priorityHigh : SidebarInk.stateWaiting).setFill()
            NSBezierPath(ovalIn: badge).fill()
            badgeText.draw(at: NSPoint(x: badge.midX - badgeSize.width / 2, y: badge.midY - badgeSize.height / 2))
        }
        func draw(_ line: NSAttributedString, size: NSSize, x: CGFloat) {
            line.draw(at: NSPoint(x: x, y: floor(bounds.midY - size.height / 2)))
        }
        draw(titleLine, size: titleSize, x: x + titleOffset)
        let right = content.centered ? x + mainWidth + pad : max(x + mainWidth + pad, bounds.width - pad - trailingWidth)
        draw(priorities, size: prioritySize, x: right)
        if showHint { draw(hint, size: hintSize, x: right + prioritySize.width) }
    }
}

@MainActor
final class NativeSidebarSearch: NSView, NSSearchFieldDelegate {
    private let field = NSSearchField()
    var edit: ((String) -> Void)?
    var close: (() -> Void)?
    private var focusRequest: Int?
    private var focusPending = false

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 44) }
    override init(frame: NSRect) {
        super.init(frame: frame)
        field.placeholderString = L10n.tr("Search")
        field.setAccessibilityLabel(L10n.tr("Search Sessions"))
        field.font = .systemFont(ofSize: DesignTokens.TypeScale.secondary)
        field.delegate = self
        addSubview(field)
        setContentHuggingPriority(.required, for: .vertical)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        field.frame = NSRect(x: DesignTokens.Space.small, y: DesignTokens.Space.tight,
                             width: max(0, bounds.width - DesignTokens.Space.regular), height: 28)
    }
    func configure(text: String, focus: Bool, request: Int) {
        if field.stringValue != text { field.stringValue = text }
        if focus && request != focusRequest {
            focusPending = true
            focusIfReady()
        }
        focusRequest = focus ? request : nil
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); focusIfReady() }
    private func focusIfReady() {
        if focusPending, let window {
            window.makeFirstResponder(field)
            focusPending = false
        }
    }
    func controlTextDidChange(_ obj: Notification) { edit?(field.stringValue) }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(cancelOperation(_:)), !textView.hasMarkedText() else { return false }
        field.stringValue = ""
        edit?("")
        window?.makeFirstResponder(nil)
        close?()
        return true
    }
}
