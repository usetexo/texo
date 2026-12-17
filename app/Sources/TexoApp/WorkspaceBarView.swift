import AppKit
import TexoCore

///
///
///
@MainActor
final class WorkspaceBarView: NSView {
    static let height: CGFloat = 44

    private let model: WorkspaceModel
    private let windowState: WindowState
    private var snap: WorkspaceBarSnapshot?
    private let chipsScroll = NSScrollView()
    private let chips = ToolKit.hstack([], spacing: DesignTokens.Space.tight)
    private var chipsWidth: [NSLayoutConstraint] = []

    init(model: WorkspaceModel, window: WindowState) {
        self.model = model
        self.windowState = window
        super.init(frame: NSRect(x: 0, y: 0, width: 264, height: 44))

        chipsScroll.drawsBackground = false
        chipsScroll.hasHorizontalScroller = false
        chipsScroll.hasVerticalScroller = false
        chipsScroll.horizontalScrollElasticity = .allowed
        chipsScroll.verticalScrollElasticity = .none
        chipsScroll.borderType = .noBorder
        chipsScroll.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedClipDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(chips)
        chipsScroll.documentView = document
        NSLayoutConstraint.activate([
            chips.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            chips.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            chips.topAnchor.constraint(equalTo: document.topAnchor),
            chips.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.topAnchor.constraint(equalTo: chipsScroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: chipsScroll.contentView.leadingAnchor),
            document.heightAnchor.constraint(equalTo: chipsScroll.contentView.heightAnchor),
            chipsScroll.heightAnchor.constraint(equalToConstant: WorkspaceChipView.height),
        ])

        let plus = NativeCustomButton(frame: .zero)
        plus.iconImage = NativePanePalette.symbol("plus", size: MacType.footnote, weight: .bold)
        plus.titleColor = NativePanePalette.mutedText
        plus.hoverTitleColor = NativePanePalette.text
        plus.shapeStyle = .rounded(MacRadius.medium)
        plus.hoverFill = SidebarInk.surfaceHover
        plus.horizontalPadding = 7
        plus.toolTip = "New Workspace"
        plus.accessibilityCustomLabel = "New Workspace"
        plus.translatesAutoresizingMaskIntoConstraints = false
        plus.widthAnchor.constraint(equalToConstant: 24).isActive = true
        plus.heightAnchor.constraint(equalToConstant: WorkspaceChipView.height).isActive = true
        plus.onTap = { [weak model] in model?.newWorkspace() }

        for view in [chipsScroll, plus] as [NSView] { addSubview(view) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            chipsScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            plus.leadingAnchor.constraint(greaterThanOrEqualTo: chipsScroll.trailingAnchor, constant: MacSpace.x6),
            plus.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            chipsScroll.centerYAnchor.constraint(equalTo: centerYAnchor),
            plus.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private final class FlippedClipDocument: NSView {
        override var isFlipped: Bool { true }
    }

    func apply(_ snap: WorkspaceBarSnapshot) {
        if snap != self.snap {
            let previousCurrent = self.snap?.currentID
            self.snap = snap
            rebuildChips(snap)
            if previousCurrent != snap.currentID || snap.renaming != nil { scrollToFocus(snap) }
        }
    }

    private func rebuildChips(_ snap: WorkspaceBarSnapshot) {
        chips.arrangedSubviews.forEach { chips.removeArrangedSubview($0); $0.removeFromSuperview() }
        for chip in snap.chips {
            chips.addArrangedSubview(WorkspaceChipView(model: model, window: windowState, chip: chip) { [weak self] workspace in
                self?.menu(for: workspace) ?? NSMenu()
            })
        }
        chips.layoutSubtreeIfNeeded()
        NSLayoutConstraint.deactivate(chipsWidth)
        let natural = chips.fittingSize.width
        let fit = chipsScroll.widthAnchor.constraint(equalToConstant: natural)
        fit.priority = .init(200)
        chipsWidth = [fit, chipsScroll.widthAnchor.constraint(lessThanOrEqualToConstant: natural)]
        NSLayoutConstraint.activate(chipsWidth)
        chipsScroll.documentView?.setFrameSize(NSSize(width: natural, height: WorkspaceChipView.height))
    }

    private func scrollToFocus(_ snap: WorkspaceBarSnapshot) {
        let target = snap.renaming ?? snap.currentID
        DispatchQueue.main.async { [weak self] in
            guard let self, let chip = self.chips.arrangedSubviews
                .compactMap({ $0 as? WorkspaceChipView }).first(where: { $0.workspaceID == target }) else { return }
            chip.scrollToVisible(chip.bounds)
        }
    }

    func menu() -> NSMenu {
        let current = model.workspaces[model.workspaceID(of: windowState)] ?? model.workspaces.current
        return menu(for: current)
    }

    func menu(for workspace: Workspace) -> NSMenu {
        WorkspaceMenus(model: model) { [weak self] doomed in self?.confirmDelete(doomed) }.menu(for: workspace)
    }

    private func confirmDelete(_ workspace: Workspace) {
        guard let host = self.window ?? NSApp.keyWindow else { return }
        let id = workspace.id
        ConfirmSheet.present(.init(
            title: L10n.tr("Delete workspace “%@”?", workspace.name),
            message: L10n.tr("Its %lld sessions will move to the adjacent workspace and keep running. Groups and ordering will be lost.", workspace.members.count),
            action: "Delete"), in: host, onCancel: {}, onConfirm: { [weak model] in model?.removeWorkspace(id) })
    }
}

///
@MainActor
final class WorkspaceChipView: NSView, NSTextFieldDelegate {
    static let height: CGFloat = 26
    static let nameWidth: CGFloat = 68

    let workspaceID: String
    private let model: WorkspaceModel
    private let windowState: WindowState
    private let chip: WorkspaceBarSnapshot.Chip
    private let menuProvider: (Workspace) -> NSMenu
    private var hovering = false { didSet { needsDisplay = true } }
    private var editor: NSTextField?
    private var committed = false

    init(model: WorkspaceModel, window: WindowState, chip: WorkspaceBarSnapshot.Chip,
         menu: @escaping (Workspace) -> NSMenu) {
        self.model = model
        self.windowState = window
        self.chip = chip
        self.workspaceID = chip.workspace.id
        self.menuProvider = menu
        super.init(frame: NSRect(x: 0, y: 0, width: 60, height: Self.height))
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        widthAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true

        var items: [NSView] = []
        if chip.renaming {
            let field = NSTextField(string: chip.workspace.name)
            field.font = .systemFont(ofSize: MacType.secondary, weight: .semibold)
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.delegate = self
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 92).isActive = true
            editor = field
            items.append(field)
        } else {
            let name = ToolKit.label(chip.workspace.name, size: MacType.secondary, weight: chip.isCurrent ? .semibold : .regular,
                                     color: chip.isCurrent ? NativePanePalette.text : NativePanePalette.mutedText)
            name.widthAnchor.constraint(lessThanOrEqualToConstant: Self.nameWidth).isActive = true
            name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            items.append(name)
            if chip.inOtherWindow {
                items.append(ToolKit.icon("macwindow", size: MacIcon.small, color: NativePanePalette.mutedText))
            }
            if chip.waiting > 0 {
                let badge = CountBadge(count: chip.waiting, high: chip.highWaiting)
                badge.toolTip = L10n.tr("Waiting for you: %lld", chip.waiting)
                items.append(badge)
            }
        }
        let row = ToolKit.hstack(items, spacing: DesignTokens.Space.tight)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        toolTip = tooltip
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(chip.workspace.name + (chip.isCurrent ? L10n.tr(", current workspace") : ""))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
        if let editor {
            DispatchQueue.main.async { [weak self, weak editor] in
                guard let editor, self?.window != nil else { return }
                editor.window?.makeFirstResponder(editor)
                editor.currentEditor()?.selectAll(nil)
            }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private var tooltip: String {
        let key = chip.shortcut.map { "（⌘⌥\($0)）" } ?? ""
        let count = chip.sessions > 0 ? L10n.tr(", sessions: %lld", chip.sessions) : L10n.tr(", empty")
        if chip.inOtherWindow { return L10n.tr("“%@” is open in another window%@. Click to bring it forward.", chip.workspace.name, count) }
        if chip.isCurrent { return L10n.tr("Current workspace: %@%@", chip.workspace.name, count) }
        return L10n.tr("Switch to %@%@%@", chip.workspace.name, count, key)
    }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor? = chip.isCurrent ? SidebarInk.workspaceChip : (hovering ? SidebarInk.surfaceHover : nil)
        guard let color else { return }
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: MacRadius.medium, yRadius: MacRadius.medium).fill()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseUp(with event: NSEvent) {
        guard editor == nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if event.modifierFlags.contains(.control) { return }
        model.switchTo(workspace: chip.workspace.id, in: windowState)
    }

    override func accessibilityPerformPress() -> Bool {
        model.switchTo(workspace: chip.workspace.id, in: windowState)
        return true
    }

    override func rightMouseDown(with event: NSEvent) { popMenu(event) }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { popMenu(event) }
    }

    private func popMenu(_ event: NSEvent) {
        ContextMenuIsland.present(menuProvider(chip.workspace), event, self)
    }

    func controlTextDidEndEditing(_ notification: Notification) { commit() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            committed = true
            model.renamingWorkspace = nil
            return true
        }
        return false
    }

