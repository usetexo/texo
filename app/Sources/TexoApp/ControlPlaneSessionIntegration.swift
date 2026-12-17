import AppKit
import TexoCore

/// Lightweight projection of an active Control Plane task bound to a visible sidebar session.
struct SidebarLinkedTask: Equatable, Sendable {
    let id: String
    let status: ControlPlaneTaskStatus
    let waitingReason: String?
    let attentionReason: String?
    let dispatchError: String?
    let runnerNode: String?
    let isolationMode: String?

    init(task: ControlPlaneTask) {
        self.id = task.entityId
        self.status = task.status
        self.waitingReason = task.waitingReason
        self.attentionReason = task.attentionReason
        self.dispatchError = task.dispatchError
        self.runnerNode = task.runnerNode
        self.isolationMode = task.isolationMode
    }

    var inlineLabel: String? {
        switch status {
        case .inReview:
            return "Awaiting Acceptance"
        case .needsAttention:
            return Self.compactReason(attentionReason ?? dispatchError) ?? L10n.tr("Needs attention")
        case .running:
            return Self.compactReason(waitingReason)
        case .queued:
            return Self.compactReason(waitingReason) ?? L10n.tr("Queued")
        case .done, .cancelled, .unknown:
            return nil
        }
    }

    private static func compactReason(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        switch trimmed {
        case "waiting_approval", "approval_required": return "Waiting for Your Approval"
        case "waiting_input", "ask_question": return "Waiting for Your Answer"
        case "missing_project_cwd_binding": return "Missing Folder"
        case "quota_paused", "claude_quota_stop_line": return "Waiting for Quota"
        case "target_machine_offline", "bound_machine_offline": return "Machine Offline"
        default: return trimmed.count <= 10 ? trimmed : String(trimmed.prefix(10)) + "…"
        }
    }
}

/// Pure projection helpers shared by the sidebar list, detail pane, and unit tests.
enum ControlPlaneSidebarProjection {
    static let selectionPrefix = "task:"

    static func selectionID(for taskID: String) -> String {
        selectionPrefix + taskID
    }

    static func taskID(from selection: String?) -> String? {
        guard let selection, selection.hasPrefix(selectionPrefix) else { return nil }
        let id = String(selection.dropFirst(selectionPrefix.count))
        return id.isEmpty ? nil : id
    }

    static func isActive(_ status: ControlPlaneTaskStatus) -> Bool {
        switch status {
        case .queued, .running, .needsAttention, .inReview:
            return true
        case .done, .cancelled, .unknown:
            return false
        }
    }

    static func statusRank(_ status: ControlPlaneTaskStatus) -> Int {
        switch status {
        case .needsAttention: 0
        case .inReview: 1
        case .running: 2
        case .queued: 3
        case .done, .cancelled, .unknown: 4
        }
    }

    static func activeTaskBySession(from tasks: [ControlPlaneTask]) -> [String: ControlPlaneTask] {
        var result: [String: ControlPlaneTask] = [:]
        for task in tasks where isActive(task.status) {
            guard let sessionID = task.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !sessionID.isEmpty else { continue }
            if let existing = result[sessionID] {
                if task.updatedMs > existing.updatedMs
                    || (task.updatedMs == existing.updatedMs && statusRank(task.status) < statusRank(existing.status)) {
                    result[sessionID] = task
                }
            } else {
                result[sessionID] = task
            }
        }
        return result
    }

