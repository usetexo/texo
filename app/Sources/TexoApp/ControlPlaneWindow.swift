import AppKit
import Combine
import TexoCore

struct ControlPlaneFolderChoice: Equatable, Sendable {
    let id: String
    let name: String
    let resolvedCwd: String?
}

struct ControlPlaneWorkspaceChoice: Equatable, Sendable {
    let id: String
    let name: String
    let cwd: String?
    let folders: [ControlPlaneFolderChoice]
}

@MainActor
final class ControlPlaneWindow: NSWindowController, NSWindowDelegate {
    private(set) static var current: ControlPlaneWindow?
    private(set) var presentation: ControlPlaneViewModel?

    private static var activeCreateSheet: ControlPlaneCreateSheet?

    static func workspaceChoices(for model: WorkspaceModel) -> [ControlPlaneWorkspaceChoice] {
        model.workspaces.list.map { ws in
            ControlPlaneWorkspaceChoice(
                id: ws.id,
                name: ws.name,
                cwd: ws.defaultCwd(),
                folders: ws.layout.folders.map { folder in
                    ControlPlaneFolderChoice(id: folder.id, name: folder.name, resolvedCwd: ws.resolvedCwd(of: folder.id))
                }
            )
        }
    }

    static func show(model: WorkspaceModel, from source: WindowState?, selectingTaskID: String? = nil) {
        if let current {
            if let selectingTaskID {
                current.presentation?.tab = .tasks
                current.presentation?.selection = selectingTaskID
                current.presentation?.refresh()
            }
            current.showWindow(nil); current.window?.makeKeyAndOrderFront(nil); return
        }
        let offline = !model.brokerLink.isConnected
        let vm = ControlPlaneViewModel(client: offline ? .localReadOnly(root: Paths.root()) : model.controlPlaneClient(),
            workspace: model.workspaceID(of: source ?? model.activeWindow), offline: offline)
        if let selectingTaskID {
            vm.tab = .tasks
            vm.selection = selectingTaskID
        }
        let choices = workspaceChoices(for: model)
        let controller = ControlPlaneWindow(presentation: vm, events: model.controlPlaneChanges,
            workspaceChoices: choices,
            openSession: { [weak model, weak source] id in model?.selectSession(id, in: source) })
        current = controller
        controller.showWindow(nil); controller.window?.makeKeyAndOrderFront(nil)
    }

    static func presentCreateSheet(
        model: WorkspaceModel,
        from source: WindowState?,
        folder: String? = nil,
        initialTitle: String? = nil,
        initialPrompt: String? = nil
    ) {
        let host = source ?? model.activeWindow
        let workspaceID = model.workspaceID(of: host)
        let offline = !model.brokerLink.isConnected
        let vm = ControlPlaneViewModel(
            client: offline ? .localReadOnly(root: Paths.root()) : model.controlPlaneClient(),
            workspace: workspaceID,
            offline: offline
        )
        let choices = workspaceChoices(for: model)
        let sheet = ControlPlaneCreateSheet(
            presentation: vm,
            workspaceChoices: choices,
            initialFolder: folder,
            initialTitle: initialTitle,
            initialPrompt: initialPrompt,
            onCreated: { [weak model, weak host] taskID in
                model?.refreshControlPlaneTasks()
                if let host {
                    model?.selectControlPlaneTask(taskID, in: host)
                }
            }
        )
        activeCreateSheet = sheet
        guard let sheetWindow = sheet.window else { return }
        if let parent = NSApp.keyWindow ?? NSApp.mainWindow {
            parent.beginSheet(sheetWindow) { _ in
                MainActor.assumeIsolated {
                    if Self.activeCreateSheet === sheet { Self.activeCreateSheet = nil }
                }
            }
        } else {
            sheet.showWindow(nil)
            sheetWindow.makeKeyAndOrderFront(nil)
        }
    }

    convenience init(presentation: ControlPlaneViewModel, events: PassthroughSubject<Void, Never>,
                     workspaces: [(String, String)] = [], openSession: @escaping (String) -> Void = { _ in }) {
        self.init(
            presentation: presentation,
            events: events,
            workspaceChoices: workspaces.map { ControlPlaneWorkspaceChoice(id: $0.0, name: $0.1, cwd: nil, folders: []) },
            openSession: openSession
        )
    }

    init(presentation: ControlPlaneViewModel, events: PassthroughSubject<Void, Never>,
         workspaceChoices: [ControlPlaneWorkspaceChoice], openSession: @escaping (String) -> Void = { _ in }) {
        let window = ToolWindow.make(title: "Tasks and Approvals", size: NSSize(width: 940, height: 640),
            minSize: NSSize(width: 760, height: 520))
        self.presentation = presentation
        super.init(window: window)
        window.delegate = self
        window.contentViewController = ControlPlaneViewController(presentation: presentation, workspaceChoices: workspaceChoices, openSession: openSession)
        // Installing a content controller can resize the window to its fitting size.
        window.setContentSize(NSSize(width: 940, height: 640))
        presentation.start(events: events)
    }
    required init?(coder: NSCoder) { fatalError() }
    func windowWillClose(_ notification: Notification) {
        if let sheet = window?.attachedSheet { window?.endSheet(sheet) }
        presentation?.stop()
        window?.contentViewController = nil; window?.contentView = nil
        presentation = nil
        if Self.current === self { Self.current = nil }
    }
}

