import AppKit
import Combine
import TexoCore

struct ScheduledTasksListState: Equatable {
    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        let subtitle: String
        let next: String
        let failed: Bool
        let dimmed: Bool
        let loopState: LoopState?
        let help: String
        let error: String?
        let editable: Bool
        let enabled: Bool
        let completed: Bool
        let hasLastSession: Bool
    }
    var rows: [Row] = []
    var loaded = false
    var busy = false
    var timerActive = true
    var timerTitle = ""
    var timerError: String?
    var loadError: String?
}

struct ScheduledTasksListActions {
    var edit: (String) -> Void = { _ in }
    var run: (String) -> Void = { _ in }
    var openLastSession: (String) -> Void = { _ in }
    var setEnabled: (String, Bool) -> Void = { _, _ in }
    var delete: (String) -> Void = { _ in }
    var create: () -> Void = {}
    var enableTimer: () -> Void = {}
    var reload: () -> Void = {}
}

@MainActor
final class ScheduledTasksViewController: NSViewController {
    private let model: WorkspaceModel
    private let context: ScheduledTasksContextViewModel
    private let presentation: ScheduledTasksViewModel
    private let list = ScheduledTasksListView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
    private var changes: [AnyCancellable] = []
    private var polling: Task<Void, Never>?
    private var editor: NSWindow?
    private var renderQueued = false

    init(model: WorkspaceModel, context: ScheduledTasksContextViewModel, presentation: ScheduledTasksViewModel) {
        self.model = model
        self.context = context
        self.presentation = presentation
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = list
        list.actions = actions
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        let queue: () -> Void = { [weak self] in self?.queueRender() }
        changes = [presentation.objectWillChange.sink { _ in queue() }, context.objectWillChange.sink { _ in queue() }]
        render()
        polling = Task { [weak self] in
            await self?.presentation.refresh()
            // Poll only while this page exists, so CLI changes and launchd runs become visible.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { break }
                await self?.presentation.refresh()
            }
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        polling?.cancel()
        polling = nil
        changes = []
        if let editor { editor.sheetParent?.endSheet(editor) }
        editor = nil
    }

    private func queueRender() {
        guard !renderQueued else { return }
        renderQueued = true
        DispatchQueue.main.async { [weak self] in
            self?.renderQueued = false
            self?.render()
        }
    }

    private func render() {
        list.apply(state)
        syncEditor()
    }

    private func syncEditor() {
        if let draft = presentation.draft, editor == nil, let window = view.window {
            let controller = ScheduleEditorController(presentation: presentation, workspaces: context.snapshot.workspaces,
                                                      initialDraft: draft)
            let sheet = ScheduleEditorController.window(for: controller)
            editor = sheet
            window.beginSheet(sheet)
        } else if presentation.draft == nil, let editor {
            self.editor = nil
            editor.sheetParent?.endSheet(editor)
        }
    }

    private func workspaceName(_ id: String) -> String {
        context.snapshot.workspaces.first { $0.id == id }?.name ?? L10n.tr("Removed workspace (%@)", id)
    }

    private var state: ScheduledTasksListState {
        ScheduledTasksListState(
            rows: presentation.rows.map { row in
                let detail = [
                    row.prompt,
                    L10n.tr("Workspace: %@ · %@", row.draft.workspace.isEmpty ? L10n.tr("Current workspace at run time") : workspaceName(row.draft.workspace), row.draft.agent.label)
                        + (row.draft.agent.usesPermission ? " · \(permissionTitle(row.draft.permission))" : ""),
                    row.draft.cwd,
                    L10n.tr("Next: %@", row.next), L10n.tr("Last: %@", row.last),
                    row.loopSummary,
                    row.lastError.map { L10n.tr("Last error: %@", $0) } ?? "",
                ].filter { !$0.isEmpty }.joined(separator: "\n")
                return .init(
                    id: row.id, title: row.title,
                    subtitle: row.enabled || row.completed ? "\(row.schedule) · \(row.state)" : L10n.tr("%@ · Disabled", row.schedule),
                    next: row.next, failed: row.lastError != nil, dimmed: !row.enabled || row.completed,
                    loopState: row.loopState, help: detail,
                    error: presentation.error(for: "task:\(row.id):") ?? presentation.errors["save:\(row.id)"] ?? row.lastError,
                    editable: row.editable, enabled: row.enabled, completed: row.completed,
                    hasLastSession: row.lastSession != nil)
            },
            loaded: presentation.loaded, busy: presentation.busy,
            timerActive: presentation.timerActive, timerTitle: presentation.timerTitle,
            timerError: presentation.error(for: "timer:"), loadError: presentation.errors["load"])
    }

