import AppKit
import TexoCore

@MainActor
final class NewTagSheetView: NSView, NSTextFieldDelegate {
    private let colors: [String: String]
    private let commit: (String, SidebarLayout.TagColor?) -> Void
    private let cancel: () -> Void
    let field = NSTextField()
    private var color: SidebarLayout.TagColor? { didSet { refresh() } }
    private var swatches: [(SidebarLayout.TagColor?, SwatchButton)] = []
    private let preview = TagPreview()
    private var addButton: NativeCustomButton!

    init(colors: [String: String], commit: @escaping (String, SidebarLayout.TagColor?) -> Void,
         cancel: @escaping () -> Void) {
        self.colors = colors
        self.commit = commit
        self.cancel = cancel
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 260))

        field.placeholderString = L10n.tr("Tag Name")
        field.bezelStyle = .roundedBezel
        field.font = .systemFont(ofSize: MacType.list)
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false

        for value in [nil] + SidebarLayout.TagColor.allCases.map(Optional.some) {
            let button = SwatchButton(color: value)
            button.onTap = { [weak self] in self?.color = value }
            swatches.append((value, button))
        }
        addButton = ToolKit.button("Add", .primary) { [weak self] in self?.submit() }
        let cancelButton = ToolKit.button("Cancel", .secondary) { [weak self] in self?.cancel() }

        let colorsBlock = ToolKit.vstack([
            ToolKit.label("Color", size: MacType.secondary, weight: .medium),
            ToolKit.hstack(swatches.map(\.1) + [ToolKit.spacer()], spacing: 8),
            preview,
        ], spacing: DesignTokens.Space.small)
        let stack = ToolKit.vstack([
            ToolKit.label("New Tag", size: MacType.list, weight: .semibold),
            field,
            colorsBlock,
            ToolKit.note("Tags with the same name share a color within a workspace."),
            ToolKit.hstack([ToolKit.spacer(), cancelButton, addButton], spacing: 8),
        ], spacing: DesignTokens.Space.regular)
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 380),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24),
            preview.heightAnchor.constraint(equalToConstant: 20),
        ])
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NativePanePalette.surface.setFill()
        bounds.fill()
    }

    private var normalizedName: String? { SidebarLayout.normalizedTag(field.stringValue) }

    func select(_ value: SidebarLayout.TagColor?) { color = value }

    private func refresh() {
        for (value, button) in swatches { button.selected = value == color }
        let name = normalizedName ?? "Tag Preview"
        preview.layout = SidebarGlyphs.tags([name], colors: color.map { [name: $0] } ?? [:])
        addButton.isEnabled = normalizedName != nil
        addButton.alphaValue = normalizedName != nil ? 1 : 0.45
    }

    func controlTextDidChange(_ obj: Notification) {
        let existing = normalizedName.flatMap { colors[$0] }.flatMap(SidebarLayout.TagColor.init(rawValue:))
        if existing != nil || color != nil { color = existing } else { refresh() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): submit(); return true
        case #selector(NSResponder.cancelOperation(_:)): cancel(); return true
        default: return false
        }
    }

    private func submit() {
        guard normalizedName != nil else { return }
        commit(field.stringValue, color)
    }

    override func cancelOperation(_ sender: Any?) { cancel() }

    final class SwatchButton: NSControl {
        let color: SidebarLayout.TagColor?
        var onTap: (() -> Void)?
        var selected = false { didSet { needsDisplay = true; setAccessibilitySelected(selected) } }

        init(color: SidebarLayout.TagColor?) {
            self.color = color
            super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
            translatesAutoresizingMaskIntoConstraints = false
            widthAnchor.constraint(equalToConstant: 28).isActive = true
            heightAnchor.constraint(equalToConstant: 28).isActive = true
            toolTip = color?.label ?? "Default Gray"
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(color?.label ?? "Default Gray")
        }
        required init?(coder: NSCoder) { fatalError() }

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityPerformPress() -> Bool { onTap?(); return true }
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap?() }
        }

        override func draw(_ dirtyRect: NSRect) {
            let dot = bounds.insetBy(dx: 3, dy: 3)
            NSColor(AppTheme.tagTint(color)).setFill()
            NSBezierPath(ovalIn: dot).fill()
            guard selected else { return }
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75))
            ring.lineWidth = 1.5
            SidebarInk.accent.setStroke()
            ring.stroke()
            if let check = SidebarGlyphs.symbol("checkmark", size: MacType.footnote, weight: .bold, color: SidebarInk.sidebar) {
                let size = check.size
                check.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                      width: size.width, height: size.height))
            }
        }
    }

    final class TagPreview: NSView {
        var layout: SidebarGlyphs.TagLayout? { didSet { needsDisplay = true } }
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) {
            guard let layout, let context = NSGraphicsContext.current?.cgContext else { return }
            SidebarGlyphs.drawTags(layout, x: 0, midY: bounds.midY, maxWidth: bounds.width, context: context)
        }
    }


    @discardableResult
    static func present(on window: NSWindow, colors: [String: String],
                        commit: @escaping (String, SidebarLayout.TagColor?) -> Void,
                        cancel: @escaping () -> Void) -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 260),
                            styleMask: [.titled, .docModalWindow], backing: .buffered, defer: false)
        let view = NewTagSheetView(colors: colors, commit: commit, cancel: cancel)
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        panel.initialFirstResponder = view.field
        window.beginSheet(panel)
        panel.makeFirstResponder(view.field)
        return panel
    }
}
