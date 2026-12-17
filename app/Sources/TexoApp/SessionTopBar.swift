import SwiftUI
import AppKit
import Combine
import TexoCore

struct AgentDocument: Identifiable, Equatable {
    let id: String
    let title: String
    let url: String
    var session: Session? = nil
    var floatingTabID: UUID? = nil
    var isSaved: Bool { session != nil }
}

enum SessionPlace {
    static func directory(of session: Session) -> String? {
        let own: String?
        switch session.kind {
        case let .terminal(_, cwd, _, _): own = cwd
        case let .agentStream(_, cwd, _, _): own = cwd
        default: own = nil
        }
        if let own, !own.isEmpty { return own }
        guard let fallback = session.agent?.cwd, !fallback.isEmpty else { return nil }
        return fallback
    }

    static func machine(of session: Session, labels: [String: String] = [:]) -> String {
        guard let name = session.origin?.name else { return L10n.tr("This Mac") }
        return labels[name.lowercased()] ?? name
    }
}

// MARK: - Pure AppKit Session Menu Builder (Zero NSHostingMenu, Zero SwiftUI)

@MainActor
enum NativeSessionMenuBuilder {
    static func makeMenu(session: Session, model: WorkspaceModel, window: WindowState,
                         browserEnvironment: (() -> Void)? = nil) -> SnapshotMenu {
        let menu = TexoMenu.make("Session Menu")

        if session.archived {
            menu.addSection("Session")
            addProgramStatus(to: menu, session: session)
            menu.addActionItem(title: "Unarchive") { [weak model] in
                Task { await model?.restoreArchived(session: session.id) }
            }
            menu.addSection("Danger Zone")
            menu.addActionItem(title: "Delete Session…") { [weak model] in
                model?.requestDelete(session)
            }
            return SnapshotMenu(of: menu)
        }

        let layout = model.layout(in: window)
        menu.addSection("Session")
        addProgramStatus(to: menu, session: session)
        if let browserEnvironment {
            menu.addActionItem(title: L10n.tr("Browser Environment"),
                               toolTip: L10n.tr("Reuse an existing page and sign-in; view task bindings and leases"),
                               action: browserEnvironment)
        }
        if session.id == model.rightSessionID(in: window) {
            menu.addActionItem(title: "Collapse Right Pane") { [weak model] in
                model?.closeRightColumn(in: window)
            }
        } else {
            menu.addActionItem(title: "Open in Right Pane") { [weak model] in
                model?.pinToRightColumn(session, in: window)
            }
        }

        if session.isAgentSession {
            let changes = model.changes(for: session)
            if !changes.isEmpty {
                menu.addSubmenu(L10n.tr("Review changes (%lld)", changes.count)) { files in
                    for file in changes {
                        files.addActionItem(title: "\(file.status.symbol)  \(file.path)") { [weak model] in
                            model?.openChange(file, of: session.id)
                        }
                    }
                }
            }
        }
        if case .agentStream = session.kind {
            menu.addActionItem(title: "New Subsession…") { [weak model] in
                guard let model else { return }
                model.promptForNewSession(
                    in: model.layout(in: window).placement[session.id],
                    window: window,
                    parentSession: session
                )
            }
            menu.addActionItem(
                title: "Open Document",
                toolTip: "Look things up in the floating browser and quote pages or selected text into this session's draft"
            ) { [weak model] in
                model?.openDocuments(for: session.id, in: window)
            }
        }

        if case .web = session.kind {
            menu.addActionItem(title: "Open in Global Browser") { [weak model] in
                model?.openInFloatingBrowser(session, in: window)
            }
        }

        menu.addActionItem(title: L10n.tr("Rename")) { [weak model] in
            model?.renamingSession = session.id
        }

        let hasNote = !model.noteText(of: session.id).isEmpty
        menu.addActionItem(title: hasNote ? "Edit Note…" : "Note…") { [weak model] in
            model?.notingSession = session.id
        }

        if session.renamed {
            menu.addActionItem(title: "Restore Automatic Name") { [weak model] in
                Task { await model?.restoreAutomaticName(session: session.id) }
            }
        }

        if session.canFork {
            menu.addActionItem(
                title: "Fork",
                toolTip: "Start a new session from this conversation as it stands: history is copied, and this one is untouched"
            ) { [weak model] in
                Task { await model?.forkSession(session.id) }
            }
        }

        if session.offersTUIView {
            let mode = model.tuiViewMode(of: session.id, in: window)
            menu.addActionItem(
                title: mode == .terminal ? "Switch to Panel View" : "Switch to Terminal View",
                toolTip: "The terminal view attaches to the same official Claude in this session's tmux; it does not start another process"
            ) { [weak model] in
                model?.setTUIViewMode(mode == .terminal ? .panel : .terminal, of: session.id, in: window)
            }
        } else if model.presentedExecution(for: session, in: window)?.id == session.id,
           let switchTarget = model.tuiSwitchTarget(for: session) {
            switch switchTarget {
            case let .returnToPanel(panel):
                menu.addActionItem(
                    title: "Back to Panel",
                    toolTip: "Switch back to the native conversation panel (full history preserved)"
                ) { [weak model] in
                    guard let model else { return }
                    model.reveal(panel)
                }
            }
        }

        if let agent = model.agentStreamModel(for: session), agent.panelCapabilities.supports(.diagnosticExport) {
            menu.addActionItem(title: "View Agent Log…") { [weak agent] in
                guard let agent else { return }
                NativeCtxAgentLogsSheet.present(sessionID: agent.sessionID, remote: agent.agentRemote, in: NSApp.keyWindow)
            }
        }

        if let url = session.url, url != WebAddress.blank {
            menu.addActionItem(title: "Set as Home Page") { [weak model] in
                model?.setHomePage(fromSession: session)
            }
        }

        if case .web = session.kind, model.settings.hasWebProfiles {
            menu.addSubmenu(
                L10n.tr("Web Profiles"),
                toolTip: "Switching profiles reloads this page: half-filled forms and back/forward history are lost"
            ) { profSub in
                profSub.addActionItem(
                    title: AppSettings.defaultWebProfileName,
                    checked: session.webProfile == nil
                ) { [weak model] in
                    guard session.webProfile != nil else { return }
                    Task { await model?.setWebProfile(nil, for: session.id) }
                }
                for profile in model.settings.webProfiles {
                    let token = profile.token
                    profSub.addActionItem(
                        title: profile.name,
                        checked: session.webProfile == token
                    ) { [weak model] in
                        guard session.webProfile != token else { return }
                        Task { await model?.setWebProfile(token, for: session.id) }
                    }
                }
            }
        }

        menu.addSection("Flag")
        // Status submenu
        let currentStatus = model.status(of: session.id, in: window)
        menu.addSubmenu(L10n.tr("Status")) { statusSub in
            for st in SidebarLayout.Status.allCases {
                let label = st == .waiting ? "Waiting" : st.label
                statusSub.addActionItem(
                    title: label,
                    checked: currentStatus == st,
                    image: NativePanePalette.statusIcon(for: st, size: 15)
                ) { [weak model] in
                    model?.setStatus(st, for: session.id, in: window)
                }
            }
            statusSub.addSection("Clear")
            statusSub.addActionItem(title: "Not Set", checked: currentStatus == nil) { [weak model] in
                model?.setStatus(nil, for: session.id, in: window)
            }
        }

        // Priority submenu
        let currentPriority = layout.priorityOf(session.id)
        menu.addSubmenu(L10n.tr("Priority")) { prioSub in
            for prio in SidebarLayout.Priority.allCases {
                prioSub.addActionItem(title: prio.label, checked: currentPriority == prio) { [weak model] in
                    model?.setPriority(prio, for: session.id)
                }
            }
        }

        // Tags submenu
        let activeTags = layout.tags(of: session.id)
        menu.addSubmenu(L10n.tr("Tag")) { tagSub in
            for tag in layout.allTags {
                tagSub.addActionItem(
                    title: tag,
                    checked: activeTags.contains(tag),
                    image: TagMenuLabel.swatch(layout.tagColor(tag))
                ) { [weak model] in
                    model?.toggleTag(tag, for: session.id, in: window)
                }
            }
            if !layout.allTags.isEmpty { tagSub.addSection("Manage") }
            tagSub.addActionItem(title: "New Tag…") { [weak model] in
                model?.beginTagging(session.id, in: window)
            }
        }
        let suspended = model.isSuspended(session.id, in: window)
        menu.addActionItem(
            title: suspended ? "Unsnooze" : "Snooze",
            toolTip: "Snoozing only hides it; the process keeps running. Unlike archiving."
        ) { [weak model] in
            model?.setSuspended(!suspended, for: session.id, in: window)
        }

        menu.addSection("Move")


        // Move to folder submenu
        let payload = DragPayload.session(session.id)
        let targets = layout.moveTargets(for: payload)
        let currentContainer = layout.container(of: payload)
        let atRoot = currentContainer == nil
        if !targets.isEmpty || !atRoot {
            menu.addSubmenu(L10n.tr("Move to…")) { moveSub in
                moveSub.addActionItem(title: "Top Level", enabled: !atRoot) { [weak model] in
                    model?.move(payload, intoFolder: nil)
                }
                if !targets.isEmpty { moveSub.addSection("Folders") }
                for target in targets {
                    let targetID = target.id
                    moveSub.addActionItem(title: target.label, enabled: targetID != currentContainer) { [weak model] in
                        model?.move(payload, intoFolder: targetID)
                    }
                }
            }
        }

        // Move to workspace submenu
        if model.workspaces.list.count > 1 {
            let curWS = model.workspaceID(of: window)
            menu.addSubmenu(L10n.tr("Move to Workspace")) { wsSub in
                for ws in model.workspaces.list {
                    let wsID = ws.id
                    wsSub.addActionItem(title: ws.name, enabled: wsID != curWS) { [weak model] in
                        model?.move(payload, toWorkspace: wsID)
                    }
                }
            }
        }

        menu.addSection("Danger Zone")
        if session.isAgentSession, !session.touched.isEmpty {
            menu.addActionItem(
                title: L10n.tr("Clear change history (%lld)", session.touched.count),
                toolTip: "Starts recording from now. Files themselves are untouched"
            ) { [weak model] in
                model?.requestClearTouched(session)
            }
        }

        if session.isAgentSession {
            menu.addActionItem(title: "Archive") { [weak model] in
                model?.requestArchive(session)
            }
            menu.addActionItem(title: "Delete Session…") { [weak model] in
                model?.requestDelete(session)
            }
        } else {
            menu.addActionItem(title: "End Session") { [weak model] in
                model?.requestClose(session)
            }
        }

        return SnapshotMenu(of: menu)
    }