    /// Returns active tasks in `workspace` that are not currently represented by a visible session row.
    static func unattachedTasks(
        in workspace: String,
        from tasks: [ControlPlaneTask],
        visibleSessionIDs: Set<String>
    ) -> [ControlPlaneTask] {
        tasks
            .filter { task in
                guard isActive(task.status) else { return false }
                guard task.workspace == workspace || task.workspace.isEmpty else { return false }
                if let sid = task.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !sid.isEmpty, visibleSessionIDs.contains(sid) {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                let lr = statusRank(lhs.status)
                let rr = statusRank(rhs.status)
                if lr != rr { return lr < rr }
                if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
                if lhs.updatedMs != rhs.updatedMs { return lhs.updatedMs > rhs.updatedMs }
                return lhs.entityId < rhs.entityId
            }
    }

    static func sidebarSubtitle(for task: ControlPlaneTask) -> String {
        SidebarLinkedTask(task: task).inlineLabel ?? task.status.label
    }

    ///
    @MainActor
    static func taskMenu(for task: ControlPlaneTask, model: WorkspaceModel, window: WindowState) -> NSMenu {
        let menu = TexoMenu.make(task.title)
        let model = model, window = window
        let hasStatusAction = task.status == .inReview || task.status == .queued || task.status == .needsAttention
        let canCancel = task.status != .done && task.status != .cancelled
        let sectioned = hasStatusAction || canCancel
        if task.status == .inReview {
            if sectioned { menu.addSection("Review") }
            menu.addActionItem(title: "Accepted") {
                model.approveControlPlaneTask(task, archiveLinkedSession: true, in: window)
            }
            menu.addActionItem(title: "Send Back for Rework…") {
                ControlPlaneTaskPrompts.promptReject(task: task, model: model, hostWindow: NSApp.keyWindow)
            }
        } else if task.status == .queued || task.status == .needsAttention {
            if sectioned { menu.addSection("Dispatch") }
            menu.addActionItem(title: "Trigger Dispatch Now") {
                model.triggerControlPlaneDispatchTick()
            }
        }
        if sectioned { menu.addSection("Open") }
        if let sid = task.sessionId, !sid.isEmpty, model.session(withID: sid) != nil {
            menu.addActionItem(title: "Open Linked Session") {
                model.selectSession(sid, in: window)
            }
        }
        menu.addActionItem(title: "View in Tasks and Approvals") {
            model.openControlPlane(from: window, selectingTaskID: task.entityId)
        }
        if canCancel {
            if sectioned { menu.addSection("Danger Zone") }
            menu.addActionItem(title: "Cancel Task") {
                model.cancelControlPlaneTask(task)
            }
        }
        return menu
    }
}

enum ControlPlaneTaskBannerMetrics {
    static let height: CGFloat = 32
}

@MainActor
enum ControlPlaneTaskPrompts {
    static func promptReject(task: ControlPlaneTask, model: WorkspaceModel, hostWindow: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = L10n.tr("Request changes to “%@”", task.title)
        alert.informativeText = "Enter a reason; the task returns to pending."
        alert.addButton(withTitle: "Confirm Send Back")
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        input.placeholderString = L10n.tr("e.g. Edge cases aren't covered; add tests")
        alert.accessoryView = input
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            let note = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            model.rejectControlPlaneTask(task, note: note.isEmpty ? "Needs changes before resubmission" : note)
        }
        if let hostWindow {
            alert.beginSheetModal(for: hostWindow, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }
}

/// Pure AppKit compact status & review banner docked at the top of a session bound to a Control Plane task.
@MainActor
final class ControlPlaneTaskBannerNSView: NativeSurfaceView {
    private static let dotSize: CGFloat = 7
    private let statusDot = NativeSurfaceView(frame: .zero)
    private let summaryLabel = NSTextField(labelWithString: "")
    private let dispatchButton = NSButton(title: L10n.tr("Dispatch Now"), target: nil, action: nil)
    private let rejectButton = NSButton(title: L10n.tr("Send Back"), target: nil, action: nil)
    private let approveButton = NSButton(title: L10n.tr("Pass and Archive"), target: nil, action: nil)
    private let detailButton = NSButton(title: L10n.tr("Details"), target: nil, action: nil)
    private let cancelButton = NSButton(title: L10n.tr("Cancel"), target: nil, action: nil)

    private(set) var task: ControlPlaneTask?
    private weak var model: WorkspaceModel?
    private weak var windowState: WindowState?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = NSColor(AppTheme.surface)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = Self.dotSize / 2

        summaryLabel.font = .systemFont(ofSize: DesignTokens.TypeScale.secondary, weight: .medium)
        summaryLabel.textColor = NSColor(AppTheme.text)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for button in [dispatchButton, rejectButton, approveButton, detailButton, cancelButton] {
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.font = .systemFont(ofSize: DesignTokens.TypeScale.caption, weight: .medium)
            button.target = self
        }
        approveButton.contentTintColor = SidebarInk.accent
        dispatchButton.action = #selector(dispatchClicked)
        rejectButton.action = #selector(rejectClicked)
        approveButton.action = #selector(approveClicked)
        detailButton.action = #selector(detailClicked)
        cancelButton.action = #selector(cancelClicked)

