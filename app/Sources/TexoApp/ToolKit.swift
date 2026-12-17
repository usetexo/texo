import AppKit
import TexoCore

///
///
@MainActor
enum ToolKit {

    static func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                      color: NSColor = NativePanePalette.text, wraps: Bool = false, font: NSFont? = nil) -> NSTextField {
        let text = L10n.tr(text)
        let field = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        field.font = font ?? .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.isSelectable = false
        field.drawsBackground = false
        field.isBezeled = false
        field.translatesAutoresizingMaskIntoConstraints = false
        if wraps {
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        } else {
            field.lineBreakMode = .byTruncatingTail
            field.cell?.truncatesLastVisibleLine = true
            field.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(rawValue: 250), for: .horizontal)
        }
        return field
    }

    static func title(_ text: String) -> NSTextField { label(text, size: MacType.list, weight: .semibold) }
    static func note(_ text: String) -> NSTextField { label(text, size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true) }


    static func vstack(_ views: [NSView], spacing: CGFloat, stretch: Bool = true) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setHuggingPriority(.defaultHigh, for: .vertical)
        if stretch { views.forEach { stretchWidth($0, in: stack) } }
        return stack
    }

    static func stretchWidth(_ view: NSView, in stack: NSStackView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    static func hstack(_ views: [NSView], spacing: CGFloat, alignment: NSLayoutConstraint.Attribute = .centerY) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = alignment
        stack.distribution = .fill
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    static func spacer() -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    static func card(_ content: NSView, insets: NSEdgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12),
                     tooltip: String? = nil) -> NativeSurfaceView {
        let card = NativeSurfaceView(frame: .zero)
        card.fillColor = NativePanePalette.surface
        card.cornerRadius = MacRadius.medium
        card.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: insets.left),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -insets.right),
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: insets.top),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -insets.bottom),
        ])
        if let tooltip, !tooltip.isEmpty { card.toolTip = tooltip }
        return card
    }

    static func row(_ title: String, detail: String? = nil, control: NSView? = nil) -> NSView {
        var left: [NSView] = [label(title)]
        if let detail, !detail.isEmpty { left.append(note(detail)) }
        let texts = vstack(left, spacing: 2)
        texts.setContentHuggingPriority(.defaultLow, for: .horizontal)
        var items: [NSView] = [texts]
        if let control {
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
            control.setContentHuggingPriority(.required, for: .horizontal)
            items.append(control)
        }
        let row = hstack(items, spacing: 12)
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -10),
        ])
        return wrapper
    }

    static func group(_ title: String?, rows: [NSView], footer: String? = nil) -> NSView {
        var parts: [NSView] = []
        if let title { parts.append(self.title(title)) }
        if !rows.isEmpty {
            var items: [NSView] = []
            for (index, row) in rows.enumerated() {
                if index > 0 { items.append(divider()) }
                items.append(row)
            }
            parts.append(card(vstack(items, spacing: 0), insets: NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)))
        }
        if let footer, !footer.isEmpty { parts.append(note(footer)) }
        let stack = vstack(parts, spacing: 8)
        if let footer, !footer.isEmpty, parts.count >= 2 { stack.setCustomSpacing(10, after: parts[parts.count - 2]) }
        return stack
    }

    static func divider() -> NSView {
        let line = NativeSurfaceView(frame: .zero)
        line.fillColor = SidebarInk.hairline
        line.translatesAutoresizingMaskIntoConstraints = false
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }


    enum ButtonKind { case primary, secondary, destructive, text }

    static func button(_ title: String, _ kind: ButtonKind = .secondary, action: @escaping () -> Void) -> NativeCustomButton {
        let button = NativeCustomButton(frame: .zero)
        button.titleText = L10n.tr(title)
        button.shapeStyle = .rounded(MacRadius.medium)
        button.horizontalPadding = kind == .primary ? 14 : (kind == .text ? 8 : 12)
        button.translatesAutoresizingMaskIntoConstraints = false
        switch kind {
        case .primary:
            button.titleFont = .systemFont(ofSize: MacType.secondary, weight: .semibold)
            button.titleColor = NSColor(AppTheme.onControlPrimary)
            button.normalFill = SidebarInk.controlPrimary
            button.hoverFill = SidebarInk.controlPrimaryHover
        case .secondary:
            button.titleFont = .systemFont(ofSize: MacType.secondary)
            button.titleColor = NativePanePalette.text
            button.borderStroke = SidebarInk.hairline
            button.borderWidth = 1
            button.hoverFill = NativePanePalette.surfaceHover
        case .destructive:
            button.titleFont = .systemFont(ofSize: MacType.secondary)
            button.titleColor = SidebarInk.stateFailed
            button.borderStroke = SidebarInk.stateFailed.withAlphaComponent(MacTint.border)
            button.borderWidth = 1
            button.hoverFill = NativePanePalette.surfaceHover
        case .text:
            button.titleFont = .systemFont(ofSize: MacType.secondary)
            button.titleColor = SidebarInk.accent
            button.hoverFill = NativePanePalette.surfaceHover
        }
        button.onTap = action
        sizeButton(button, height: 28)
        return button
    }

    static func sizeButton(_ button: NativeCustomButton, height: CGFloat) {
        button.constraints.filter { $0.firstAttribute == .width || $0.firstAttribute == .height }.forEach { button.removeConstraint($0) }
        button.widthAnchor.constraint(equalToConstant: ceil(button.fittingWidth())).isActive = true
        button.heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    static func choiceMenu(_ options: [(title: String, enabled: Bool)], selected: Int, width: CGFloat? = nil,
                           onSelect: @escaping (Int) -> Void) -> NativeCustomButton {
        let options = options.map { (title: L10n.tr($0.title), enabled: $0.enabled) }
        let button = NativeCustomButton(frame: .zero)
        button.shapeStyle = .capsule
        button.borderStroke = SidebarInk.hairline
        button.borderWidth = 1
        button.hoverFill = NativePanePalette.surfaceHover
        button.horizontalPadding = 10
        button.titleFont = .systemFont(ofSize: MacType.secondary)
        button.titleColor = NativePanePalette.text
        button.titleText = (options.indices.contains(selected) ? options[selected].title : L10n.tr("Select…")) + " ▾"
        button.translatesAutoresizingMaskIntoConstraints = false
        button.onTap = { [weak button] in
            guard let button else { return }
            let menu = TexoMenu.make()
            for (index, option) in options.enumerated() {
                menu.addActionItem(
                    title: option.title,
                    checked: index == selected,
                    enabled: option.enabled
                ) {
                    onSelect(index)
                }
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
        }
        if let width {
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
            button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        } else {
            sizeButton(button, height: 26)
        }
        return button
    }

    static func toggle(_ on: Bool, label: String, onChange: @escaping (Bool) -> Void) -> NSSwitch {
        let control = ClosureSwitch(onChange: onChange)
        control.state = on ? .on : .off
        control.setAccessibilityLabel(L10n.tr(label))
        control.translatesAutoresizingMaskIntoConstraints = false
        return control
    }

    final class ClosureSwitch: NSSwitch {
        private let onChange: (Bool) -> Void
        init(onChange: @escaping (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            target = self
            action = #selector(changed)
        }
        required init?(coder: NSCoder) { fatalError() }
        @objc private func changed() { onChange(state == .on) }
    }


    final class Dot: NSView {
        var color: NSColor { didSet { needsDisplay = true } }
        init(_ color: NSColor, diameter: CGFloat = 8) {
            self.color = color
            super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
            translatesAutoresizingMaskIntoConstraints = false
            widthAnchor.constraint(equalToConstant: diameter).isActive = true
            heightAnchor.constraint(equalToConstant: diameter).isActive = true
        }
        required init?(coder: NSCoder) { fatalError() }
        override func draw(_ dirtyRect: NSRect) {
            color.setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
    }

    final class Bar: NSView {
        var fraction: CGFloat { didSet { needsDisplay = true } }
        var color: NSColor { didSet { needsDisplay = true } }
        init(fraction: CGFloat, color: NSColor) {
            self.fraction = fraction
            self.color = color
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            heightAnchor.constraint(equalToConstant: 6).isActive = true
        }
        required init?(coder: NSCoder) { fatalError() }
        override func draw(_ dirtyRect: NSRect) {
            SidebarInk.hairline.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
            let width = max(3, bounds.width * min(1, max(0, fraction)))
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height), xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
    }
}

@MainActor
extension ToolKit {
    static func windowContent(_ view: NSView, minimum: NSSize, preferred: NSSize) {
        view.setFrameSize(preferred)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: minimum.width),
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: minimum.height),
        ])
    }
}