    private static func addProgramStatus(to menu: NativeActionHoldingMenu, session: Session) {
        guard !session.programRecords.isEmpty else { return }
        menu.addActionItem(title: "Program Status…") {
            guard let parent = NSApp.keyWindow else { return }
            let scroll = NSTextView.scrollableTextView()
            scroll.frame.size = NSSize(width: 460, height: 240)
            if let text = scroll.documentView as? NSTextView {
                text.isEditable = false
                text.string = session.programRecords.map(\.detail).joined(separator: "\n\n")
            }
            let alert = NSAlert()
            alert.messageText = session.displayName
            alert.informativeText = "Program Status"
            alert.accessoryView = scroll
            alert.addButton(withTitle: "Close")
            alert.beginSheetModal(for: parent)
        }
    }
}

// MARK: - Pure AppKit Session Menu Button (`⋯`)

@MainActor
final class NativeSessionMenuButtonView: NSView {
    var browserEnvironment: (() -> Void)?
    var sessionID: String
    var fallbackSession: Session?
    var model: WorkspaceModel
    var windowState: WindowState?

    private let button = NativeCustomButton(frame: NSRect(x: 0, y: 0, width: 26, height: 22))
    private var anchor: MenuAnchor!
    override var isFlipped: Bool { true }

    init(sessionID: String, fallback: Session?, model: WorkspaceModel) {
        self.sessionID = sessionID
        self.fallbackSession = fallback
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 22))

        anchor = button.attachMenuAnchor()
        button.shapeStyle = .circle
        button.hoverFill = NSColor(AppTheme.surfaceHover)
        button.iconImage = NativePanePalette.symbol("ellipsis", size: MacType.secondary, weight: .semibold, color: NSColor(AppTheme.mutedText))
        button.toolTip = "What you can do with this session"
        button.accessibilityCustomLabel = "Session Menu"
        button.onTap = { [weak self] in self?.presentMenu() }
        addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 26, height: 22) }

    override func layout() {
        super.layout()
        let side = min(bounds.width, bounds.height)
        button.frame = bounds.insetBy(dx: (bounds.width - side) / 2, dy: (bounds.height - side) / 2)
    }

    func makeSessionMenu() -> NSMenu? {
        guard let current = model.session(withID: sessionID) ?? fallbackSession else { return nil }
        return NativeSessionMenuBuilder.makeMenu(session: current, model: model, window: windowState ?? model.activeWindow,
                                                 browserEnvironment: isHidden ? nil : browserEnvironment)
    }

    private func presentMenu() {
        if let menu = makeSessionMenu() { anchor.popUp(menu) }
    }
}