        setAccessibilityIdentifier("control-plane-task-banner")
        addSubview(statusDot)
        addSubview(summaryLabel)
        addSubview(dispatchButton)
        addSubview(rejectButton)
        addSubview(approveButton)
        addSubview(detailButton)
        addSubview(cancelButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(task: ControlPlaneTask, model: WorkspaceModel, windowState: WindowState?) {
        self.model = model
        self.windowState = windowState
        guard self.task != task else { return }
        self.task = task

        let dotColor: NSColor
        switch task.status {
        case .inReview:
            dotColor = SidebarInk.statePassed
        case .needsAttention:
            dotColor = SidebarInk.stateWaiting
        case .running:
            dotColor = (task.waitingReason?.isEmpty == false) ? SidebarInk.stateWaiting : SidebarInk.stateBusy
        case .done:
            dotColor = SidebarInk.statePassed
        case .queued, .cancelled, .unknown:
            dotColor = SidebarInk.muted
        }
        statusDot.fillColor = dotColor

        var parts: [String] = []
        switch task.status {
        case .inReview: parts.append("Awaiting Acceptance")
        case .needsAttention: parts.append(L10n.tr("Needs attention"))
        case .running: parts.append(task.waitingReason?.isEmpty == false ? L10n.tr("Waiting for input") : "Dispatching")
        case .queued: parts.append(L10n.tr("Queued"))
        default: parts.append(task.status.label)
        }
        if let runner = task.runnerNode, !runner.isEmpty { parts.append(runner) }
        if let iso = task.isolationMode, !iso.isEmpty { parts.append(iso) }
        if let waiting = task.waitingReason, !waiting.isEmpty {
            parts.append(waiting)
        } else if let err = task.dispatchError, !err.isEmpty {
            parts.append(err)
        } else if let attn = task.attentionReason, !attn.isEmpty {
            parts.append(attn)
        } else if task.status == .inReview, let summary = task.summary, !summary.isEmpty {
            parts.append(summary.replacingOccurrences(of: "\n", with: " "))
        }
        let line = parts.joined(separator: " · ")
        summaryLabel.stringValue = line
        summaryLabel.toolTip = line

        let isReview = task.status == .inReview
        let canDispatch = task.status == .queued || task.status == .needsAttention
        let canCancel = task.status != .done && task.status != .cancelled && !isReview
        approveButton.isHidden = !isReview
        rejectButton.isHidden = !isReview
        dispatchButton.isHidden = !canDispatch
        cancelButton.isHidden = !canCancel
        detailButton.isHidden = false
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let padX: CGFloat = 12
        let gap: CGFloat = 6
        let dotSize = Self.dotSize
        statusDot.frame = NSRect(x: padX, y: floor((h - dotSize) * 0.5), width: dotSize, height: dotSize)

        let visibleButtons = [dispatchButton, rejectButton, approveButton, cancelButton, detailButton].filter { !$0.isHidden }
        var rightX = w - padX
        for button in visibleButtons.reversed() {
            button.sizeToFit()
            let bw = ceil(button.frame.width) + 4
            let bh = min(h - 6, max(20, ceil(button.frame.height)))
            rightX -= bw
            button.frame = NSRect(x: rightX, y: floor((h - bh) * 0.5), width: bw, height: bh)
            rightX -= gap
        }

        let labelX = statusDot.frame.maxX + 8
        let labelW = max(0, rightX - labelX)
        summaryLabel.sizeToFit()
        let lh = min(h - 4, ceil(summaryLabel.frame.height))
        summaryLabel.frame = NSRect(x: labelX, y: floor((h - lh) * 0.5), width: labelW, height: lh)
    }

    @objc private func dispatchClicked() {
        model?.triggerControlPlaneDispatchTick()
    }

    @objc private func rejectClicked() {
        guard let task, let model else { return }
        ControlPlaneTaskPrompts.promptReject(task: task, model: model, hostWindow: window)
    }

    @objc private func approveClicked() {
        guard let task, let model else { return }
        model.approveControlPlaneTask(task, archiveLinkedSession: true, in: windowState)
    }

    @objc private func detailClicked() {
        guard let task, let model else { return }
        model.openControlPlane(from: windowState, selectingTaskID: task.entityId)
    }

    @objc private func cancelClicked() {
        guard let task, let model else { return }
        model.cancelControlPlaneTask(task)
    }
}

/// Pure AppKit main-pane detail view for a queued / unattached Control Plane task selected in the sidebar.
@MainActor
final class ControlPlaneTaskDetailNSView: NativeSurfaceView {
    private let headerBar = NativeSurfaceView(frame: .zero)
    private let headerHairline = NativeSurfaceView(frame: .zero)
    private let titleLabel = NSTextField(labelWithString: "")
    private let statusPill = NSTextField(labelWithString: "")
    private let dispatchButton = ControlPlaneActionButton(L10n.tr("Dispatch Now"), primary: true) {}
    private let approveButton = ControlPlaneActionButton(L10n.tr("Pass"), primary: true) {}
    private let rejectButton = ControlPlaneActionButton(L10n.tr("Send Back")) {}
    private let overviewButton = ControlPlaneActionButton(L10n.tr("Task Overview")) {}
    private let cancelButton = ControlPlaneActionButton(L10n.tr("Cancel Task")) {}