@MainActor
final class ControlPlaneActionButton: NSButton {
    var perform: (() -> Void)?
    init(_ title: String, primary: Bool = false, action: @escaping () -> Void) {
        super.init(frame: .zero); self.title = title; perform = action
        bezelStyle = .rounded; font = .systemFont(ofSize: DesignTokens.TypeScale.list)
        target = self; self.action = #selector(activate)
        if primary { bezelColor = SidebarInk.accent }
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func activate() { perform?() }
}

@MainActor
private enum ControlPlaneStyle {
    static func label(_ text: String, size: CGFloat = DesignTokens.TypeScale.list, color: NSColor = SidebarInk.text) -> NSTextField {
        let v = NSTextField(wrappingLabelWithString: text); v.font = .systemFont(ofSize: size)
        v.textColor = color; v.isSelectable = true; v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }
    static func stack(_ views: [NSView] = [], vertical: Bool = true, spacing: CGFloat = DesignTokens.Space.small) -> NSStackView {
        let v = NSStackView(views: views); v.orientation = vertical ? .vertical : .horizontal
        v.alignment = vertical ? .leading : .centerY; v.spacing = spacing
        return v
    }
    static func tint(_ status: ControlPlaneTaskStatus) -> NSColor {
        switch status {
        case .needsAttention: SidebarInk.stateWaiting
        case .inReview: SidebarInk.accent
        case .running: SidebarInk.stateBusy
        case .done: SidebarInk.statePassed
        default: SidebarInk.muted
        }
    }
    static func pin(_ view: NSView, in parent: NSView, inset: CGFloat = 0) {
        view.translatesAutoresizingMaskIntoConstraints = false; parent.addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            view.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
            view.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset)])
    }
    static func badge(_ title: String, color: NSColor) -> NSTextField {
        let v = label("  " + title + "  ", size: DesignTokens.TypeScale.caption, color: color)
        v.isSelectable = false; v.wantsLayer = true; v.layer?.cornerRadius = DesignTokens.Radius.small
        v.drawsBackground = true; v.backgroundColor = color.withAlphaComponent(MacTint.fill)
        return v
    }
    static func evidence(_ values: [ControlPlaneValue]) -> String {
        values.map { value in
            if case .string(let s) = value { return s }
            return (try? String(data: JSONEncoder().encode(value), encoding: .utf8)) ?? ""
        }.joined(separator: "\n")
    }
}