@MainActor
final class ToolPageView: NSView {
    private let scroll = NSScrollView()
    private let document = FlippedDocument()
    private let stack: NSStackView
    var background: NSColor = SidebarInk.toolCanvas { didSet { needsDisplay = true } }

    private final class FlippedDocument: NSView {
        override var isFlipped: Bool { true }
    }

    init(insets: NSEdgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 16, right: 16), spacing: CGFloat = 14) {
        stack = ToolKit.vstack([], spacing: spacing)
        super.init(frame: .zero)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipBoundsChanged),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: insets.left),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -insets.right),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: insets.top),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -insets.bottom),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func setContent(_ views: [NSView]) {
        stack.arrangedSubviews.forEach { stack.removeArrangedSubview($0); $0.removeFromSuperview() }
        views.forEach { stack.addArrangedSubview($0); ToolKit.stretchWidth($0, in: stack) }
    }

    func limitContentWidth(_ maxWidth: CGFloat) {
        guard let trailing = document.constraints.first(where: {
            ($0.firstItem as? NSView) === stack && $0.firstAttribute == .trailing
        }) else { return }
        trailing.isActive = false
        trailing.priority = .defaultHigh
        trailing.isActive = true
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: document.trailingAnchor, constant: trailing.constant),
        ])
    }

    func scrollToTop() {
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        clipBoundsChanged()
    }

    var isScrolled: Bool { scroll.contentView.bounds.origin.y > 0.5 }
    var onScrolledChange: ((Bool) -> Void)?
    private var lastScrolled = false

    @objc private func clipBoundsChanged() {
        let scrolled = isScrolled
        guard scrolled != lastScrolled else { return }
        lastScrolled = scrolled
        onScrolledChange?(scrolled)
    }

    func fillViewport(_ on: Bool) {
        fillConstraint?.isActive = false
        fillConstraint = on ? document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor) : nil
        fillConstraint?.isActive = true
    }
    private var fillConstraint: NSLayoutConstraint?

    override func draw(_ dirtyRect: NSRect) {
        background.setFill()
        bounds.fill()
    }
}