    private let scrollView = NSScrollView(frame: .zero)
    private let contentStack = NSStackView(frame: .zero)

    private(set) var task: ControlPlaneTask?
    private var resolvedDirectory: String?
    private weak var model: WorkspaceModel?
    private weak var windowState: WindowState?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = NSColor(AppTheme.canvas)

        headerBar.fillColor = NSColor(AppTheme.canvas)
        headerHairline.fillColor = NSColor(AppTheme.hairline)

        titleLabel.font = .systemFont(ofSize: DesignTokens.TypeScale.title, weight: .semibold)
        titleLabel.textColor = SidebarInk.text
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1

        statusPill.font = .systemFont(ofSize: DesignTokens.TypeScale.caption, weight: .medium)
        statusPill.alignment = .center
        statusPill.wantsLayer = true
        statusPill.layer?.cornerRadius = MacRadius.small
        statusPill.layer?.masksToBounds = true

        dispatchButton.perform = { [weak self] in self?.model?.triggerControlPlaneDispatchTick() }
        approveButton.perform = { [weak self] in
            guard let self, let task = self.task else { return }
            self.model?.approveControlPlaneTask(task, archiveLinkedSession: true, in: self.windowState)
        }
        rejectButton.perform = { [weak self] in
            guard let self, let task = self.task, let model = self.model else { return }
            ControlPlaneTaskPrompts.promptReject(task: task, model: model, hostWindow: self.window)
        }
        overviewButton.perform = { [weak self] in
            guard let self, let task = self.task else { return }
            self.model?.openControlPlane(from: self.windowState, selectingTaskID: task.entityId)
        }
        cancelButton.perform = { [weak self] in
            guard let self, let task = self.task else { return }
            self.model?.cancelControlPlaneTask(task)
        }

        headerBar.addSubview(titleLabel)
        headerBar.addSubview(statusPill)
        headerBar.addSubview(dispatchButton)
        headerBar.addSubview(approveButton)
        headerBar.addSubview(rejectButton)
        headerBar.addSubview(overviewButton)
        headerBar.addSubview(cancelButton)

        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentStack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedContainerView(frame: .zero)
        docView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: docView.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
        ])
        scrollView.documentView = docView

        setAccessibilityIdentifier("control-plane-task-detail")
        addSubview(headerBar)
        addSubview(headerHairline)
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(task: ControlPlaneTask, folderName: String?, resolvedDirectory: String?, model: WorkspaceModel, windowState: WindowState?) {
        self.model = model
        self.windowState = windowState
        guard self.task != task || self.resolvedDirectory != resolvedDirectory else { return }
        self.task = task
        self.resolvedDirectory = resolvedDirectory

        titleLabel.stringValue = task.title
        statusPill.stringValue = "  \(task.status.label)  "
        let tint: NSColor
        switch task.status {
        case .needsAttention: tint = SidebarInk.stateWaiting
        case .inReview: tint = SidebarInk.statePassed
        case .running: tint = SidebarInk.stateBusy
        case .done: tint = SidebarInk.statePassed
        default: tint = SidebarInk.muted
        }
        statusPill.textColor = tint
        statusPill.layer?.backgroundColor = tint.withAlphaComponent(0.14).cgColor

        let isReview = task.status == .inReview
        let canDispatch = task.status == .queued || task.status == .needsAttention
        let canCancel = task.status != .done && task.status != .cancelled
        dispatchButton.isHidden = !canDispatch
        approveButton.isHidden = !isReview
        rejectButton.isHidden = !isReview
        cancelButton.isHidden = !canCancel
        overviewButton.isHidden = false

        for view in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        if let warning = [task.attentionReason, task.dispatchError, task.waitingReason]
            .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty }) {
            let notice = makeCard(
                title: task.status == .needsAttention ? "Needs Human Action" : L10n.tr("Waiting status"),
                body: warning,
                accent: SidebarInk.stateWaiting
            )
            contentStack.addArrangedSubview(notice)
            notice.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true
        }

        let promptCard = makeCard(title: "Task Instructions", body: task.prompt, accent: nil)
        contentStack.addArrangedSubview(promptCard)
        promptCard.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        if let summary = task.summary, !summary.isEmpty {
            let summaryCard = makeCard(title: "Execution Summary", body: summary, accent: SidebarInk.statePassed)
            contentStack.addArrangedSubview(summaryCard)
            summaryCard.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true
        }