@MainActor
final class ControlPlaneViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    let presentation: ControlPlaneViewModel
    private let workspaceChoices: [ControlPlaneWorkspaceChoice]
    private let openSession: (String) -> Void
    private let table = NSTableView()
    private let detail = ControlPlaneStyle.stack()
    private let haLabel = ControlPlaneStyle.label("HA status unconfirmed", size: DesignTokens.TypeScale.secondary)
    private let dispatchLabel = ControlPlaneStyle.label("", size: DesignTokens.TypeScale.secondary, color: SidebarInk.muted)
    private let badges = ControlPlaneStyle.stack(vertical: false, spacing: DesignTokens.Space.tight)
    private let banner = ControlPlaneStyle.label("", size: DesignTokens.TypeScale.secondary, color: SidebarInk.stateWaiting)
    private let empty = ControlPlaneStyle.label("No tasks", color: SidebarInk.muted)
    private let mode = NativeCustomButton(frame: .zero)
    private let filter = NativeCustomButton(frame: .zero)
    private let scope = NativeCustomButton(frame: .zero)
    private var chipWidths: [NSLayoutConstraint] = []
    private static let filterChoices: [(String, ControlPlaneTaskStatus?)] = [
        ("All Statuses", nil), ("Queued", .queued), (L10n.tr("Running"), .running), ("Pending", .needsAttention), ("Awaiting Review", .inReview), ("Completed", .done),
    ]
    private var observation: AnyCancellable?
    private var rows: [String] = []
    private var taskRows: [ControlPlaneTask] = []
    private var approvalRows: [ControlPlaneApproval] = []
    private var detailTask: ControlPlaneTask?
    private var detailApproval: ControlPlaneApproval?
    private var detailSelection: String?
    private var detailButtons: [NSButton] = []
    private var updating = false
    private var renderedListRevision = -1
    private var renderedTab: ControlPlaneViewModel.Tab?
    private var sheet: ControlPlaneCreateSheet?
    private lazy var refreshButton = ControlPlaneActionButton(L10n.tr("Refresh")) { [weak self] in self?.presentation.refresh() }
    private lazy var createButton = ControlPlaneActionButton(L10n.tr("+ New Dispatch"), primary: true) { [weak self] in self?.showCreate() }
    private lazy var stepDownButton = ControlPlaneActionButton(L10n.tr("Step Down to Standby")) { [weak self] in
        self?.confirm("Step Down to Standby?", detail: "This node leaves the leader election and another node takes over dispatch.") { [weak self] in self?.presentation.stepDown() }
    }
    private lazy var dispatchToggleButton = ControlPlaneActionButton(L10n.tr("Enable Auto-Dispatch")) { [weak self] in
        guard let self else { return }
        let next = !(self.presentation.dispatchStatus?.enabled ?? false)
        self.presentation.setAutoDispatchEnabled(next)
    }

    init(presentation: ControlPlaneViewModel, workspaceChoices: [ControlPlaneWorkspaceChoice], openSession: @escaping (String) -> Void) {
        self.presentation = presentation; self.workspaceChoices = workspaceChoices; self.openSession = openSession
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func loadView() {
        view = ControlPlaneSurfaceView()
        let top = ControlPlaneStyle.stack([haLabel, stepDownButton, dispatchLabel, dispatchToggleButton, NSView(), refreshButton, createButton], vertical: false)
        top.distribution = .fill
        let split = NSSplitView(); split.isVertical = true; split.dividerStyle = .thin
        let left = NSView(), right = NSView(); split.addArrangedSubview(left); split.addArrangedSubview(right)
        split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        let root = ControlPlaneStyle.stack([top, badges, banner, split], spacing: DesignTokens.Space.small)
        ControlPlaneStyle.pin(root, in: view, inset: DesignTokens.Space.regular)
        for v in [top, badges, banner, split] { v.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true }
        banner.heightAnchor.constraint(equalToConstant: 30).isActive = true
        banner.maximumNumberOfLines = 2
        for chip in [mode, filter, scope] {
            chip.shapeStyle = .rounded(DesignTokens.Radius.medium)
            chip.normalFill = SidebarInk.chip
            chip.hoverFill = SidebarInk.surfaceHover
            chip.horizontalPadding = 10
            chip.spacing = 4
            chip.titleFont = .systemFont(ofSize: DesignTokens.TypeScale.secondary)
            chip.titleColor = SidebarInk.text
            chip.trailingIconImage = NativePanePalette.symbol("chevron.down", size: MacIcon.micro, weight: .bold, color: SidebarInk.muted)
            chip.translatesAutoresizingMaskIntoConstraints = false
            chip.heightAnchor.constraint(equalToConstant: 26).isActive = true
            let width = chip.widthAnchor.constraint(equalToConstant: 80)
            width.isActive = true
            chipWidths.append(width)
            _ = chip.attachMenuAnchor()
        }
        mode.onTap = { [weak self] in self?.popUpChoices(on: self?.mode, [("Task Queue", 0), ("Awaiting Approval", 1)],
                                                         current: self?.presentation.tab.rawValue) { self?.presentation.tab = .init(rawValue: $0) ?? .tasks } }
        filter.onTap = { [weak self] in
            guard let self else { return }
            let current = Self.filterChoices.firstIndex { $0.1 == self.presentation.status } ?? 0
            self.popUpChoices(on: self.filter, Self.filterChoices.enumerated().map { ($0.element.0, $0.offset) }, current: current) {
                self.presentation.status = Self.filterChoices[$0].1
            }
        }
        scope.onTap = { [weak self] in self?.popUpChoices(on: self?.scope, [("Current Workspace", 0), ("All Workspaces", 1)],
                                                          current: self?.presentation.allWorkspaces == true ? 1 : 0) { self?.presentation.allWorkspaces = $0 == 1 } }
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.wantsLayer = true; scroll.layer?.cornerRadius = DesignTokens.Radius.medium; scroll.layer?.masksToBounds = true
        table.headerView = nil; table.rowHeight = 66; table.style = .plain; table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = NSColor(AppTheme.surface)
        let column = NSTableColumn(identifier: .init("task")); column.resizingMask = .autoresizingMask
        table.addTableColumn(column); table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self; table.delegate = self; table.allowsEmptySelection = true
        table.setAccessibilityLabel(L10n.tr("Tasks and Approvals"))
        scroll.documentView = table
        let chips = ControlPlaneStyle.stack([mode, filter, scope, NSView()], vertical: false, spacing: DesignTokens.Space.small)
        let list = ControlPlaneStyle.stack([chips, scroll])
        ControlPlaneStyle.pin(list, in: left)
        for v in [chips, scroll] { v.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true }
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
        left.widthAnchor.constraint(lessThanOrEqualToConstant: 430).isActive = true
        empty.translatesAutoresizingMaskIntoConstraints = false; left.addSubview(empty)
        NSLayoutConstraint.activate([empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)])
        let detailScroll = NSScrollView(); detailScroll.hasVerticalScroller = true; detailScroll.autohidesScrollers = true; detailScroll.drawsBackground = false
        let document = ControlPlaneFlippedView(); detailScroll.documentView = document
        ControlPlaneStyle.pin(detailScroll, in: right, inset: 10)
        ControlPlaneStyle.pin(detail, in: document, inset: 10)
        document.translatesAutoresizingMaskIntoConstraints = false
        document.widthAnchor.constraint(equalTo: detailScroll.contentView.widthAnchor).isActive = true
        right.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
        observation = presentation.changes.sink { [weak self] in MainActor.assumeIsolated { self?.render() } }
        render()
    }
    ///
    private func popUpChoices(on chip: NativeCustomButton?, _ choices: [(String, Int)], current: Int?,
                              choose: @escaping (Int) -> Void) {
        guard let chip else { return }
        let menu = TexoMenu.make("Choices")
        for (title, value) in choices {
            menu.addActionItem(title: title, checked: value == current) { choose(value) }
        }
        chip.menuAnchor?.popUp(menu)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { ControlPlaneRowView() }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !updating else { return }
        presentation.selection = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("control-plane-row")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? ControlPlaneRow ?? ControlPlaneRow()
        cell.identifier = id
        if presentation.tab == .tasks {
            let t = taskRows[row]
            cell.configure(title: "P\(t.priority)  \(t.title)", status: t.status.label, tint: ControlPlaneStyle.tint(t.status),
                meta: [t.runnerNode, t.workspace, relative(t.updatedMs)].compactMap { $0 }.joined(separator: " · "))
        } else {
            let a = approvalRows[row]
            cell.configure(title: a.title, status: a.status == "open" ? "Awaiting Approval" : (a.status == "resolved" ? "Decided" : a.status),
                tint: a.status == "open" ? SidebarInk.stateWaiting : SidebarInk.muted,
                meta: [a.severity, a.raisedBy, relative(a.updatedMs)].compactMap { $0 }.joined(separator: " · "))
        }
        return cell
    }
    private func relative(_ ms: Int64) -> String {
        guard ms > 0 else { return "" }
        let seconds = max(0, Int(Date().timeIntervalSince1970 - Double(ms) / 1000))
        return seconds < 60 ? "Just now" : (seconds < 3600 ? L10n.tr("%lld min ago", seconds / 60) : L10n.tr("%lld hr ago", seconds / 3600))
    }
    private func render() {
        guard isViewLoaded else { return }
        banner.stringValue = presentation.notice ?? (presentation.loading ? "Refreshing…" : "")
        refreshButton.isEnabled = !presentation.loading
        createButton.isEnabled = !presentation.offline && !presentation.inFlight.contains("create")
        mode.titleText = presentation.tab == .tasks ? "Task Queue" : "Awaiting Approval"
        filter.isHidden = presentation.tab != .tasks
        filter.titleText = Self.filterChoices.first { $0.1 == presentation.status }?.0 ?? "All Statuses"
        scope.titleText = presentation.allWorkspaces ? "All Workspaces" : "Current Workspace"
        for (chip, width) in zip([mode, filter, scope], chipWidths) { width.constant = ceil(chip.fittingWidth()) }
        switch presentation.ha {
        case .leader: haLabel.stringValue = L10n.tr("● Leader"); haLabel.textColor = SidebarInk.statePassed; haLabel.toolTip = "Leader"
        case .standby(let node, _, _):
            haLabel.stringValue = L10n.tr("● Standby node (primary: %@)", node ?? L10n.tr("Unconfirmed")); haLabel.textColor = SidebarInk.stateBusy; haLabel.toolTip = "Standby"
        case .localOnly: haLabel.stringValue = L10n.tr("● Single-node Mode"); haLabel.textColor = SidebarInk.muted; haLabel.toolTip = "LocalOnly"
        case nil: haLabel.stringValue = L10n.tr("● HA Status Unconfirmed"); haLabel.textColor = SidebarInk.muted; haLabel.toolTip = "HA"
        }
        if case .leader = presentation.ha { stepDownButton.isEnabled = !presentation.inFlight.contains("ha") && !presentation.offline }
        else { stepDownButton.isEnabled = false }
        if let ds = presentation.dispatchStatus {
            let stateText = ds.enabled ? (ds.dormant ? "Sleeping" : "On") : "Paused"
            dispatchLabel.stringValue = L10n.tr("Auto-dispatch: %@ · Running %lld/%lld · Today %lld/%lld", stateText, ds.activeTracked, ds.maxConcurrentTasks, ds.dailyDispatched, ds.dailyDispatchCap)
            dispatchLabel.textColor = ds.enabled ? (ds.dormant ? SidebarInk.muted : SidebarInk.statePassed) : SidebarInk.muted
            dispatchToggleButton.title = L10n.tr(ds.enabled ? "Pause Auto-Dispatch" : "Enable Auto-Dispatch")
            dispatchToggleButton.setAccessibilityLabel(dispatchToggleButton.title)
            dispatchToggleButton.isEnabled = !presentation.offline && !presentation.inFlight.contains("dispatch-toggle")
        } else {
            dispatchLabel.stringValue = presentation.offline ? "Auto-dispatch: unavailable offline" : "Auto-dispatch: disabled or legacy Core"
            dispatchLabel.textColor = SidebarInk.muted
            dispatchToggleButton.title = L10n.tr("Enable Auto-Dispatch")
            dispatchToggleButton.setAccessibilityLabel(L10n.tr("Enable Auto-Dispatch"))
            dispatchToggleButton.isEnabled = false
        }
        let s = presentation.summary
        let badgeValues = [("Pending", s.needsAttention, SidebarInk.stateWaiting), ("Awaiting Review", s.inReview, SidebarInk.accent),
            ("Awaiting Approval", presentation.approvals.filter { $0.status == "open" }.count, SidebarInk.stateWaiting), (L10n.tr("Running"), s.running, SidebarInk.muted), ("Queued", s.queued, SidebarInk.muted)]
        if badges.arrangedSubviews.count != badgeValues.count {
            for v in badges.arrangedSubviews { badges.removeArrangedSubview(v); v.removeFromSuperview() }
            for (title, count, color) in badgeValues { badges.addArrangedSubview(ControlPlaneStyle.badge("\(title) \(count)", color: color)) }
        } else {
            for (v, value) in zip(badges.arrangedSubviews, badgeValues) { (v as? NSTextField)?.stringValue = "  \(value.0) \(value.1)  " }
        }
        if renderedListRevision != presentation.listRevision {
        renderedListRevision = presentation.listRevision
        let tabChanged = renderedTab != presentation.tab; renderedTab = presentation.tab
        let nextTasks = presentation.visibleTasks, nextApprovals = presentation.approvals
        let next = presentation.tab == .tasks ? nextTasks.map(\.entityId) : nextApprovals.map(\.entityId)
        let oldTasks = taskRows, oldApprovals = approvalRows, old = rows
        taskRows = nextTasks; approvalRows = nextApprovals; rows = next
        updating = true
        let diff = next.difference(from: old)
        if !diff.isEmpty {
            table.beginUpdates()
            for change in diff {
                switch change {
                case .remove(let offset, _, _): table.removeRows(at: IndexSet(integer: offset), withAnimation: [])
                case .insert(let offset, _, _): table.insertRows(at: IndexSet(integer: offset), withAnimation: [])
                }
            }
            table.endUpdates()
        }
        var changed = IndexSet()
        if tabChanged { changed = IndexSet(integersIn: next.indices) }
        for i in next.indices where old.indices.contains(i) && old[i] == next[i] {
            if presentation.tab == .tasks {
                if !oldTasks.indices.contains(i) || oldTasks[i] != nextTasks[i] { changed.insert(i) }
            } else if !oldApprovals.indices.contains(i) || oldApprovals[i] != nextApprovals[i] { changed.insert(i) }
        }
        if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0)) }
        if let selection = presentation.selection, let index = rows.firstIndex(of: selection) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        else { table.deselectAll(nil) }
        updating = false; empty.isHidden = !rows.isEmpty; empty.stringValue = presentation.tab == .tasks ? "No tasks" : "No approvals"
        }
        let task = presentation.tab == .tasks ? presentation.selectedTask : nil
        let approval = presentation.tab == .approvals ? presentation.selectedApproval : nil
        if detailSelection != presentation.selection || detailTask != task || detailApproval != approval || detail.arrangedSubviews.isEmpty {
            detailSelection = presentation.selection; detailTask = task; detailApproval = approval; buildDetail(task: task, approval: approval)
        }
        updating = true
        if let id = presentation.selection, let index = rows.firstIndex(of: id) { table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
        else { table.deselectAll(nil) }
        updating = false
        let key = (presentation.tab == .tasks ? "task:" : "approval:") + (presentation.selection ?? "")
        for button in detailButtons { button.isEnabled = !presentation.offline && !presentation.inFlight.contains(key) }
    }
    private func add(_ view: NSView, stretch: Bool = true) {
        detail.addArrangedSubview(view)
        if stretch { view.widthAnchor.constraint(equalTo: detail.widthAnchor).isActive = true }
    }
    private func section(_ title: String, _ value: String?, term: String? = nil) {
        guard let value, !value.isEmpty else { return }
        let label = ControlPlaneStyle.label(title, size: DesignTokens.TypeScale.caption, color: SidebarInk.muted)
        label.toolTip = term
        add(label)
        add(ControlPlaneStyle.label(value))
    }
    private func action(_ title: String, _ callback: @escaping () -> Void) {
        let button = ControlPlaneActionButton(title, action: callback); detailButtons.append(button); add(button)
    }
    private func buildDetail(task: ControlPlaneTask?, approval: ControlPlaneApproval?) {
        for v in detail.arrangedSubviews { detail.removeArrangedSubview(v); v.removeFromSuperview() }; detailButtons.removeAll()
        guard task != nil || approval != nil else { add(ControlPlaneStyle.label("Select a task or approval for details", color: SidebarInk.muted)); return }
        let note = NSTextField(); note.placeholderString = L10n.tr("Note"); note.setAccessibilityLabel(L10n.tr("Operation Note"))
        if let t = task {
            add(ControlPlaneStyle.label(t.title, size: DesignTokens.TypeScale.title))
            add(ControlPlaneStyle.badge(t.status.label, color: ControlPlaneStyle.tint(t.status)), stretch: false)
            if t.status == .needsAttention { add(ControlPlaneStyle.label(t.attentionReason ?? "The result needs verification; confirm before rescheduling.", color: SidebarInk.stateWaiting)) }
            section("Workspace · Priority", [t.workspace, t.folder, "P\(t.priority)"].compactMap { $0 }.joined(separator: " · "))
            section("Runner · Isolation Token", "\(t.runnerNode ?? "未分配") · \(t.fencingToken)", term: "Runner · Fencing Token")
            let execDetails = [t.effectiveAgent, t.effectiveModel, t.isolationMode].compactMap { $0 }.joined(separator: " · ")
            if !execDetails.isEmpty { section("Execution Mode", execDetails, term: "Agent · Model · Isolation") }
            section("Effective Folder", t.effectiveCwd)
            section("Waiting Reason", t.waitingReason)
            section("Dispatch Error", t.dispatchError)
            section("Creation Request ID", t.creationRequestId)
            section("Prompt", t.prompt, term: "Prompt"); section("Review Summary", t.summary); section("Review Note", t.reviewNote)
            section("Evidence References", ControlPlaneStyle.evidence(t.evidenceRefs))
            var sessions = t.historySessions
            if let session = t.sessionId, !sessions.contains(session) { sessions.append(session) }
            if !sessions.isEmpty {
                section("Session History", "Click to open the session")
                for id in sessions { add(ControlPlaneActionButton(id) { [weak self] in self?.openSession(id) }) }
            }
            switch t.status {
            case .inReview:
                add(note)
                action(L10n.tr("Pass")) { [weak self, weak note] in self?.presentation.approve(t, note: note?.stringValue ?? "") }
                action(L10n.tr("Send Back for Rework")) { [weak self, weak note] in self?.presentation.reject(t, note: note?.stringValue ?? "") }
            case .needsAttention:
                add(note)
                action(L10n.tr("Send Back for Requeue")) { [weak self, weak note] in self?.presentation.reject(t, note: note?.stringValue ?? "") }
                fallthrough
            case .queued, .running:
                action(L10n.tr("Cancel Task")) { [weak self] in self?.confirm("Cancel This Task?", detail: t.title) { [weak self] in self?.presentation.cancel(t) } }
            default: break
            }
        } else if let a = approval {
            add(ControlPlaneStyle.label(a.title, size: DesignTokens.TypeScale.title))
            section("Approval Status", a.status == "open" ? "Pending · One-time Decision" : (a.status == "resolved" ? "Decided" : (a.status == "dismissed" ? "Revoked" : a.status)))
            section("Summary", a.summary); section("Severity · Origin Node", [a.severity, a.raisedBy].compactMap { $0 }.joined(separator: " · "))
            section("Evidence References", ControlPlaneStyle.evidence(a.evidenceRefs))
            if a.status == "open" {
                add(note)
                let head = NSTextField(); head.placeholderString = L10n.tr("Review Commit (required to reopen)"); head.toolTip = "Head"; head.setAccessibilityLabel(L10n.tr("Review Commit")); add(head)
                for option in a.options {
                    let optionTitle = option.label.isEmpty ? option.id : option.label
                    action(optionTitle) { [weak self, weak note, weak head] in
                        guard let self else { return }
                        let note = note?.stringValue ?? "", head = head?.stringValue ?? ""
                        if option.effect == "reopen_cycle", note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || head.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.presentation.report("Reopening requires a review commit and note."); return
                        }
                        self.confirm(L10n.tr("Confirm decision: %@?", optionTitle), detail: "This approval can be consumed once; the decision requires network confirmation.") { [weak self] in
                            self?.presentation.resolve(a, option: option, note: note, head: head)
                        }
                    }
                }
            } else if let decision = a.decision {
                section("Final Decision", a.options.first { $0.id == decision.optionId }?.label ?? decision.optionId)
                section("Decider", decision.decidedBy); section("Decision Note", decision.note); section("Review Commit", decision.head, term: "Head")
            }
        }
    }
    private func confirm(_ title: String, detail: String, action: @escaping () -> Void) {
        guard let window = view.window else { return }
        if ConfirmSheet.ask(title, detail: detail, action: "Confirm Decision", destructive: false, in: window) { action() }
    }
    private func showCreate() {
        guard let window = view.window, sheet == nil else { return }
        let controller = ControlPlaneCreateSheet(presentation: presentation, workspaceChoices: workspaceChoices)
        sheet = controller
        window.beginSheet(controller.window!) { [weak self] _ in self?.sheet = nil }
    }
}