@MainActor
extension ToolKit {
    static func feedbackButton(title: String, error: String?, recoveryTitle: String? = nil,
                               recover: (() -> Void)? = nil) -> NativeCustomButton {
        let title = L10n.tr(title)
        let button = NativeCustomButton(frame: .zero)
        button.iconImage = NativePanePalette.symbol("exclamationmark.circle", size: MacType.list, color: SidebarInk.stateWaiting)
        button.shapeStyle = .rounded(MacRadius.medium)
        button.hoverFill = NativePanePalette.surfaceHover
        button.horizontalPadding = 5
        button.toolTip = title
        button.accessibilityCustomLabel = title
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        button.isEnabled = error != nil
        button.alphaValue = error == nil ? 0 : 1
        button.onTap = { [weak button] in
            guard let button, let error else { return }
            let popover = NSPopover()
            popover.behavior = .transient
            let controller = NSViewController()
            controller.view = FeedbackPopoverView(title: title, error: error, recoveryTitle: recoveryTitle, recover: recover,
                                                  close: { [weak popover] in popover?.close() })
            popover.contentViewController = controller
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
        }
        return button
    }

    static func textField(_ value: String, placeholder: String = "", width: CGFloat? = nil,
                          onChange: @escaping (String) -> Void) -> NSView {
        let field = ClosureTextField(onChange: onChange)
        field.stringValue = value
        field.placeholderString = L10n.tr(placeholder)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: MacType.list)
        field.textColor = NativePanePalette.text
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        let box = card(field, insets: NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8))
        box.fillColor = SidebarInk.field
        box.borderColor = SidebarInk.hairline
        box.borderWidth = 1
        if let width { box.widthAnchor.constraint(equalToConstant: width).isActive = true }
        return box
    }

    final class ClosureTextField: NSTextField, NSTextFieldDelegate {
        private let onChange: (String) -> Void
        init(onChange: @escaping (String) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            delegate = self
            translatesAutoresizingMaskIntoConstraints = false
        }
        required init?(coder: NSCoder) { fatalError() }
        func controlTextDidChange(_ notification: Notification) { onChange(stringValue) }
    }

    static func textView(_ value: String, minHeight: CGFloat, onChange: @escaping (String) -> Void) -> (NSView, NSTextView) {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let text = ClosureTextView(onChange: onChange)
        text.string = value
        text.font = .systemFont(ofSize: MacType.list)
        text.textColor = NativePanePalette.text
        text.drawsBackground = false
        text.isRichText = false
        text.allowsUndo = true
        text.textContainerInset = NSSize(width: 2, height: 4)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight).isActive = true
        let box = card(scroll, insets: NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4))
        box.fillColor = SidebarInk.field
        box.borderColor = SidebarInk.hairline
        box.borderWidth = 1
        return (box, text)
    }

    final class ClosureTextView: NSTextView {
        private let onChange: (String) -> Void
        init(onChange: @escaping (String) -> Void) {
            self.onChange = onChange
            let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
            let layout = NSLayoutManager()
            let storage = NSTextStorage()
            storage.addLayoutManager(layout)
            layout.addTextContainer(container)
            super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 100), textContainer: container)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func didChangeText() {
            super.didChangeText()
            onChange(string)
        }
    }

    static func segmented(_ titles: [String], selected: Int, equalWidths: Bool = false,
                          onSelect: @escaping (Int) -> Void) -> NSSegmentedControl {
        let titles = titles.map { L10n.tr($0) }
        let control = ClosureSegmented(onSelect: onSelect)
        control.segmentCount = titles.count
        for (index, title) in titles.enumerated() { control.setLabel(title, forSegment: index) }
        if equalWidths {
            let font = control.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            let widest = titles.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            for index in titles.indices { control.setWidth(ceil(widest) + 12, forSegment: index) }
        }
        control.selectedSegment = selected
        control.trackingMode = .selectOne
        control.segmentStyle = .rounded
        control.translatesAutoresizingMaskIntoConstraints = false
        return control
    }

    final class ClosureSegmented: NSSegmentedControl {
        private let onSelect: (Int) -> Void
        init(onSelect: @escaping (Int) -> Void) {
            self.onSelect = onSelect
            super.init(frame: .zero)
            target = self
            action = #selector(changed)
        }
        required init?(coder: NSCoder) { fatalError() }
        @objc private func changed() { onSelect(selectedSegment) }
    }

    static func datePicker(_ date: Date, elements: NSDatePicker.ElementFlags, onChange: @escaping (Date) -> Void) -> NSDatePicker {
        let picker = ClosureDatePicker(onChange: onChange)
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = elements
        picker.dateValue = date
        picker.translatesAutoresizingMaskIntoConstraints = false
        return picker
    }

    final class ClosureDatePicker: NSDatePicker {
        private let onChange: (Date) -> Void
        init(onChange: @escaping (Date) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            target = self
            action = #selector(changed)
        }
        required init?(coder: NSCoder) { fatalError() }
        @objc private func changed() { onChange(dateValue) }
    }

    static func checkbox(_ title: String, on: Bool, onChange: @escaping (Bool) -> Void) -> NSButton {
        let box = ClosureCheckbox(title: L10n.tr(title), onChange: onChange)
        box.state = on ? .on : .off
        return box
    }

    final class ClosureCheckbox: NSButton {
        private var onChange: (Bool) -> Void = { _ in }
        convenience init(title: String, onChange: @escaping (Bool) -> Void) {
            self.init(checkboxWithTitle: title, target: nil, action: nil)
            self.onChange = onChange
            target = self
            action = #selector(changed)
            font = .systemFont(ofSize: MacType.list)
            translatesAutoresizingMaskIntoConstraints = false
        }
        @objc private func changed() { onChange(state == .on) }
    }

    static func badge(_ text: String, color: NSColor) -> NSView {
        let label = self.label(text, size: MacType.footnote, weight: .medium, color: color)
        let pill = card(label, insets: NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6))
        pill.fillColor = color.withAlphaComponent(MacTint.fill)
        pill.cornerRadius = MacRadius.small
        return pill
    }

    static func icon(_ name: String, size: CGFloat, color: NSColor) -> NSImageView {
        let view = NSImageView(image: NativePanePalette.symbol(name, size: size, color: color) ?? NSImage())
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }
}

