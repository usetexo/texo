import AppKit
import Combine
import TexoCore


@MainActor
final class StripTapView: NSView {
    var onTap: (() -> Void)?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityPerformPress() -> Bool { onTap?(); return true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap?() }
    }
}

@MainActor
enum StripKit {
    static func titles(_ title: String, _ detail: String, middleTruncate: Bool = false) -> NSStackView {
        let top = ToolKit.label(title, size: MacType.caption)
        var views: [NSView] = [top]
        if !detail.isEmpty {
            let bottom = ToolKit.label(detail, size: MacType.footnote, color: NativePanePalette.mutedText)
            if middleTruncate { bottom.lineBreakMode = .byTruncatingMiddle }
            views.append(bottom)
        }
        let stack = ToolKit.vstack(views, spacing: 2, stretch: false)
        stack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return stack
    }

    static func icon(_ name: String, _ tint: NSColor, size: CGFloat = 11) -> NSView {
        let image = ToolKit.icon(name, size: size, color: tint)
        image.widthAnchor.constraint(equalToConstant: 12).isActive = true
        return image
    }

    static func rule() -> NSView { ToolKit.divider() }

    static func column(_ views: [NSView]) -> NSStackView { ToolKit.vstack(views, spacing: 0) }

    static func pin(_ child: NSView, in parent: NSView, top: CGFloat = 0, bottom: CGFloat = 0) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor, constant: top),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -bottom),
        ])
    }
}


///
///
@MainActor
final class AgentToolsBarView: NSView {
    struct Row: Equatable {
        enum Kind: Equatable { case running, succeeded, failed, update }
        var id: String
        var kind: Kind
        var title: String
        var detail: String
        var help: String?
        var jobKind: AgentTools.Job.Kind?
    }

    private let tools: AgentTools
    private var rows: [Row]?
    private var changes: AnyCancellable?
    private var height: CGFloat = 0

    init(tools: AgentTools = .shared) {
        self.tools = tools
        super.init(frame: NSRect(x: 0, y: 0, width: 264, height: 0))
        changes = tools.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    static func shown(in tools: AgentTools) -> [String] {
        AgentToolStatus.order.filter { id in
            if tools.jobs[id] != nil { return true }
            if case .update = tools.notice(for: id) { return true }
            return false
        }
    }

    static func rows(in tools: AgentTools) -> [Row] {
        shown(in: tools).compactMap { id in
            let name = tools.statuses[id]?.name ?? AgentToolRow.fallbackName(id)
            if let job = tools.jobs[id] {
                switch job.phase {
                case .running:
                    return Row(id: id, kind: .running, title: job.kind == .install ? L10n.tr("Installing %@…", name) : L10n.tr("Updating %@…", name),
                               detail: job.latest, jobKind: job.kind)
                case .succeeded:
                    let done = job.latest.trimmingCharacters(in: CharacterSet(charactersIn: "✓ "))
                    return Row(id: id, kind: .succeeded, title: done.components(separatedBy: "（原来").first ?? done,
                               detail: L10n.tr("Reopen existing sessions to use the new version"), jobKind: job.kind)
                case .failed:
                    return Row(id: id, kind: .failed, title: job.kind == .install ? L10n.tr("Could not install %@", name) : L10n.tr("Could not update %@", name),
                               detail: job.tail.last ?? "", help: job.tail.joined(separator: "\n"), jobKind: job.kind)
                }
            }
            if let status = tools.statuses[id], case let .update(from, to) = tools.notice(for: id) {
                return Row(id: id, kind: .update, title: L10n.tr("%@ %@ available", name, to), detail: L10n.tr("Current version: %@", from),
                           help: status.upgradeCommand.map { L10n.tr("Upgrade runs: %@", $0) })
            }
            return nil
        }
    }

    func refresh() {
        let rows = Self.rows(in: tools)
        guard rows != self.rows else { return }
        self.rows = rows
        subviews.forEach { $0.removeFromSuperview() }
        guard !rows.isEmpty else { setHeight(0); return }
        var views: [NSView] = [StripKit.rule()]
        views += rows.map(line)
        let column = StripKit.column(views)
        StripKit.pin(column, in: self, top: 3, bottom: 3)
        column.layoutSubtreeIfNeeded()
        setHeight(ceil(column.fittingSize.height) + 6)
    }

    private func setHeight(_ value: CGFloat) {
        guard value != height else { return }
        height = value
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: height) }

    private func line(_ row: Row) -> NSView {
        let leading: NSView
        switch row.kind {
        case .running:
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .mini
            spinner.isIndeterminate = true
            spinner.translatesAutoresizingMaskIntoConstraints = false
            spinner.widthAnchor.constraint(equalToConstant: 12).isActive = true
            spinner.heightAnchor.constraint(equalToConstant: 12).isActive = true
            spinner.startAnimation(nil)
            leading = spinner
        case .succeeded: leading = StripKit.icon("checkmark.circle", SidebarInk.statePassed)
        case .failed: leading = StripKit.icon("xmark.circle", SidebarInk.stateFailed)
        case .update: leading = StripKit.icon("arrow.up.circle", SidebarInk.accent)
        }
        let texts = StripKit.titles(row.title, row.detail, middleTruncate: true)
        texts.toolTip = row.help
        var actions: [NSView] = []
        let tools = tools, id = row.id
        switch row.kind {
        case .running: break
        case .succeeded: actions = [close("Collapse") { tools.clearJob(id) }]
        case .failed:
            let kind = row.jobKind ?? .upgrade
            actions = [textButton("Retry") { tools.run(kind, id) }, close("Collapse") { tools.clearJob(id) }]
        case .update:
            actions = [textButton("Upgrade") { tools.run(.upgrade, id) }, close("Don't Show Again for This Version") { tools.dismiss(id) }]
        }
        let spacer = ToolKit.spacer()
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 4).isActive = true
        return padded(ToolKit.hstack([leading, texts, spacer] + actions, spacing: DesignTokens.Space.small), horizontal: 10, vertical: 3)
    }

    private func padded(_ content: NSView, horizontal: CGFloat, vertical: CGFloat) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: horizontal),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -horizontal),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: vertical),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -vertical),
        ])
        return box
    }

    private func textButton(_ title: String, action: @escaping () -> Void) -> NSView {
        let button = NativeCustomButton(frame: .zero)
        button.titleText = title
        button.titleFont = .systemFont(ofSize: MacType.caption, weight: .medium)
        button.titleColor = SidebarInk.accent
        button.horizontalPadding = 0
        button.translatesAutoresizingMaskIntoConstraints = false
        button.onTap = action
        ToolKit.sizeButton(button, height: 16)
        return button
    }

    private func close(_ help: String, action: @escaping () -> Void) -> NSView {
        let button = NativeCustomButton(frame: .zero)
        button.iconImage = NativePanePalette.symbol("xmark", size: MacIcon.micro, weight: .semibold)
        button.titleColor = NativePanePalette.mutedText
        button.toolTip = help
        button.accessibilityCustomLabel = help
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 16).isActive = true
        button.heightAnchor.constraint(equalToConstant: 16).isActive = true
        button.onTap = action
        return button
    }
}