// MARK: - Pure AppKit Window Chrome Drag Area & Diff Chip

@MainActor
private final class NativeTopBarDragArea: NSView {
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2 else {
            window?.performDrag(with: event)
            return
        }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }
}

@MainActor
private final class NativeDiffChipView: NativeSurfaceView {
    private let label = NativeLabel.make(font: .systemFont(ofSize: MacType.caption, weight: .medium), color: NativePanePalette.text, lines: 1, breakMode: .byTruncatingHead)
    private let closeBtn = NativeCustomButton(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cornerRadius = MacRadius.medium
        borderWidth = 1
        addSubview(label)

        closeBtn.shapeStyle = .circle
        closeBtn.hoverFill = NativePanePalette.text.withAlphaComponent(0.08)
        closeBtn.toolTip = "Go to this session (⌘1)"
        addSubview(closeBtn)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(path: String, onClose: @escaping () -> Void) -> CGFloat {
        fillColor = NSColor(AppTheme.surface)
        borderColor = NSColor(AppTheme.hairline)
        toolTip = path

        let dirRaw = (path as NSString).deletingLastPathComponent
        let dir = dirRaw.isEmpty ? "" : dirRaw + "/"
        let name = (path as NSString).lastPathComponent
        let font = NSFont.systemFont(ofSize: MacType.caption, weight: .medium)
        let attr = NSMutableAttributedString(string: dir, attributes: [
            .font: font, .foregroundColor: NSColor(AppTheme.mutedText)
        ])
        attr.append(NSAttributedString(string: name, attributes: [
            .font: font, .foregroundColor: NSColor(AppTheme.text)
        ]))
        label.attributedStringValue = attr
        label.sizeToFit()

        closeBtn.iconImage = NativePanePalette.symbol("xmark", size: MacIcon.small, weight: .semibold, color: NSColor(AppTheme.mutedText))
        closeBtn.onTap = onClose

        let textW = min(220, ceil(label.frame.width))
        let textH = ceil(label.frame.height)
        let chipW = 9 + textW + 6 + 14 + 9
        label.frame = NSRect(x: 9, y: floor((26 - textH) * 0.5), width: textW, height: textH)
        closeBtn.frame = NSRect(x: 9 + textW + 6, y: 6, width: 14, height: 14)
        return chipW
    }
}


@MainActor
final class NativeTUIViewModeSwitch: NativeSurfaceView {
    private let panelButton = NativeCustomButton(frame: .zero)
    private let terminalButton = NativeCustomButton(frame: .zero)
    private(set) var mode: TUIViewMode = .terminal
    var onSelect: ((TUIViewMode) -> Void)?