@MainActor
private final class ControlPlaneRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        SidebarInk.surfaceSelected.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: DesignTokens.Radius.medium,
                     yRadius: DesignTokens.Radius.medium).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

private final class ControlPlaneSurfaceView: NSView {
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = NSColor(AppTheme.canvas).cgColor }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

@MainActor
private final class ControlPlaneFlippedView: NSView { override var isFlipped: Bool { true } }

@MainActor
private final class ControlPlaneRow: NSTableCellView {
    private var heading = "", status = "", metadata = ""
    private var tint: NSColor = SidebarInk.muted
    private var titleLine = NSAttributedString(), statusLine = NSAttributedString(), metaLine = NSAttributedString()
    private var badgeWidth: CGFloat = 0
    override var isFlipped: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
    func configure(title: String, status: String, tint: NSColor, meta: String) {
        guard heading != title || self.status != status || self.tint != tint || metadata != meta else { return }
        heading = title; self.status = status; self.tint = tint; metadata = meta
        setAccessibilityLabel(title + ", " + status + ", " + meta)
        rebuild()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); rebuild() }
    private func rebuild() {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        titleLine = NSAttributedString(string: heading, attributes: [.font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.list),
            .foregroundColor: SidebarInk.text, .paragraphStyle: paragraph])
        metaLine = NSAttributedString(string: metadata, attributes: [.font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.caption),
            .foregroundColor: SidebarInk.muted, .paragraphStyle: paragraph])
        statusLine = NSAttributedString(string: status, attributes: [.font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.caption), .foregroundColor: tint])
        badgeWidth = statusLine.size().width + 12; needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let width = max(0, bounds.width - 16)
        titleLine.draw(in: NSRect(x: 8, y: 10, width: max(0, width - badgeWidth - 8), height: 20))
        let badge = NSRect(x: max(8, bounds.width - badgeWidth - 8), y: 10, width: badgeWidth, height: 18)
        tint.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: badge, xRadius: DesignTokens.Radius.small, yRadius: DesignTokens.Radius.small).fill()
        statusLine.draw(at: NSPoint(x: badge.minX + 6, y: badge.minY + 1))
        metaLine.draw(in: NSRect(x: 8, y: 35, width: width, height: 18))
    }
}