    private var actions: ScheduledTasksListActions {
        ScheduledTasksListActions(
            edit: { [weak self] id in
                guard let self, let row = self.presentation.rows.first(where: { $0.id == id }) else { return }
                self.presentation.draft = row.draft
            },
            run: { [weak self] id in Task { await self?.presentation.run(id) } },
            openLastSession: { [weak self] id in
                guard let self else { return }
                let model = self.model
                self.presentation.openSession(id) { sessionID in
                    guard let session = model.session(withID: sessionID), !session.archived,
                          model.isSessionPresented(sessionID) else { return false }
                    model.reveal(session); model.bringToFront(model.activeWindow); return true
                }
            },
            setEnabled: { [weak self] id, enabled in
                guard let self, let row = self.presentation.rows.first(where: { $0.id == id }) else { return }
                Task { await self.presentation.setEnabled(row, enabled) }
            },
            delete: { [weak self] id in
                guard let self, let row = self.presentation.rows.first(where: { $0.id == id }), let window = self.view.window else { return }
                ConfirmSheet.present(.init(title: L10n.tr("Delete scheduled task “%@”?", row.title), message: "Only the schedule is deleted; sessions it already created are kept.",
                                           action: "Delete"), in: window, onCancel: {}, onConfirm: { [weak self] in
                    Task { await self?.presentation.remove(row.id) }
                })
            },
            create: { [weak self] in
                guard let self else { return }
                self.presentation.draft = ScheduleDraft(cwd: self.context.snapshot.cwd, workspace: self.context.snapshot.workspace)
            },
            enableTimer: { [weak self] in Task { await self?.presentation.setTimer(true) } },
            reload: { [weak self] in Task { await self?.presentation.refresh() } })
    }
}

