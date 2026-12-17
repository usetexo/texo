import AppKit
import Combine
import TexoCore

///
///
///
@MainActor
final class SidebarTopBarView: NSView {
    private let model: WorkspaceModel
    private let windowState: WindowState
    private let onlyFilterMenu: Bool
    private(set) var snap: SidebarTopBarSnapshot?
    private let filterButton = NativeCustomButton(frame: .zero)
    private var filterWidth: NSLayoutConstraint?
    private var filterGap: NSLayoutConstraint?
    private let terminalEntry = NativeCustomButton(frame: .zero)
    private let browserEntry = NativeCustomButton(frame: .zero)
    private var terminalWidth: NSLayoutConstraint?
    private var browserWidth: NSLayoutConstraint?
    private var floatChanges: [AnyCancellable] = []

    init(model: WorkspaceModel, window: WindowState, onlyFilterMenu: Bool = false) {
        self.model = model
        self.windowState = window
        self.onlyFilterMenu = onlyFilterMenu
        super.init(frame: NSRect(x: 0, y: 0, width: onlyFilterMenu ? 22 : 264, height: AppTheme.topBarHeight))

        filterButton.translatesAutoresizingMaskIntoConstraints = false
        filterButton.toolTip = "Sort and Filter"
        filterButton.accessibilityCustomLabel = "Sort and Filter"
        let anchor = filterButton.attachMenuAnchor()
        filterButton.onTap = { [weak self, weak anchor] in
            guard let self, let snap = self.snap else { return }
            anchor?.popUp(SidebarFilterMenu(model: self.model, window: self.windowState, snap: snap).menu())
        }
        addSubview(filterButton)

        if onlyFilterMenu {
            NSLayoutConstraint.activate([
                filterButton.leadingAnchor.constraint(equalTo: leadingAnchor),
                filterButton.trailingAnchor.constraint(equalTo: trailingAnchor),
                filterButton.centerYAnchor.constraint(equalTo: centerYAnchor),
                filterButton.widthAnchor.constraint(equalToConstant: 22),
                filterButton.heightAnchor.constraint(equalToConstant: 26),
                heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
            ])
            return
        }

        let drag = WindowDragAreaView()
        drag.translatesAutoresizingMaskIntoConstraints = false
        let search = CommandSearchButton()
        search.toolTip = "Search sessions, open URLs, run commands (⌘K). To filter the sidebar only, use ⌘F"
            + (Build.sha == "unknown" ? "" : L10n.tr("\nBuild %@", String(Build.sha.prefix(7))))
        search.onTap = { [weak model] in model?.showCommandPalette() }
        for (entry, symbol, id) in [(terminalEntry, "terminal", "sidebar-top-terminal"),
                                    (browserEntry, "globe", "sidebar-top-browser")] {
            entry.translatesAutoresizingMaskIntoConstraints = false
            entry.iconImage = NativePanePalette.symbol(symbol, size: MacType.list, weight: .medium)
            entry.titleFont = .monospacedDigitSystemFont(ofSize: MacType.caption, weight: .medium)
            entry.horizontalPadding = 4
            entry.spacing = 3
            entry.hoverFill = SidebarInk.surfaceHover
            entry.setAccessibilityIdentifier(id)
        }
        terminalEntry.onTap = { [weak self] in
            guard let self else { return }
            self.model.toggleFloatingTerminal(in: self.windowState)
        }
        browserEntry.onTap = { [weak self] in
            guard let self else { return }
            self.model.toggleFloatingBrowser(in: self.windowState)
        }
        let refresh: () -> Void = { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.renderFloatEntries() } }
        }
        floatChanges = [model.floatingTerminal.objectWillChange.sink { _ in refresh() },
                        model.floatingBrowser.objectWillChange.sink { _ in refresh() }]
        for view in [drag, search, terminalEntry, browserEntry] as [NSView] { addSubview(view) }

        let searchWish = search.widthAnchor.constraint(equalToConstant: 150)
        searchWish.priority = .init(200)
        let filterWidth = filterButton.widthAnchor.constraint(equalToConstant: 0)
        let filterGap = search.leadingAnchor.constraint(equalTo: filterButton.trailingAnchor)
        self.filterWidth = filterWidth
        self.filterGap = filterGap
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: AppTheme.topBarHeight),
            drag.leadingAnchor.constraint(equalTo: leadingAnchor),
            drag.topAnchor.constraint(equalTo: topAnchor),
            drag.bottomAnchor.constraint(equalTo: bottomAnchor),
            drag.widthAnchor.constraint(greaterThanOrEqualToConstant: 70),
            filterButton.leadingAnchor.constraint(equalTo: drag.trailingAnchor, constant: 6),
            filterWidth,
            filterButton.heightAnchor.constraint(equalToConstant: 26),
            filterGap,
            search.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
            search.widthAnchor.constraint(lessThanOrEqualToConstant: 150),
            searchWish,
            search.heightAnchor.constraint(equalToConstant: 26),
            terminalEntry.leadingAnchor.constraint(equalTo: search.trailingAnchor, constant: 6),
            terminalEntry.heightAnchor.constraint(equalToConstant: 26),
            terminalEntry.centerYAnchor.constraint(equalTo: centerYAnchor),
            browserEntry.leadingAnchor.constraint(equalTo: terminalEntry.trailingAnchor, constant: 2),
            browserEntry.heightAnchor.constraint(equalToConstant: 26),
            browserEntry.centerYAnchor.constraint(equalTo: centerYAnchor),
            browserEntry.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            filterButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            search.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func renderFloatEntries() {
        guard !onlyFilterMenu else { return }
        terminalWidth = render(terminalEntry, width: terminalWidth, name: "Quick Terminal", key: "⌃`",
                               purpose: "A shell on the side, without a sidebar entry", count: model.floatingTerminal.tabs.count,
                               shown: model.floatingTerminal.isShown(in: windowState))
        browserWidth = render(browserEntry, width: browserWidth, name: "Quick Browser", key: "⌃⇧`",
                              purpose: "A quick page, without a sidebar entry", count: model.floatingBrowser.tabs.count,
                              shown: model.floatingBrowser.isShown(in: windowState))
    }

    private func render(_ entry: NativeCustomButton, width: NSLayoutConstraint?, name: String, key: String,
                        purpose: String, count: Int, shown: Bool) -> NSLayoutConstraint {
        entry.titleText = count > 0 ? "\(count)" : ""
        entry.titleColor = shown ? SidebarInk.accent : NativePanePalette.mutedText
        entry.toolTip = L10n.tr("%@ (%@): %@", name, key, purpose) + (count > 0 ? L10n.tr(". Open tabs: %lld", count) : "")
        entry.accessibilityCustomLabel = name + (count > 0 ? L10n.tr(", %lld tabs", count) : "")
        width?.isActive = false
        let next = entry.widthAnchor.constraint(equalToConstant: max(22, ceil(entry.fittingWidth())))
        next.isActive = true
        return next
    }

    static func filtering(_ snap: SidebarTopBarSnapshot) -> Bool { snap.filter.isActive || snap.sort != .manual }

    func apply(_ snap: SidebarTopBarSnapshot) {
        if self.snap == nil { renderFloatEntries() }
        guard snap != self.snap else { return }
        self.snap = snap
        let filtering = Self.filtering(snap)
        filterButton.iconImage = NativePanePalette.symbol(
            filtering ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle",
            size: 13, weight: .medium)
        filterButton.titleColor = filtering ? SidebarInk.accent : NativePanePalette.mutedText
        filterButton.needsDisplay = true
        guard !onlyFilterMenu else { return }
        filterButton.isHidden = !filtering
        filterWidth?.constant = filtering ? 22 : 0
        filterGap?.constant = filtering ? 6 : 0
    }
}