@MainActor
final class ControlPlaneCreateSheet: NSWindowController {
    private let presentation: ControlPlaneViewModel
    private let workspaceChoices: [ControlPlaneWorkspaceChoice]
    private let titleField = NSTextField(), prompt = NSTextView(), role = NSTextField(), agent = NSTextField(), tags = NSTextField()
    private let priority = NSPopUpButton(), workspace = NSPopUpButton(), folder = NSPopUpButton(), isolation = NSPopUpButton()
    private let cwdPreview = ControlPlaneStyle.label("", size: DesignTokens.TypeScale.caption, color: SidebarInk.muted)
    private let errorLabel = ControlPlaneStyle.label("", size: DesignTokens.TypeScale.secondary, color: SidebarInk.stateWaiting)
    private var observation: AnyCancellable?
    private var submitted = false
    private let initialFolder: String?
    private let onCreated: ((String) -> Void)?
    private lazy var submit = ControlPlaneActionButton(L10n.tr("Create Task"), primary: true) { [weak self] in self?.create() }
    init(
        presentation: ControlPlaneViewModel,
        workspaceChoices: [ControlPlaneWorkspaceChoice],
        initialFolder: String? = nil,
        initialTitle: String? = nil,
        initialPrompt: String? = nil,
        onCreated: ((String) -> Void)? = nil
    ) {
        self.presentation = presentation
        self.initialFolder = initialFolder
        self.onCreated = onCreated
        var choices = workspaceChoices
        if !choices.contains(where: { $0.id == presentation.currentWorkspace }) {
            choices.insert(ControlPlaneWorkspaceChoice(id: presentation.currentWorkspace, name: presentation.currentWorkspace, cwd: nil, folders: []), at: 0)
        }
        self.workspaceChoices = choices
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "New Dispatch"; window.isReleasedWhenClosed = false
        super.init(window: window)
        titleField.placeholderString = L10n.tr("Task Title"); titleField.setAccessibilityLabel(L10n.tr("Task Title"))
        if let initialTitle, !initialTitle.isEmpty { titleField.stringValue = initialTitle }
        role.placeholderString = L10n.tr("Role (optional)"); agent.placeholderString = L10n.tr("Agent (optional)"); tags.placeholderString = L10n.tr("Tags (optional, comma separated)")
        role.toolTip = "Role"; tags.toolTip = "Tags"
        priority.addItems(withTitles: ["0 · Highest", "1 · Normal", "2 · Lower", "3 · Lowest"]); priority.selectItem(at: 1)
        for ws in choices { workspace.addItem(withTitle: ws.name); workspace.lastItem?.representedObject = ws.id }
        if let index = choices.firstIndex(where: { $0.id == presentation.currentWorkspace }) { workspace.selectItem(at: index) }
        workspace.target = self; workspace.action = #selector(workspaceChanged)
        folder.setAccessibilityLabel(L10n.tr("Target Folder"))
        folder.target = self; folder.action = #selector(folderChanged)
        isolation.setAccessibilityLabel(L10n.tr("Isolation Method"))
        for (title, value) in [("Default (CoW)", ""), ("cow · copy-on-write isolation", "cow"), ("worktree · Git worktree", "worktree"), ("none · run in the original folder", "none")] {
            isolation.addItem(withTitle: title)
            isolation.lastItem?.representedObject = value
        }
        isolation.selectItem(at: 0)
        reloadFolders(selecting: initialFolder)
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder; scroll.documentView = prompt
        prompt.isRichText = false; prompt.font = .systemFont(ofSize: DesignTokens.TypeScale.list)
        prompt.isVerticallyResizable = true; prompt.isHorizontallyResizable = false
        prompt.autoresizingMask = [.width]; prompt.minSize = NSSize(width: 0, height: 120)
        prompt.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        prompt.textContainer?.widthTracksTextView = true; prompt.setAccessibilityLabel(L10n.tr("Task Instructions"))
        if let initialPrompt, !initialPrompt.isEmpty { prompt.string = initialPrompt }
        let cancel = ControlPlaneActionButton(L10n.tr("Cancel")) { [weak self] in self?.dismiss() }; cancel.keyEquivalent = "\u{1b}"
        let stack = ControlPlaneStyle.stack([titleField, ControlPlaneStyle.label("Task Instructions"), scroll,
            ControlPlaneStyle.label("Priority"), priority, ControlPlaneStyle.label("Target Workspace"), workspace,
            ControlPlaneStyle.label("Target Folder"), folder, cwdPreview,
            ControlPlaneStyle.label("Isolation Method"), isolation,
            role, agent, tags, errorLabel,
            ControlPlaneStyle.stack([cancel, submit], vertical: false)])
        ControlPlaneStyle.pin(stack, in: window.contentView!, inset: 20)
        for v in stack.arrangedSubviews { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        errorLabel.heightAnchor.constraint(equalToConstant: 32).isActive = true; errorLabel.maximumNumberOfLines = 2
        observation = presentation.changes.sink { [weak self] in MainActor.assumeIsolated { self?.update() } }
    }
    required init?(coder: NSCoder) { fatalError() }
    private func selectedWorkspaceChoice() -> ControlPlaneWorkspaceChoice? {
        let id = workspace.selectedItem?.representedObject as? String ?? presentation.currentWorkspace
        return workspaceChoices.first { $0.id == id }
    }
    private func reloadFolders(selecting preferredFolderID: String? = nil) {
        folder.removeAllItems()
        folder.addItem(withTitle: "(workspace default)")
        folder.lastItem?.representedObject = ""
        if let ws = selectedWorkspaceChoice() {
            for f in ws.folders {
                folder.addItem(withTitle: f.name)
                folder.lastItem?.representedObject = f.id
            }
        }
        if let preferredFolderID,
           let index = folder.itemArray.firstIndex(where: { ($0.representedObject as? String) == preferredFolderID }) {
            folder.selectItem(at: index)
        } else {
            folder.selectItem(at: 0)
        }
        updateCwdPreview()
    }
    private func updateCwdPreview() {
        guard let ws = selectedWorkspaceChoice() else { cwdPreview.stringValue = ""; return }
        let selectedId = (folder.selectedItem?.representedObject as? String).flatMap { $0.isEmpty ? nil : $0 }
        let resolved: String? = if let selectedId {
            ws.folders.first(where: { $0.id == selectedId })?.resolvedCwd ?? ws.cwd
        } else {
            ws.cwd
        }
        if let resolved, !resolved.isEmpty {
            cwdPreview.stringValue = L10n.tr("Bound directory: %@", resolved)
            cwdPreview.textColor = SidebarInk.muted
        } else {
            cwdPreview.stringValue = L10n.tr("No local folder bound (auto-dispatch will mark it pending)")
            cwdPreview.textColor = SidebarInk.stateWaiting
        }
    }
    @objc private func workspaceChanged() { reloadFolders() }
    @objc private func folderChanged() { updateCwdPreview() }
    private func dismiss() {
        if let window {
            if let parent = window.sheetParent { parent.endSheet(window) }
            else { window.close() }
        }
    }
    private func create() {
        window?.makeFirstResponder(nil)
        guard !titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !prompt.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { errorLabel.stringValue = L10n.tr("Enter a task title and prompt."); return }
        submitted = true
        let selectedFolder = (folder.selectedItem?.representedObject as? String).flatMap { $0.isEmpty ? nil : $0 }
        let selectedIsolation = (isolation.selectedItem?.representedObject as? String).flatMap { $0.isEmpty ? nil : $0 }
        presentation.create(title: titleField.stringValue, prompt: prompt.string,
            workspace: workspace.selectedItem?.representedObject as? String ?? presentation.currentWorkspace,
            priority: priority.indexOfSelectedItem, role: role.stringValue, agent: agent.stringValue,
            tags: tags.stringValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
            folder: selectedFolder, isolation: selectedIsolation)
    }
    private func update() {
        if submitted, let createdID = presentation.lastCreatedTaskID {
            onCreated?(createdID)
            dismiss()
            return
        }
        submit.isEnabled = !presentation.inFlight.contains("create")
        if submitted, submit.isEnabled {
            if let error = presentation.error { errorLabel.stringValue = error }
            else if presentation.selection != nil { dismiss() }
        }
    }
}