    static let height: CGFloat = 22
    private static let inset: CGFloat = 2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cornerRadius = MacRadius.medium
        borderWidth = 1
        for (button, option) in [(panelButton, TUIViewMode.panel), (terminalButton, .terminal)] {
            button.shapeStyle = .rounded(MacRadius.small)
            button.horizontalPadding = 6
            button.spacing = 3
            button.titleFont = .systemFont(ofSize: MacType.caption, weight: .medium)
            button.onTap = { [weak self] in self?.onSelect?(option) }
            addSubview(button)
        }
        panelButton.titleText = L10n.tr("Panel")
        panelButton.toolTip = "The structured conversation panel (approvals, changes, and documents in one place)"
        panelButton.accessibilityCustomLabel = "Panel View"
        panelButton.identifier = NSUserInterfaceItemIdentifier("tui-view-mode-panel")
        panelButton.setAccessibilityIdentifier("tui-view-mode-panel")
        terminalButton.titleText = L10n.tr("Terminal")
        terminalButton.toolTip = "Use the official Claude Code UI: attaches to the same Claude in this session's tmux; no new process"
        terminalButton.accessibilityCustomLabel = "Terminal View"
        terminalButton.identifier = NSUserInterfaceItemIdentifier("tui-view-mode-terminal")
        terminalButton.setAccessibilityIdentifier("tui-view-mode-terminal")
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(L10n.tr("Panel / Terminal"))
        apply(mode: .terminal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(mode: TUIViewMode) {
        self.mode = mode
        fillColor = NSColor(AppTheme.surface)
        borderColor = NSColor(AppTheme.hairline)
        let muted = NSColor(AppTheme.mutedText)
        let text = NSColor(AppTheme.text)
        for (button, option, symbol) in [(panelButton, TUIViewMode.panel, "bubble.left.and.bubble.right"),
                                         (terminalButton, .terminal, "terminal")] {
            let selected = option == mode
            button.normalFill = selected ? NSColor(AppTheme.surfaceSelected) : .clear
            button.hoverFill = selected ? NSColor(AppTheme.surfaceSelected) : NSColor(AppTheme.surfaceHover)
            button.titleColor = selected ? text : muted
            button.iconImage = NativePanePalette.symbol(symbol, size: MacType.footnote, weight: .medium, color: selected ? text : muted)
            button.accessibilityCustomValue = selected ? "Selected" : nil
        }
        needsLayout = true
    }

    func fittingWidth() -> CGFloat {
        Self.inset * 2 + ceil(panelButton.fittingWidth()) + ceil(terminalButton.fittingWidth())
    }

    override func layout() {
        super.layout()
        let inner = bounds.height - Self.inset * 2
        let pw = ceil(panelButton.fittingWidth())
        let tw = ceil(terminalButton.fittingWidth())
        panelButton.frame = NSRect(x: Self.inset, y: Self.inset, width: pw, height: inner)
        terminalButton.frame = NSRect(x: Self.inset + pw, y: Self.inset, width: tw, height: inner)
    }
}

// MARK: - Pure AppKit SessionTopBarNSView

@MainActor
final class SessionTopBarNSView: NativeSurfaceView {
    private var session: Session
    private var model: WorkspaceModel
    private var column: WorkspaceModel.PaneColumn
    private var openedChange: WorkspaceModel.OpenedChange?
    private var remoteLabels: [String: String]
    var windowState: WindowState? {
        didSet { sessionMenuView.windowState = windowState }
    }