@MainActor
final class CommandSearchButton: NSControl {
    var onTap: (() -> Void)?
    private var pressed = false { didSet { needsDisplay = true } }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 150, height: 26))
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(L10n.tr("Search or Run…"))
        setAccessibilityIdentifier("sidebar-command-search")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityPerformPress() -> Bool { onTap?(); return true }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: MacRadius.medium, yRadius: MacRadius.medium)
        SidebarInk.field.setFill()
        shape.fill()
        SidebarInk.hairline.setStroke()
        shape.lineWidth = 1
        shape.stroke()

        let muted = NativePanePalette.mutedText
        var x: CGFloat = 8
        if let icon = SidebarGlyphs.symbol("magnifyingglass", size: MacType.secondary, weight: .medium, color: muted) {
            let size = icon.size
            let rect = NSRect(x: x, y: floor((bounds.height - size.height) / 2), width: size.width, height: size.height)
            icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += ceil(size.width) + 6
        }
        let key = NSAttributedString(string: "⌘K", attributes: [.font: NSFont.systemFont(ofSize: MacType.caption), .foregroundColor: SidebarInk.faint])
        let keySize = key.size()
        let keyX = bounds.width - 8 - ceil(keySize.width)
        key.draw(at: NSPoint(x: keyX, y: floor((bounds.height - keySize.height) / 2)))

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let label = NSAttributedString(string: L10n.tr("Search or Run…"), attributes: [
            .font: NSFont.systemFont(ofSize: MacType.secondary), .foregroundColor: muted, .paragraphStyle: style,
        ])
        let labelHeight = ceil(label.size().height)
        let width = max(0, keyX - 2 - x)
        if width > 4 {
            label.draw(with: NSRect(x: x, y: floor((bounds.height - labelHeight) / 2), width: width, height: labelHeight),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        if pressed {
            NativePanePalette.text.withAlphaComponent(0.06).setFill()
            shape.fill()
        }
    }

    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseDragged(with event: NSEvent) {
        pressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }
    override func mouseUp(with event: NSEvent) {
        let fire = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if fire { onTap?() }
    }
}