@MainActor
final class ScheduledTasksListView: NSView {
    private let page = ToolPageView(spacing: 8)
    private var current: ScheduledTasksListState?
    var actions = ScheduledTasksListActions()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        ToolKit.windowContent(self, minimum: NSSize(width: 420, height: 420), preferred: NSSize(width: 480, height: 600))
        page.translatesAutoresizingMaskIntoConstraints = false
        addSubview(page)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: leadingAnchor),
            page.trailingAnchor.constraint(equalTo: trailingAnchor),
            page.topAnchor.constraint(equalTo: topAnchor),
            page.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        page.fillViewport(true)
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ state: ScheduledTasksListState) {
        guard state != current else { return }
        current = state
        page.setContent(build(state))
    }

    private func build(_ state: ScheduledTasksListState) -> [NSView] {
        var items: [NSView] = []
        if !state.timerActive, state.loaded {
            let enable = ToolKit.button("Turn On", .secondary) { [weak self] in self?.actions.enableTimer() }
            enable.isEnabled = !state.busy
            let texts = ToolKit.vstack([ToolKit.label("System Timer Off"),
                                        ToolKit.note("Keeps running after quitting the app; tasks missed during sleep run once on wake")], spacing: 2)
            texts.setContentHuggingPriority(.init(1), for: .horizontal)
            let row = ToolKit.hstack([
                ToolKit.icon("exclamationmark.circle", size: MacType.list, color: SidebarInk.stateWaiting),
                texts,
                ToolKit.feedbackButton(title: "Timer operation incomplete", error: state.timerError),
                enable,
            ], spacing: DesignTokens.Space.small)
            items.append(ToolKit.card(row, tooltip: state.timerTitle))
        }
        if let error = state.loadError {
            items.append(ToolKit.hstack([
                ToolKit.label("Failed to load tasks", size: MacType.secondary, color: SidebarInk.stateFailed),
                ToolKit.feedbackButton(title: "Failed to load tasks", error: error, recoveryTitle: "Refresh",
                                       recover: { [weak self] in self?.actions.reload() }),
                ToolKit.spacer(),
            ], spacing: 8))
        }
        if state.rows.isEmpty {
            let empty = ToolKit.vstack([
                ToolKit.label(state.loaded ? "No scheduled tasks yet" : "Reading local tasks…"),
                ToolKit.note("Have an agent check progress, summarize information, or run a task at a set time."),
            ], spacing: DesignTokens.Space.small)
            let pad = NSView()
            pad.translatesAutoresizingMaskIntoConstraints = false
            pad.addSubview(empty)
            NSLayoutConstraint.activate([
                empty.leadingAnchor.constraint(equalTo: pad.leadingAnchor),
                empty.trailingAnchor.constraint(equalTo: pad.trailingAnchor),
                empty.topAnchor.constraint(equalTo: pad.topAnchor, constant: 12),
                empty.bottomAnchor.constraint(equalTo: pad.bottomAnchor, constant: -12),
            ])
            items.append(pad)
        }
        items += state.rows.map { TaskCard(row: $0, busy: state.busy, actions: actions) }
        let filler = NSView()
        filler.translatesAutoresizingMaskIntoConstraints = false
        filler.setContentHuggingPriority(.init(1), for: .vertical)
        filler.setContentCompressionResistancePriority(.init(1), for: .vertical)
        filler.heightAnchor.constraint(greaterThanOrEqualToConstant: 4).isActive = true
        items.append(filler)
        let create = ToolKit.button("New Scheduled Task", .primary) { [weak self] in self?.actions.create() }
        create.isEnabled = !state.busy && state.loaded
        create.toolTip = "Runs on this Mac only, in local time; new tasks go into the current workspace by default"
        items.append(ToolKit.hstack([ToolKit.spacer(), create], spacing: 0))
        return items
    }

    private final class TaskCard: NativeSurfaceView {
        private let row: ScheduledTasksListState.Row
        private let busy: Bool
        private let actions: ScheduledTasksListActions

        init(row: ScheduledTasksListState.Row, busy: Bool, actions: ScheduledTasksListActions) {
            self.row = row
            self.busy = busy
            self.actions = actions
            super.init(frame: .zero)
            fillColor = NativePanePalette.surface
            cornerRadius = MacRadius.medium
            translatesAutoresizingMaskIntoConstraints = false
            toolTip = row.help
            let title = ToolKit.label(row.title, size: MacType.list, weight: row.failed ? .semibold : .regular,
                                      color: row.dimmed ? NativePanePalette.mutedText : NativePanePalette.text)
            var head: [NSView] = [title]
            if let state = row.loopState { head.append(ToolKit.badge(state.label, color: Self.color(state))) }
            let texts = ToolKit.vstack([ToolKit.hstack(head, spacing: DesignTokens.Space.small),
                                        ToolKit.label(row.subtitle, size: MacType.secondary, color: NativePanePalette.mutedText)],
                                       spacing: 2, stretch: false)
            let content = ToolKit.hstack([
                ToolKit.Dot(row.failed ? SidebarInk.stateFailed : SidebarInk.stateIdle),
                texts,
                ToolKit.spacer(),
                ToolKit.feedbackButton(title: "Task needs attention", error: row.error),
                ToolKit.label(row.next, size: MacType.caption, color: NativePanePalette.mutedText),
            ], spacing: DesignTokens.Space.small)
            addSubview(content)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
                content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                content.topAnchor.constraint(equalTo: topAnchor, constant: 10),
                content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(row.title + "，" + row.subtitle)
        }
        required init?(coder: NSCoder) { fatalError() }

        static func color(_ state: LoopState) -> NSColor {
            switch state {
            case .watching: SidebarInk.stateIdle
            case .running: SidebarInk.stateBusy
            case .needs_attention, .quota_paused: SidebarInk.stateWaiting
            case .error: SidebarInk.stateFailed
            }
        }

        override func mouseUp(with event: NSEvent) {
            guard bounds.contains(convert(event.locationInWindow, from: nil)), row.editable else { return }
            actions.edit(row.id)
        }

        override func accessibilityPerformPress() -> Bool {
            guard row.editable else { return false }
            actions.edit(row.id)
            return true
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = TexoMenu.make()
            let id = row.id
            menu.addSection("Task")
            menu.addActionItem(title: "Run Now", enabled: !busy) { [actions] in actions.run(id) }
            menu.addActionItem(title: "Edit…", enabled: row.editable && !busy) { [actions] in actions.edit(id) }
            if row.hasLastSession {
                menu.addActionItem(title: "View Last Session") { [actions] in actions.openLastSession(id) }
            }
            let enabled = row.enabled
            menu.addActionItem(title: enabled ? "Disable" : "Enable", enabled: !busy && !row.completed) { [actions] in
                actions.setEnabled(id, !enabled)
            }
            menu.addSection("Danger Zone")
            menu.addActionItem(title: "Delete…", enabled: !busy) { [actions] in actions.delete(id) }
            return menu
        }
    }
}