        var metaLines: [String] = []
        metaLines.append(L10n.tr("Priority: P%lld", task.priority))
        if let folderName, !folderName.isEmpty {
            metaLines.append(L10n.tr("Group: %@", folderName))
        } else if let folder = task.folder, !folder.isEmpty {
            metaLines.append(L10n.tr("Group: %@", folder))
        }
        if let cwd = task.effectiveCwd ?? resolvedDirectory, !cwd.isEmpty {
            metaLines.append(L10n.tr("Target directory: %@", cwd))
        } else {
            metaLines.append("Target folder: unbound (bind a project folder on the group before dispatching)")
        }
        metaLines.append(L10n.tr("Isolation: %@", task.isolationMode ?? L10n.tr("Default (CoW)")))
        if let runner = task.runnerNode, !runner.isEmpty {
            metaLines.append(L10n.tr("Execution node: %@", runner))
        }
        let exec = [task.effectiveAgent, task.effectiveModel].compactMap { $0 }.joined(separator: " / ")
        if !exec.isEmpty {
            metaLines.append(L10n.tr("Execution model: %@", exec))
        }
        if let req = task.creationRequestId, !req.isEmpty {
            metaLines.append(L10n.tr("Creation request ID: %@", req))
        }
        let metaCard = makeCard(title: "Dispatch Configuration and Metadata", body: metaLines.joined(separator: "\n"), accent: nil)
        contentStack.addArrangedSubview(metaCard)
        metaCard.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -48).isActive = true

        if let sid = task.sessionId, !sid.isEmpty {
            let openBtn = ControlPlaneActionButton(L10n.tr("Open linked session (%@)", sid), primary: false) { [weak self] in
                guard let self else { return }
                self.model?.selectSession(sid, in: self.windowState)
            }
            contentStack.addArrangedSubview(openBtn)
        }

        needsLayout = true
    }

    private func makeCard(title: String, body: String, accent: NSColor?) -> NSView {
        let card = NativeSurfaceView(frame: .zero)
        card.wantsLayer = true
        card.fillColor = (accent ?? NSColor(AppTheme.surface)).withAlphaComponent(accent == nil ? 1.0 : 0.10)
        card.layer?.cornerRadius = MacRadius.medium
        card.layer?.borderWidth = 1
        card.layer?.borderColor = (accent ?? NSColor(AppTheme.hairline)).withAlphaComponent(accent == nil ? 1.0 : 0.35).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: DesignTokens.TypeScale.caption, weight: .semibold)
        heading.textColor = accent ?? SidebarInk.muted

        let text = NSTextField(wrappingLabelWithString: body)
        text.font = .systemFont(ofSize: DesignTokens.TypeScale.list)
        text.textColor = SidebarInk.text
        text.isSelectable = true
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [heading, text])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            text.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return card
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let topH = AppTheme.topBarHeight
        headerBar.frame = NSRect(x: 0, y: 0, width: w, height: topH)
        headerHairline.frame = NSRect(x: 0, y: topH, width: w, height: 1)

        let padX: CGFloat = 16
        let gap: CGFloat = 8
        let buttons = [dispatchButton, rejectButton, approveButton, cancelButton, overviewButton].filter { !$0.isHidden }
        var rightX = w - padX
        for button in buttons.reversed() {
            button.sizeToFit()
            let bw = ceil(button.frame.width) + 6
            let bh = min(topH - 8, max(24, ceil(button.frame.height)))
            rightX -= bw
            button.frame = NSRect(x: rightX, y: floor((topH - bh) * 0.5), width: bw, height: bh)
            rightX -= gap
        }

        statusPill.sizeToFit()
        let pillW = ceil(statusPill.frame.width) + 6
        let pillH = min(topH - 12, max(18, ceil(statusPill.frame.height) + 2))
        titleLabel.sizeToFit()
        let maxTitleW = max(60, rightX - padX - pillW - 12)
        let titleW = min(ceil(titleLabel.frame.width), maxTitleW)
        let titleH = min(topH - 8, ceil(titleLabel.frame.height))
        titleLabel.frame = NSRect(x: padX, y: floor((topH - titleH) * 0.5), width: titleW, height: titleH)
        statusPill.frame = NSRect(x: titleLabel.frame.maxX + 8, y: floor((topH - pillH) * 0.5), width: pillW, height: pillH)

        let bodyRect = NSRect(x: 0, y: topH + 1, width: w, height: max(0, h - topH - 1))
        scrollView.frame = bodyRect
        if let doc = scrollView.documentView {
            let fitting = contentStack.fittingSize
            doc.frame = NSRect(x: 0, y: 0, width: bodyRect.width, height: max(bodyRect.height, fitting.height))
        }
    }
}

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}