    private func commit() {
        guard !committed, let editor else { return }
        committed = true
        model.rename(workspace: chip.workspace.id, to: editor.stringValue)
    }

    final class CountBadge: NSView {
        private let text: String
        private let high: Bool
        init(count: Int, high: Bool) {
            text = count > 99 ? "99+" : "\(count)"
            self.high = high
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            let width = max(13, ceil(Self.attributed(text).size().width) + (count > 9 ? 6 : 0))
            widthAnchor.constraint(equalToConstant: width).isActive = true
            heightAnchor.constraint(equalToConstant: 13).isActive = true
        }
        required init?(coder: NSCoder) { fatalError() }
        static func attributed(_ text: String) -> NSAttributedString {
            let font = NSFont.monospacedDigitSystemFont(ofSize: MacType.micro, weight: .bold)
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: SidebarInk.sidebar])
        }
        override func draw(_ dirtyRect: NSRect) {
            (high ? SidebarInk.priorityHigh : SidebarInk.stateWaiting).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
            let string = Self.attributed(text)
            let size = string.size()
            string.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
        }
    }
}

///
@MainActor
struct WorkspaceMenus {
    let model: WorkspaceModel
    let confirmDelete: (Workspace) -> Void

    func menu(for workspace: Workspace) -> NSMenu {
        let menu = TexoMenu.make(workspace.name)
        let model = model
        let canDelete = model.workspaces.list.count > 1
        if canDelete { menu.addSection("Workspace") }
        menu.addSubmenu(L10n.tr("Workspace Default Folder")) { submenu in
            let owner = BindingOwner.workspace(workspace.id)
            addMachines(to: submenu, owner: owner, remote: nil, fallback: L10n.tr("Use Home Folder"))
            for remote in model.remotes.filter({ $0.state.isUp }) {
                addMachines(to: submenu, owner: owner, remote: remote.name,
                            fallback: L10n.tr("Use That Machine's Home Folder"))
            }
        }
        if model.settings.hasWebProfiles {
            menu.addSubmenu(L10n.tr("Web Profiles")) { submenu in
                let id = workspace.id
                let bound = workspace.webProfile
                submenu.addActionItem(title: AppSettings.defaultWebProfileName, checked: bound == nil) {
                    model.bindWebProfile(nil, toWorkspace: id)
                }
                for profile in model.settings.webProfiles {
                    submenu.addActionItem(title: profile.name, checked: bound == profile.token) {
                        model.bindWebProfile(profile.token, toWorkspace: id)
                    }
                }
            }
        }
        menu.addActionItem(title: "Open in New Window") {
            model.openInNewWindow(workspace: workspace.id)
        }
        menu.addActionItem(title: L10n.tr("Rename “%@”", workspace.name)) {
            let id = workspace.id
            model.afterMenusClose { model.renamingWorkspace = id }
        }
        menu.addActionItem(title: "New Workspace") {
            model.afterMenusClose { model.newWorkspace() }
        }
        if canDelete {
            let confirm = confirmDelete
            menu.addSection("Danger Zone")
            menu.addActionItem(title: L10n.tr("Delete “%@”…", workspace.name)) {
                model.afterMenusClose {
                    if workspace.members.isEmpty { model.removeWorkspace(workspace.id) } else { confirm(workspace) }
                }
            }
        }
        return menu
    }

    private func addMachines(to menu: NativeActionHoldingMenu, owner: BindingOwner, remote: String?, fallback: String) {
        let model = model
        let machine = remote.map { model.remoteLabel($0) } ?? L10n.tr("This Mac")
        let bound = model.boundCwd(of: owner, on: remote)
        let location = bound.map { self.display($0, on: remote) } ?? L10n.tr("Not Set · %@", fallback)
        menu.addActionItem(
            title: L10n.tr("%@: %@", machine, location),
            checked: bound != nil
        ) {
            if let remote { model.chooseRemoteCwd(for: owner, on: remote) } else { model.chooseCwd(for: owner) }
        }
        guard bound != nil else { return }
        let clear = menu.addActionItem(title: L10n.tr("Unbind %@", machine)) {
            if let remote { model.setRemoteCwd(nil, for: owner, on: remote) } else { model.clearCwd(for: owner) }
        }
        clear.indentationLevel = 1
    }

    private func display(_ path: String, on remote: String?) -> String {
        guard remote == nil else { return path }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}