///
///
@MainActor
struct SidebarFilterMenu {
    let model: WorkspaceModel
    let window: WindowState
    let snap: SidebarTopBarSnapshot

    private var filter: SessionFilter { snap.filter }

    private func edit(_ change: @escaping @Sendable (inout SessionFilter) -> Void) -> @MainActor () -> Void {
        let model = model, window = window
        return { model.updateFilter(in: window, change) }
    }

    private func toggle(_ menu: NativeActionHoldingMenu, _ title: String, _ on: Bool,
                        _ action: @escaping @MainActor () -> Void) {
        menu.addActionItem(title: title, checked: on) { action() }
    }

    func menu() -> NSMenu {
        let menu = TexoMenu.make("Sort and Filter")
        let model = model, window = window
        menu.addSection("Sort")
        for mode in SortMode.allCases {
            toggle(menu, mode.label, snap.sort == mode) { model.setSort(mode, in: window) }
        }
        menu.addSection("Filter")
        toggle(menu, "Only Waiting on Me", filter.onlyAttention, edit { $0.onlyAttention.toggle() })
        for level in SidebarLayout.Priority.allCases where level != .none {
            let on = filter.onlyPriority == level
            toggle(menu, L10n.tr("Show only “%@”", level.label), on, edit { $0.onlyPriority = on ? nil : level })
        }
        toggle(menu, "Only Agents", filter.onlyAgents, edit { $0.onlyAgents.toggle() })
        toggle(menu, "Only Web", filter.onlyWeb, edit { $0.onlyWeb.toggle() })
        let hiding = filter.hideSuspended, onlySuspended = filter.onlySuspended
        toggle(menu, "Hide Snoozed", hiding, edit {
            $0.hideSuspended = !hiding
            if !hiding { $0.onlySuspended = false }
        })
        toggle(menu, "Only Snoozed", onlySuspended, edit {
            $0.onlySuspended = !onlySuspended
            if !onlySuspended { $0.hideSuspended = false }
        })
        if !snap.knownTags.isEmpty {
            menu.addSubmenu(L10n.tr("Only Tagged")) { tagMenu in
                for tag in snap.knownTags {
                    let entry = tagMenu.addActionItem(title: tag, checked: filter.tags.contains(tag)) {
                        model.toggleFilterTag(tag, in: window)
                    }
                    entry.image = TagMenuLabel.swatch(snap.tagColors[tag])
                }
                if !filter.tags.isEmpty {
                    tagMenu.addSection("Manage")
                    tagMenu.addActionItem(title: "Clear Tag Filter", action: edit { $0.tags = [] })
                }
            }
        }
        menu.addSubmenu(L10n.tr("Only Status")) { statusMenu in
            for value in SidebarLayout.Status.allCases {
                let on = filter.onlyStatus == value
                toggle(statusMenu, L10n.tr("Show only “%@”", value.label), on, edit { $0.onlyStatus = on ? nil : value })
            }
        }
        return menu
    }
}