@MainActor
final class FeedbackPopoverView: NSView {
    init(title: String, error: String, recoveryTitle: String?, recover: (() -> Void)?, close: @escaping () -> Void) {
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 160))
        let diagnostics = FeedbackText.diagnostics(error)
        let details = ToolKit.label(diagnostics, font: .monospacedSystemFont(ofSize: MacType.caption, weight: .regular))
        details.isSelectable = true
        details.maximumNumberOfLines = 0
        details.lineBreakMode = .byCharWrapping
        details.cell?.wraps = true
        details.isHidden = true
        let copy = ToolKit.button("Copy Diagnostics", .secondary) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(diagnostics, forType: .string)
        }
        copy.isHidden = true
        var actions: [NSView] = []
        if let recoveryTitle, let recover { actions.append(ToolKit.button(recoveryTitle, .secondary) { recover(); close() }) }
        let toggle = ToolKit.button("View Details", .secondary) {}
        toggle.onTap = { [weak toggle] in
            details.isHidden.toggle()
            copy.isHidden = details.isHidden
            toggle?.titleText = details.isHidden ? "View Details" : "Hide Details"
            if let toggle { ToolKit.sizeButton(toggle, height: 28) }
        }
        actions.append(toggle)
        let message = ToolKit.label(FeedbackText.summary(error), wraps: true)
        message.isSelectable = true
        let stack = ToolKit.vstack([
            ToolKit.hstack([ToolKit.spacer(), ToolKit.button("Close", .text, action: close)], spacing: 0),
            ToolKit.title(title),
            message,
            ToolKit.hstack(actions + [ToolKit.spacer()], spacing: 8),
            details,
            ToolKit.hstack([copy, ToolKit.spacer()], spacing: 0),
        ], spacing: 8)
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 320),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

extension NSView {
    func descendants<T: NSView>(_ type: T.Type) -> [T] {
        ((self as? T).map { [$0] } ?? []) + subviews.flatMap { $0.descendants(type) }
    }
}