private func permissionTitle(_ value: String) -> String {
    switch value {
    case "read-only": "Read-only"
    case "default": "Default Approval"
    case "accept-edits": "Auto-accept Edits"
    case "auto": "Auto Approve"
    case "plan": "Plan Mode"
    default: "Unknown Permission"
    }
}

@MainActor
final class ScheduleEditorController: NSViewController {
    private let presentation: ScheduledTasksViewModel
    private let workspaces: [ScheduleWorkspaceChoice]
    private let initialDraft: ScheduleDraft
    private let page = ToolPageView(insets: NSEdgeInsets(top: 0, left: 24, bottom: 8, right: 24), spacing: 16)
    private let heading = ToolKit.label("", size: MacType.title, weight: .semibold)
    private let footer = ToolKit.hstack([], spacing: 8)
    private var promptView: NSTextView?
    private var shape: [String] = []
    private var changes: AnyCancellable?

    private var value: ScheduleDraft { presentation.draft ?? initialDraft }

    init(presentation: ScheduledTasksViewModel, workspaces: [ScheduleWorkspaceChoice], initialDraft: ScheduleDraft) {
        self.presentation = presentation
        self.workspaces = workspaces
        self.initialDraft = initialDraft
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    static func window(for controller: ScheduleEditorController) -> NSWindow {
        let window = SheetWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 700),
                                 styleMask: [.titled, .docModalWindow], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 540, height: 700))
        window.onCancel = { [weak controller] in controller?.cancel() }
        window.onReturn = { [weak controller] responder in controller?.returnPressed(in: responder) ?? false }
        return window
    }

    private final class SheetWindow: NSWindow {
        var onCancel: (() -> Void)?
        var onReturn: ((NSResponder?) -> Bool)?
        override func cancelOperation(_ sender: Any?) { onCancel?() }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if (event.keyCode == 36 || event.keyCode == 76), event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
               onReturn?(firstResponder) == true { return true }
            return super.performKeyEquivalent(with: event)
        }
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 540, height: 700))
        page.translatesAutoresizingMaskIntoConstraints = false
        heading.translatesAutoresizingMaskIntoConstraints = false
        footer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(heading)
        root.addSubview(page)
        root.addSubview(footer)
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            heading.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            page.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            page.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 18),
            page.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -16),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -24),
        ])
        view = root
        rebuild()
        changes = presentation.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    private var currentShape: [String] {
        let v = value
        return [v.taskID ?? "", "\(v.reuseLoop)", v.agent.rawValue, "\(v.frequency)", v.loopSessionID ?? "",
                v.pendingWake == nil ? "" : "wake", "\(presentation.templates.count)", "\(presentation.busy)",
                presentation.errors["templates"] ?? ""]
    }

    private func refresh() {
        guard presentation.draft != nil else { return }
        if currentShape != shape { rebuild() } else { rebuildFooter() }
    }

    private func set(_ change: (inout ScheduleDraft) -> Void) {
        var draft = value
        change(&draft)
        presentation.draft = draft
    }

    private func rebuild() {
        shape = currentShape
        let v = value
        heading.stringValue = L10n.tr(v.taskID == nil ? "New Scheduled Task" : "Edit Scheduled Task")
        var items: [NSView] = []

        let mode = ToolKit.choiceMenu([("New Window per Run", true), ("Reuse Session (Legacy)", true)], selected: v.reuseLoop ? 1 : 0) { [weak self] index in
            self?.set { $0.reuseLoop = index == 1 }
        }
        mode.isEnabled = v.loopSessionID == nil
        items.append(field("Run Mode", mode, hug: true))
        if let session = v.loopSessionID {
            let label = ToolKit.label(L10n.tr("Last session %@", session), font: .monospacedSystemFont(ofSize: MacType.caption, weight: .regular))
            label.isSelectable = true
            items.append(label)
        }
        if let pending = v.pendingWake {
            let wake = ToolKit.hstack([ToolKit.icon("clock", size: MacType.caption, color: NativePanePalette.mutedText),
                                       ToolKit.label("Wake receipt not confirmed yet", size: MacType.caption, color: NativePanePalette.mutedText)], spacing: 4)
            wake.toolTip = pending.request_id
            items.append(ToolKit.hstack([wake, ToolKit.spacer()], spacing: 0))
        }
        if v.reuseLoop, v.taskID == nil {
            let templates = presentation.templates
            let pick = ToolKit.choiceMenu(templates.map { ($0.title, true) }, selected: -1) { [weak self] index in
                guard templates.indices.contains(index) else { return }
                self?.set { $0.apply(templates[index]) }
            }
            pick.titleText = L10n.tr("Choose a Template ▾")
            ToolKit.sizeButton(pick, height: 26)
            items.append(ToolKit.hstack([pick, ToolKit.feedbackButton(title: "Failed to load templates", error: presentation.errors["templates"]),
                                         ToolKit.spacer()], spacing: 8))
        }
        items.append(field("Task Name", ToolKit.textField(v.title, placeholder: "e.g. Check project progress daily") { [weak self] text in
            self?.set { $0.title = text }
        }))
        let (promptBox, prompt) = ToolKit.textView(v.prompt, minHeight: 100) { [weak self] text in self?.set { $0.prompt = text } }
        prompt.setAccessibilityLabel(L10n.tr("Task Prompt"))
        promptView = prompt
        items.append(field("What the agent should do", promptBox))

        let agents = ScheduleAgent.allCases
        let agentMenu = ToolKit.choiceMenu(agents.map { ($0.label, true) }, selected: agents.firstIndex(of: v.agent) ?? 0) { [weak self] index in
            self?.set { $0.agent = agents[index] }
        }
        agentMenu.setAccessibilityIdentifier("schedule-agent-picker")
        items.append(field("Runner", ToolKit.vstack([
            ToolKit.hstack([agentMenu, ToolKit.spacer()], spacing: 0),
            ToolKit.note(v.agent.usesPermission
                         ? "Runs with Texo Agent; approvals follow the permission below."
                         : L10n.tr("%@ runs the task using its own approval settings. An unattended task may pause for confirmation.", v.agent.label)),
        ], spacing: 8)))

        let choose = ToolKit.button("Select…", .secondary) { [weak self] in self?.chooseDirectory() }
        items.append(field("Working Directory", ToolKit.hstack([
            ToolKit.textField(v.cwd, placeholder: "Absolute path") { [weak self] text in self?.set { $0.cwd = text } },
            choose,
        ], spacing: 8)))

        var spaces: [(id: String, title: String)] = [("", "Current workspace at run time")] + workspaces.map { ($0.id, $0.name) }
        if !v.workspace.isEmpty, !workspaces.contains(where: { $0.id == v.workspace }) {
            spaces.append((v.workspace, L10n.tr("Removed workspace (%@)", v.workspace)))
        }
        let spaceMenu = ToolKit.choiceMenu(spaces.map { ($0.title, true) },
                                           selected: spaces.firstIndex { $0.id == v.workspace } ?? 0) { [weak self] index in
            self?.set { $0.workspace = spaces[index].id }
        }
        items.append(field(L10n.tr("Workspace"), spaceMenu, hug: true))

        let frequencies: [ScheduleDraft.Frequency] = [.daily, .every, .once]
        var when: [NSView] = [ToolKit.segmented(["Daily", "Fixed Interval", "Once"],
                                                selected: frequencies.firstIndex(of: v.frequency) ?? 0) { [weak self] index in
            self?.set { $0.frequency = frequencies[index] }
        }]
        switch v.frequency {
        case .daily:
            when.append(ToolKit.hstack([ToolKit.label("Daily"),
                                        ToolKit.datePicker(v.time, elements: [.hourMinute]) { [weak self] date in self?.set { $0.time = date } },
                                        ToolKit.spacer()], spacing: 8))
        case .once:
            when.append(ToolKit.hstack([ToolKit.label("Date and Time"),
                                        ToolKit.datePicker(v.time, elements: [.yearMonthDay, .hourMinute]) { [weak self] date in
                                            self?.set { $0.time = date }
                                        },
                                        ToolKit.spacer()], spacing: 8))
        case .every:
            let units: [(String, String)] = [("m", "Minutes"), ("h", "Hours"), ("d", "Days"), ("s", "Seconds")]
            let unit = ToolKit.choiceMenu(units.map { ($0.1, true) }, selected: units.firstIndex { $0.0 == v.intervalUnit } ?? 0) { [weak self] index in
                self?.set { $0.intervalUnit = units[index].0 }
            }
            when.append(ToolKit.hstack([
                ToolKit.label("Every"),
                ToolKit.textField(v.interval, placeholder: "30", width: 80) { [weak self] text in self?.set { $0.interval = text } },
                unit,
                ToolKit.label("Runs once", color: NativePanePalette.mutedText),
                ToolKit.spacer(),
            ], spacing: 8))
        }
        let zone = TimeZone.current.abbreviation() ?? TimeZone.current.identifier
        items.append(field(L10n.tr("Run time · Local time zone %@", zone), ToolKit.vstack(when, spacing: DesignTokens.Space.small, stretch: false)))

        if v.agent.usesPermission {
            let values = ["read-only", "default", "accept-edits", "auto", "plan"]
            let permission = ToolKit.choiceMenu(values.map { (permissionTitle($0), true) },
                                                selected: values.firstIndex(of: v.permission) ?? 0) { [weak self] index in
                self?.set { $0.permission = values[index] }
            }
            items.append(field("Permissions", ToolKit.vstack([
                ToolKit.hstack([permission, ToolKit.spacer()], spacing: 0),
                ToolKit.note("Read-only is the default. Choose auto-approve when shell access or reads outside the directory are needed; operations requiring human approval may wait for confirmation. Tasks use the local agent configuration and consume model quota."),
            ], spacing: 8)))
        }
        if v.reuseLoop {
            func guardRow(_ title: String, _ text: String, _ placeholder: String, enabled: Bool = true,
                          _ write: @escaping (inout ScheduleDraft, String) -> Void) -> NSView {
                let input = ToolKit.textField(text, placeholder: placeholder, width: 120) { [weak self] value in
                    self?.set { write(&$0, value) }
                }
                if !enabled { input.alphaValue = 0.45; (input.subviews.first as? NSTextField)?.isEnabled = false }
                return ToolKit.hstack([ToolKit.label(title), ToolKit.spacer(), input], spacing: 8)
            }
            items.append(field("Guardrails", ToolKit.vstack([
                guardRow("Max Consecutive Failures", v.maxConsecutiveFailures, "3") { $0.maxConsecutiveFailures = $1 },
                guardRow(L10n.tr("Minimum remaining quota (percent, 0 to disable)"), v.minQuotaRemainingPercent, "0") { $0.minQuotaRemainingPercent = $1 },
                guardRow("Per-Run Timeout (s)", v.turnTimeoutSeconds, "1800") { $0.turnTimeoutSeconds = $1 },
                guardRow("Max Active Subsessions", v.maxActiveChildren, "4", enabled: v.loopSessionID == nil) { $0.maxActiveChildren = $1 },
            ], spacing: 8)))
        }
        if v.taskID == nil {
            items.append(ToolKit.hstack([ToolKit.checkbox("Enable After Creating", on: !v.disabled) { [weak self] on in
                self?.set { $0.disabled = !on }
            }, ToolKit.spacer()], spacing: 0))
        }
        page.setContent(items)
        page.alphaValue = presentation.busy ? 0.6 : 1
        rebuildFooter()
    }

    private let validation = ToolKit.label("", size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true)

    private func rebuildFooter() {
        let v = value
        validation.stringValue = v.validation() ?? ""
        let cancel = ToolKit.button("Cancel", .secondary) { [weak self] in self?.cancel() }
        cancel.isEnabled = !presentation.busy
        let save = ToolKit.button("Save", .primary) { [weak self] in self?.save() }
        save.isEnabled = !presentation.busy && v.validation() == nil
        footer.arrangedSubviews.forEach { footer.removeArrangedSubview($0); $0.removeFromSuperview() }
        [ToolKit.feedbackButton(title: "Task not saved yet", error: presentation.errors["save:\(v.id)"]), validation, ToolKit.spacer(),
         cancel, save].forEach { footer.addArrangedSubview($0) }
    }

    private func field(_ title: String, _ content: NSView, hug: Bool = false) -> NSView {
        let body: NSView = hug ? ToolKit.hstack([content, ToolKit.spacer()], spacing: 0) : content
        return ToolKit.vstack([ToolKit.label(title, size: MacType.secondary, weight: .medium, color: NativePanePalette.mutedText), body], spacing: DesignTokens.Space.small)
    }

    fileprivate func cancel() {
        guard !presentation.busy else { return }
        presentation.draft = nil
    }

    private func save() {
        guard !presentation.busy, value.validation() == nil else { return }
        Task { await presentation.save() }
    }

    fileprivate func returnPressed(in responder: NSResponder?) -> Bool {
        if let promptView, responder === promptView { return false }
        save()
        return true
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: value.cwd)
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url { self?.set { $0.cwd = url.path } }
        }
    }
}