    private let titleField = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .semibold), color: NSColor(AppTheme.text), lines: 1, breakMode: .byTruncatingTail)
    private let folderIcon = NSImageView()
    private let folderLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NSColor(AppTheme.mutedText), lines: 1)
    private let machineIcon = NSImageView()
    private let machineLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NSColor(AppTheme.mutedText), lines: 1)
    private let dragArea = NativeTopBarDragArea(frame: .zero)

    private var diffChip: NativeDiffChipView?
    private let tuiSwitchButton = NativeCustomButton(frame: .zero)
    private let viewModeSwitch = NativeTUIViewModeSwitch(frame: .zero)
    private let changesButton = NativeCustomButton(frame: .zero)
    private var changesMenuAnchor: MenuAnchor!
    private let sessionMenuView: NativeSessionMenuButtonView
    private var closeColumnButton: NativeCustomButton?
    private let inspectorButton = NativeCustomButton(frame: .zero)
    private var inspectorSubscription: AnyCancellable?
    private var inspectorWidthSubscription: AnyCancellable?
    private var inspectorFloatingSubscription: AnyCancellable?
    private let toolGroup = MacToolbarPlate(frame: .zero)
    private let updateControl: MacUpdateToolbarButton
    private let inspectorColumn = NativeSurfaceView(frame: .zero)
    private let inspectorColumnEdge = NativeSurfaceView(frame: .zero)

    init(
        session: Session,
        model: WorkspaceModel,
        column: WorkspaceModel.PaneColumn,
        openedChange: WorkspaceModel.OpenedChange?,
        remoteLabels: [String: String],
        updater: MacAppUpdate? = nil
    ) {
        self.session = session
        self.model = model
        self.column = column
        self.openedChange = openedChange
        self.remoteLabels = remoteLabels
        self.sessionMenuView = NativeSessionMenuButtonView(sessionID: session.id, fallback: session, model: model)
        self.updateControl = MacUpdateToolbarButton(model: model, updater: updater)
        super.init(frame: NSRect(x: 0, y: 0, width: 720, height: AppTheme.topBarHeight))

        fillColor = MacShell.glass ? .clear : NSColor(AppTheme.canvas)

        addSubview(titleField)
        addSubview(folderIcon)
        addSubview(folderLabel)
        addSubview(machineIcon)
        addSubview(machineLabel)
        addSubview(dragArea)

        changesMenuAnchor = changesButton.attachMenuAnchor()
        changesButton.shapeStyle = .rounded(MacRadius.medium)
        changesButton.hoverFill = NSColor(AppTheme.surfaceHover)
        changesButton.borderStroke = NSColor(AppTheme.hairline)
        changesButton.borderWidth = 1
        changesButton.horizontalPadding = 10
        changesButton.spacing = 4
        changesButton.titleFont = .systemFont(ofSize: MacType.secondary)
        changesButton.toolTip = "Review file changes in this session"
        changesButton.setAccessibilityIdentifier("agent-review-changes")
        changesButton.onTap = { [weak self] in self?.presentChangesMenu() }

        tuiSwitchButton.shapeStyle = .rounded(MacRadius.small)
        tuiSwitchButton.hoverFill = NSColor(AppTheme.surfaceHover)
        tuiSwitchButton.horizontalPadding = 5
        tuiSwitchButton.spacing = 4
        tuiSwitchButton.titleFont = .systemFont(ofSize: MacType.caption, weight: .medium)

        addSubview(sessionMenuView)

        inspectorButton.shapeStyle = .capsule
        inspectorButton.hoverFill = NSColor(AppTheme.surfaceHover)
        inspectorButton.setAccessibilityIdentifier("agent-inspector-toggle")
        inspectorButton.onTap = { [weak self] in
            guard let self else { return }
            AgentInspectorPreference.shared.toggle(
                inPaneWidth: max(120, self.bounds.width),
                target: self.floatingTarget
            )
        }
        inspectorSubscription = AgentInspectorPreference.shared.$visible
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncAndLayout()
                self?.superview?.needsLayout = true
            }
        inspectorWidthSubscription = AgentInspectorPreference.shared.$width
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncAndLayout()
                self?.superview?.needsLayout = true
            }
        inspectorFloatingSubscription = AgentInspectorPreference.shared.$floatingTarget
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncAndLayout()
                self?.superview?.needsLayout = true
            }
        updateControl.onVisibilityChange = { [weak self] in
            self?.syncAndLayout()
        }
        syncAndLayout()
    }

    func syncUpdateControl() {
        updateControl.syncUpdateButton()
        syncAndLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: AppTheme.topBarHeight)
    }

    private var isAgentStream: Bool {
        if case .agentStream = session.kind { return true }
        return false
    }

    private var showsInspector: Bool { session.supportsInspector }

    private var floatingTarget: AgentInspectorFloatingTarget {
        AgentInspectorFloatingTarget(
            windowID: (windowState ?? model.activeWindow).id,
            column: column,
            sessionID: session.id
        )
    }

    func update(
        session: Session,
        model: WorkspaceModel,
        column: WorkspaceModel.PaneColumn,
        openedChange: WorkspaceModel.OpenedChange?,
        remoteLabels: [String: String],
        windowState: WindowState?
    ) {
        self.session = session
        self.model = model
        self.column = column
        self.openedChange = openedChange
        self.remoteLabels = remoteLabels
        self.windowState = windowState

        sessionMenuView.sessionID = session.id
        sessionMenuView.fallbackSession = session
        sessionMenuView.model = model
        sessionMenuView.windowState = windowState
        syncAndLayout()
    }

    private func presentChangesMenu() {
        let menu = TexoMenu.make("File Changes")
        let sid = session.id
        let files = model.changes(for: session)
        for file in files {
            menu.addActionItem(title: "\(file.status.symbol)  \(file.path)") { [weak model] in
                model?.openChange(file, of: sid)
            }
        }
        if files.isEmpty {
            let item = NSMenuItem(title: L10n.tr("No file changes yet"), action: nil, keyEquivalent: "")
            item.isEnabled = false; menu.addItem(item)
        }
        changesMenuAnchor.popUp(SnapshotMenu(of: menu))
    }

    override func layout() {
        super.layout()
        syncAndLayout()
    }

    var splitOpen: Bool {
        if column == .right { return true }
        guard let windowState else { return false }
        return model.rightSession(in: windowState) != nil
    }

    func syncAndLayout() {
        let w = max(120, bounds.width)
        let h = AppTheme.topBarHeight
        let midY = h * 0.5
        let muted = NSColor(AppTheme.mutedText)
        let textCol = NSColor(AppTheme.text)
        fillColor = MacShell.glass ? .clear : NSColor(AppTheme.canvas)

        let inspectorWidth = AgentInspectorPreference.shared.width(forPaneWidth: w)
        let columnX = w - inspectorWidth
        let showsColumn = showsInspector && AgentInspectorPreference.shared.shows(inPaneWidth: w)
        if showsColumn, splitOpen {
            inspectorColumn.removeFromSuperview()
            inspectorColumnEdge.fillColor = NSColor(AppTheme.shellEdge)
            inspectorColumnEdge.frame = NSRect(x: columnX, y: 0, width: 1, height: h)
            if inspectorColumnEdge.superview !== self { addSubview(inspectorColumnEdge, positioned: .below, relativeTo: nil) }
        } else if showsColumn, !MacShell.glass {
            inspectorColumn.fillColor = NSColor(AppTheme.sidebar)
            inspectorColumnEdge.fillColor = NSColor(AppTheme.shellEdge)
            inspectorColumn.frame = NSRect(x: columnX, y: 0, width: inspectorWidth, height: h)
            inspectorColumnEdge.frame = NSRect(x: columnX, y: 0, width: 1, height: h)
            if inspectorColumn.superview !== self { addSubview(inspectorColumn, positioned: .below, relativeTo: nil) }
            if inspectorColumnEdge.superview !== self { addSubview(inspectorColumnEdge, positioned: .above, relativeTo: inspectorColumn) }
        } else {
            inspectorColumn.removeFromSuperview()
            inspectorColumnEdge.removeFromSuperview()
        }

        // 1. Right-side controls (strictly integer-aligned from w - 14 leftward)
        var rightX = w - 14

        if column == .right {
            let closeBtn = closeColumnButton ?? {
                let b = NativeCustomButton(frame: .zero)
                b.shapeStyle = .rounded(MacRadius.small)
                b.hoverFill = NSColor(AppTheme.surfaceHover)
                b.toolTip = "Collapse the right pane (⌘W). The session keeps running and stays in the sidebar."
                b.accessibilityCustomLabel = "Collapse Right Pane"
                return b
            }()
            closeColumnButton = closeBtn
            closeBtn.iconImage = NativePanePalette.symbol("arrow.right.to.line", size: MacType.footnote, weight: .semibold, color: muted)
            closeBtn.onTap = { [weak self] in
                guard let self else { return }
                self.model.closeRightColumn(in: self.windowState ?? self.model.activeWindow)
            }
            if closeBtn.superview !== self { addSubview(closeBtn) }
            rightX -= 22
            closeBtn.frame = NSRect(x: floor(rightX), y: floor(midY - 11), width: 22, height: 22)
            rightX -= 12
        } else {
            closeColumnButton?.removeFromSuperview()
        }

        // Session `⋯` menu button (anchor #2 for Agent, #1 for Terminal)
        rightX -= 28
        sessionMenuView.frame = NSRect(x: floor(rightX), y: floor(midY - 13), width: 28, height: 26)

        let groupRight = sessionMenuView.frame.maxX
        if showsInspector {
            let on = AgentInspectorPreference.shared.isActive(inPaneWidth: w, target: floatingTarget)
            inspectorButton.iconImage = NativePanePalette.symbol("sidebar.right", size: MacType.list, weight: .regular,
                                                                 color: on ? textCol : muted)
            inspectorButton.normalFill = on ? NSColor(AppTheme.surfaceSelected) : .clear
            inspectorButton.toolTip = on ? "Collapse session info on the right" : "Show session info and the first prompt on the right"
            inspectorButton.accessibilityCustomLabel = on ? "Collapse Session Info" : "Show Session Info"
            rightX -= 4 + 28
            inspectorButton.frame = NSRect(x: floor(rightX), y: floor(midY - 13), width: 28, height: 26)
            if inspectorButton.superview !== self { addSubview(inspectorButton) }
        } else {
            inspectorButton.removeFromSuperview()
        }
        let left = showsInspector ? inspectorButton.frame.minX : sessionMenuView.frame.minX
        let groupHeight = MacShell.toolGroupHeight
        toolGroup.frame = NSRect(x: floor(left - 5), y: floor(midY - groupHeight / 2), width: ceil(groupRight - left + 10), height: groupHeight)
        if toolGroup.superview !== self { addSubview(toolGroup, positioned: .below, relativeTo: sessionMenuView) }
        rightX -= 4

        let showsUpdate = (column == .right || !splitOpen) && updateControl.showsControl
        if showsUpdate {
            let updateSize = MacUpdateToolbarButton.diameter
            let updateX = floor(toolGroup.frame.minX - DesignTokens.Space.small - updateSize)
            updateControl.frame = NSRect(x: updateX, y: floor(midY - updateSize / 2), width: updateSize, height: updateSize)
            if updateControl.superview !== self {
                addSubview(updateControl, positioned: .below, relativeTo: sessionMenuView)
            }
            rightX = updateX
        } else {
            updateControl.removeFromSuperview()
        }

        viewModeSwitch.removeFromSuperview()
        tuiSwitchButton.removeFromSuperview()

        let changeCount = isAgentStream ? model.changes(for: session).count : 0
        if changeCount > 0 {
            changesButton.iconImage = nil
            changesButton.titleColor = textCol
            changesButton.titleText = L10n.tr("Changes %lld", changeCount)
            let cw = ceil(changesButton.fittingWidth())
            rightX -= 10 + cw
            changesButton.frame = NSRect(x: floor(rightX), y: floor(midY - 13), width: cw, height: 26)
            if changesButton.superview !== self { addSubview(changesButton, positioned: .below, relativeTo: sessionMenuView) }
        } else { changesButton.removeFromSuperview() }

        // DiffChip
        if let opened = openedChange {
            let chip = diffChip ?? NativeDiffChipView(frame: .zero)
            diffChip = chip
            let cw = ceil(chip.configure(path: opened.path) { [weak model] in model?.closeChange() })
            rightX -= 12 + cw
            chip.frame = NSRect(x: floor(rightX), y: floor(midY - 13), width: cw, height: 26)
            if chip.superview !== self {
                addSubview(chip, positioned: .below, relativeTo: sessionMenuView)
            }
        } else {
            diffChip?.removeFromSuperview()
        }

        // 2. Place (Folder + Machine) — high layout priority, never squeezed by long title!
        var placeWidth: CGFloat = 0
        var dirName: String? = nil
        var dirHelp: String? = nil
        let machName = SessionPlace.machine(of: session, labels: remoteLabels)
        let machHelp = session.origin.map { L10n.tr("Runs on %@", remoteLabels[$0.name.lowercased()] ?? $0.name) } ?? "Runs on this machine"

        if isAgentStream {
            if let dir = SessionPlace.directory(of: session) {
                dirName = (dir as NSString).lastPathComponent
                dirHelp = Files.shortenHome(dir)
            }
            folderIcon.isHidden = true
            machineIcon.isHidden = true
            machineLabel.isHidden = true
            folderLabel.font = .systemFont(ofSize: MacType.caption)
            folderLabel.textColor = muted
            folderLabel.stringValue = [dirName, machName].compactMap { $0 }.joined(separator: " · ")
            folderLabel.toolTip = [dirHelp, machHelp].compactMap { $0 }.joined(separator: "\n")
            folderLabel.sizeToFit()
            folderLabel.isHidden = false
            placeWidth += ceil(folderLabel.frame.width)
        } else {
            folderIcon.isHidden = true
            folderLabel.isHidden = true
            machineIcon.isHidden = true
            machineLabel.isHidden = true
        }

        // 3. Title + Place + WindowChromeArea (min 12pt)
        let statePrefix: String
        switch session.state {
        case .busy: statePrefix = L10n.tr("Running")
        case let .waiting(why) where AttentionQueue.kind(of: session.state) == .review: statePrefix = why ?? ""
        case .waiting: statePrefix = L10n.tr("Waiting for you")
        case .exited(0): statePrefix = "Exited"
        case .exited: statePrefix = "Failed"
        default: statePrefix = ""
        }
        titleField.textColor = textCol
        titleField.stringValue = session.displayName
        titleField.toolTip = statePrefix.isEmpty ? session.displayName : "\(statePrefix) · \(session.displayName)"
        titleField.sizeToFit()
        let naturalTitleW = ceil(titleField.frame.width)
        let titleH = ceil(titleField.frame.height)

        if showsColumn { rightX = min(rightX, columnX) }
        let leftStart: CGFloat = 14
        let minDragW: CGFloat = 12
        let placeReservation: CGFloat = isAgentStream ? (10 + placeWidth) : 0
        let maxTitleW = max(16, floor(rightX - 12 - minDragW - placeReservation - leftStart))
        let titleW = min(naturalTitleW, maxTitleW)
        titleField.frame = NSRect(x: leftStart, y: floor(midY - titleH * 0.5), width: titleW, height: titleH)

        var cursorX = floor(leftStart + titleW)
        if isAgentStream {
            cursorX += 10
            let flW = ceil(folderLabel.frame.width)
            let flH = ceil(folderLabel.frame.height)
            folderLabel.frame = NSRect(x: cursorX, y: floor(midY - flH * 0.5), width: flW, height: flH)
            cursorX += flW
        }

        let dragX = cursorX + 12
        let dragW = max(minDragW, floor(rightX - 12 - dragX))
        dragArea.frame = NSRect(x: dragX, y: 0, width: dragW, height: h)
        needsDisplay = true
    }
}
