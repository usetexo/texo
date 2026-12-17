import AppKit
import TexoCore
import UniformTypeIdentifiers

// MARK: - 1. Pure AppKit ChatInput (NSTextView + IME + Placeholder + Grid + Paste)

@MainActor
private final class NonHitPlaceholderField: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class NativeChatInputView: NSView, NSTextViewDelegate {
    let scrollView: NSScrollView
    let textView: PastingTextView
    private let placeholderField: NonHitPlaceholderField
    private(set) var isComposing = false
    private(set) var measuredContentHeight: CGFloat = 24

    var onTextChange: ((String) -> Void)?
    var onSubmit: (() -> Void)?
    var onEscape: (() -> Bool)?
    var onCompletionKey: ((Selector) -> Bool)?
    var onHeightChange: ((CGFloat) -> Void)?
    var onComposingChange: ((Bool) -> Void)?

    private var currentTypeface: AgentTypeface = .system
    private var currentFontSize: CGFloat = 14
    private var currentEditable: Bool = true

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        let scroll = PastingTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        let tv = scroll.documentView as! PastingTextView

        let pf = NonHitPlaceholderField(labelWithString: "")
        pf.isEditable = false
        pf.isSelectable = false
        pf.isBezeled = false
        pf.drawsBackground = false
        pf.lineBreakMode = .byTruncatingTail
        pf.usesSingleLineMode = true

        self.scrollView = scroll
        self.textView = tv
        self.placeholderField = pf
        super.init(frame: frameRect)

        tv.drawsBackground = false
        tv.isRichText = false
        tv.allowsUndo = true
        tv.textColor = NativePanePalette.text
        tv.insertionPointColor = NativePanePalette.accent
        tv.textContainerInset = NSSize(width: 1, height: 2)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.delegate = self
        tv.onMarkedTextChange = { [weak self] marked in
            self?.updateMarkedState(marked)
        }

        addSubview(scroll)
        addSubview(pf)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func updateMarkedState(_ marked: Bool) {
        if isComposing != marked {
            isComposing = marked
            onComposingChange?(marked)
        }
        syncPlaceholderVisibility()
    }

    private func syncPlaceholderVisibility() {
        let shouldShow = textView.string.isEmpty && !isComposing
        if placeholderField.isHidden == shouldShow {
            placeholderField.isHidden = !shouldShow
        }
    }

    func configure(
        text: String,
        placeholder: String,
        placeholderColor: NSColor,
        fontSize: CGFloat,
        typeface: AgentTypeface,
        isVisible: Bool,
        isEditable: Bool,
        onPasteImage: ((Data, String, String) -> Void)?,
        onPasteFiles: (([URL]) -> Void)?
    ) {
        if scrollView.isHidden != !isVisible {
            scrollView.isHidden = !isVisible
        }
        let fontChanged = currentFontSize != fontSize || currentTypeface != typeface
        currentFontSize = fontSize
        currentTypeface = typeface
        if fontChanged {
            textView.font = typeface.nsFont(size: fontSize)
        }
        if currentEditable != isEditable {
            currentEditable = isEditable
            textView.isEditable = isEditable
            textView.isSelectable = isEditable
        }

        placeholderField.font = typeface.nsFont(size: fontSize - 1)
        placeholderField.textColor = placeholderColor
        if placeholderField.stringValue != placeholder {
            placeholderField.stringValue = placeholder
        }

        textView.onPasteImage = onPasteImage
        textView.onPasteFiles = onPasteFiles

        if !textView.hasMarkedText(), textView.string != text {
            textView.string = text
            regrid()
        } else if fontChanged, !textView.hasMarkedText() {
            regrid()
        }
        syncPlaceholderVisibility()
        recalculateHeightAndNotify()
    }

    override func layout() {
        super.layout()
        if scrollView.frame != bounds {
            scrollView.frame = bounds
            scrollView.tile()
        }
        placeholderField.sizeToFit()
        let ph = ceil(placeholderField.frame.height)
        let pw = max(0, bounds.width - 6)
        placeholderField.frame = NSRect(x: 5, y: 2, width: pw, height: ph)
        recalculateHeightAndNotify()
    }

    private func regrid() {
        guard let cell = currentTypeface.cell, !textView.hasMarkedText(), let storage = textView.textStorage else { return }
        let base = currentTypeface.nsFont(size: currentFontSize)
        let color = NativePanePalette.text
        textView.typingAttributes = [.font: base, .foregroundColor: color]
        storage.beginEditing()
        var offset = 0
        for run in AgentGrid.runs(textView.string, font: base, cell: cell) {
            let length = (run.text as NSString).length
            storage.setAttributes(
                [.font: run.font, .kern: run.kern, .foregroundColor: color],
                range: NSRange(location: offset, length: length)
            )
            offset += length
        }
        storage.endEditing()
    }

    @discardableResult
    func recalculateHeightAndNotify() -> CGFloat {
        guard let manager = textView.layoutManager, let container = textView.textContainer else { return 24 }
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container).height
        let h = max(22, ceil(used + textView.textContainerInset.height * 2))
        if abs(h - measuredContentHeight) > 0.5 {
            measuredContentHeight = h
            onHeightChange?(h)
        }
        return h
    }

    func textDidChange(_ notification: Notification) {
        let marked = textView.hasMarkedText()
        updateMarkedState(marked)
        guard !marked else { return }
        regrid()
        let current = textView.string
        onTextChange?(current)
        recalculateHeightAndNotify()
    }

    func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
        if !view.hasMarkedText(), onCompletionKey?(selector) == true { return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            return !view.hasMarkedText() && onEscape?() == true
        }
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        if view.hasMarkedText() { return false }
        if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
            view.insertNewlineIgnoringFieldEditor(nil)
            return true
        }
        onSubmit?()
        return true
    }
}

// MARK: - 2. Drag-and-Drop Composer Surface

@MainActor
private final class ComposerDropCardView: NativeSurfaceView {
    var canAcceptDrop: () -> Bool = { false }
    var onDropURLs: ([URL]) -> Void = { _ in }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canAcceptDrop(),
              sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
            return []
        }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard canAcceptDrop(),
              let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else {
            return false
        }
        onDropURLs(urls)
        return true
    }
}

// MARK: - 3. Pure AppKit AgentComposerContainerNSView

@MainActor
final class AgentComposerContainerNSView: NSView {
    private(set) var model: AgentStreamModel
    private(set) var style: AgentPaneStyle
    var windowID: UUID? {
        didSet {
            if oldValue != windowID {
                syncBackgroundTaskWindowBinding()
            }
        }
    }
    var onIntrinsicHeightChanged: (() -> Void)?
    var openURLHandler: (URL) -> Void = { NSWorkspace.shared.open($0) }

    private let attachmentPicker = AgentAttachmentPicker()
    private var draftConflictExpanded = false

    // Optional top cards
    private var approvalCardView: NativeApprovalCardView?
    private var toolBannerView: NativeAgentToolBannerView?

    // Main composer card
    private let composerCard = ComposerDropCardView(frame: .zero)
    private lazy var composerGlass = MacGlassPlate(cornerRadius: style.composerRadius)
    private var userInputCardView: NativeUserInputCardView?
    private let userInputDivider = NativeSurfaceView(frame: .zero)

    // Replacing thumbnail controls while AppKit is resolving constraints can
    // invalidate the very same pass. Only rebuild when their input changes.
    private struct StripInput: Equatable {
        let model: ObjectIdentifier
        let ids: [UUID]
        let font: NSFont
        let foreground, muted, surface: NSColor
    }
    private var pendingStripInput: StripInput?
    private var pendingStripScroll: NSScrollView?
    private let pendingStripContent = FlippedStackContainer(frame: .zero)

    private var conflictContainer: FlippedStackContainer?
    let chatInputView = NativeChatInputView(frame: .zero)

    // Bottom bar controls (persistent across updates — zero churn!)
    private let addAttachmentButton = NativeCustomButton(frame: .zero)
    private let screenshotButton = NativeCustomButton(frame: .zero)
    private let savedPromptsButton = NativeCustomButton(frame: .zero)

    private let optionsInlineContainer = FlippedStackContainer(frame: .zero)
    private let optionsScroll = NSScrollView(frame: .zero)
    private let optionsBar = FlippedStackContainer(frame: .zero)

    private var permissionContainer: FlippedStackContainer?
    private var permissionPopUp: NSPopUpButton?
    private var permissionLabelButton: NativeCustomButton?

    private let logsButton = NativeCustomButton(frame: .zero)
    private let modelMenuButton = NativeCustomButton(frame: .zero)
    private var modelMenuAnchor: MenuAnchor!
    private var plusMenuAnchor: MenuAnchor!
    private let effortMenuButton = NativeCustomButton(frame: .zero)
    private var hasEffortControl: Bool { model.selectedThinkingOptions != nil || !model.effortMenuLevels.isEmpty }
    private var effortMenuAnchor: MenuAnchor!
    private let staticModelChip = NativeCustomButton(frame: .zero)
    private let subagentButton = NativeCustomButton(frame: .zero)
    private(set) lazy var slashCompletion = SlashPromptCompletion(agentCommands: { [weak self] in
        self?.model.availableCommands ?? []
    })

    private func acceptSlashCompletion() {
        guard let match = slashCompletion.accept(), model.canEditDraft else { return }
        model.composer.draft = match.text
    }
    private let shiftReturnHint = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 1)

    private let usageButton = NativeCustomButton(frame: .zero)
    private var usageRingState: (percent: Int, tier: Int)?
    var usageRingStateForTesting: (percent: Int, tier: Int)? { usageRingState }
    var usageRingButtonForTesting: NativeCustomButton { usageButton }
    private let recoveryField = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 1)
    private let connectionFeedbackButton = NativeLocalFeedbackButton(frame: .zero)
    private let taskFeedbackButton = NativeLocalFeedbackButton(frame: .zero)

    private let browserButton = NativeCustomButton(frame: .zero)
    private let sendButton = NativeCustomButton(frame: .zero)
    private let stopButton = NativeCustomButton(frame: .zero)

    // Popovers
    private var usageCard: AnchoredCard?
    private weak var tasksPopover: NSPopover?
    private weak var savedPromptsPopover: NSPopover?

    private(set) var measuredHeight: CGFloat = 104
    private var needsCoalescedSync = false

    override var isFlipped: Bool { true }

    init(model: AgentStreamModel, style: AgentPaneStyle = .current) {
        self.model = model
        self.style = style
        super.init(frame: .zero)
        setupControls()
        SavedPromptLibrary.shared.observeDirectly(self) { [weak self] in
            self?.scheduleCoalescedSync()
        }
        bindModel(model)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupControls() {
        let palette = NativePanePalette.resolve(style)

        composerCard.cornerRadius = style.composerRadius
        composerCard.borderWidth = 1
        composerCard.canAcceptDrop = { [weak self] in
            guard let m = self?.model else { return false }
            return m.connected && (m.supportsImages || m.supportsFiles)
        }
        composerCard.onDropURLs = { [weak self] urls in
            self?.model.attach(urls: urls)
        }
        addSubview(composerCard)
        if MacShell.glass { composerCard.addSubview(composerGlass) }

        userInputDivider.fillColor = palette.border
        composerCard.addSubview(chatInputView)

        chatInputView.onTextChange = { [weak self] next in
            guard let self else { return }
            if self.model.composer.draft != next {
                self.model.composer.draft = next
            }
            if self.model.canEditDraft { self.slashCompletion.update(draft: next, anchor: self.chatInputView) }
        }
        chatInputView.onCompletionKey = { [weak self] selector in
            guard let self, self.slashCompletion.isVisible else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): self.slashCompletion.move(-1); return true
            case #selector(NSResponder.moveDown(_:)): self.slashCompletion.move(1); return true
            case #selector(NSResponder.insertTab(_:)): self.acceptSlashCompletion(); return true
            case #selector(NSResponder.insertNewline(_:)):
                if self.slashCompletion.navigated { self.acceptSlashCompletion(); return true }
                self.slashCompletion.hide()
                return false
            case #selector(NSResponder.cancelOperation(_:)): self.slashCompletion.hide(); return true
            default: return false
            }
        }
        chatInputView.onHeightChange = { [weak self] h in
            guard let self else { return }
            if abs(self.model.composer.inputHeight - h) > 0.5 {
                self.model.composer.inputHeight = h
            }
            self.relayoutIfMounted()
        }
        chatInputView.onSubmit = { [weak self] in
            guard let self else { return }
            if self.model.composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let card = self.approvalCardView, card.superview === self, card.approveFromReturn() {
                return
            }
            self.submitDraft()
        }
        chatInputView.onEscape = { [weak self] in
            guard let self, self.model.showsStop, !self.stopButton.isHidden else { return false }
            self.pressStop()
            return true
        }

        // Attachment actions (28×28 circles)
        addAttachmentButton.shapeStyle = .circle
        addAttachmentButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.08)
        addAttachmentButton.iconImage = NativePanePalette.symbol("plus", size: MacType.body, color: palette.muted)
        addAttachmentButton.accessibilityCustomLabel = "Add Attachment"
        addAttachmentButton.toolTip = "Add attachments; you can also drag them in or press ⌘V"
        plusMenuAnchor = addAttachmentButton.attachMenuAnchor()
        addAttachmentButton.onTap = { [weak self] in self?.presentPlusMenu() }
        composerCard.addSubview(addAttachmentButton)

        screenshotButton.shapeStyle = .circle
        screenshotButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.08)
        screenshotButton.iconImage = NativePanePalette.symbol("viewfinder", size: MacType.body, color: palette.muted)
        screenshotButton.accessibilityCustomLabel = "Screenshot"
        screenshotButton.identifier = NSUserInterfaceItemIdentifier("agent-screenshot")
        screenshotButton.setAccessibilityIdentifier("agent-screenshot")
        screenshotButton.onTap = { [weak self] in self?.model.captureScreenshot() }
        composerCard.addSubview(screenshotButton)

        savedPromptsButton.shapeStyle = .circle
        savedPromptsButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.08)
        savedPromptsButton.identifier = NSUserInterfaceItemIdentifier("agent-saved-prompts")
        savedPromptsButton.setAccessibilityIdentifier("agent-saved-prompts")
        savedPromptsButton.onTap = { [weak self] in self?.toggleSavedPromptsPopover() }
        composerCard.addSubview(savedPromptsButton)

        // Options bar & scroll container
        optionsScroll.drawsBackground = false
        optionsScroll.borderType = .noBorder
        optionsScroll.hasHorizontalScroller = false
        optionsScroll.hasVerticalScroller = false
        composerCard.addSubview(optionsInlineContainer)
        composerCard.addSubview(optionsScroll)

        logsButton.shapeStyle = .rounded(MacRadius.medium)
        logsButton.hoverFill = palette.hover
        logsButton.horizontalPadding = 8
        logsButton.spacing = 5
        logsButton.toolTip = "View raw logs or export a visual report"
        logsButton.onTap = { [weak self] in
            guard let self else { return }
            NativeCtxAgentLogsSheet.present(sessionID: self.model.sessionID, remote: self.model.agentRemote, in: self.window)
        }

        modelMenuAnchor = modelMenuButton.attachMenuAnchor()
        modelMenuButton.shapeStyle = .capsule
        modelMenuButton.hoverFill = palette.hover
        modelMenuButton.borderStroke = NSColor(AppTheme.hairline)
        modelMenuButton.borderWidth = 1
        modelMenuButton.horizontalPadding = 10
        modelMenuButton.spacing = 3
        modelMenuButton.onTap = { [weak self] in
            guard let self else { return }
            if self.hasEffortControl, self.model.canSelect(.model) || self.model.canSelect(.effort) {
                self.modelMenuAnchor.popUp(AgentNativeMenus.modelAndEffortMenu(for: self.model))
            } else if self.model.canSelect(.model) {
                self.modelMenuAnchor.popUp(AgentNativeMenus.modelMenu(for: self.model))
            }
        }

        effortMenuAnchor = effortMenuButton.attachMenuAnchor()
        effortMenuButton.shapeStyle = .rounded(MacRadius.medium)
        effortMenuButton.hoverFill = palette.hover
        effortMenuButton.horizontalPadding = 6
        effortMenuButton.spacing = 3
        effortMenuButton.onTap = { [weak self] in
            guard let self, self.model.canSelect(self.model.selectedThinkingOptions == nil ? .effort : .model) else { return }
            self.effortMenuAnchor.popUp(AgentNativeMenus.effortMenu(for: self.model))
        }

        staticModelChip.isEnabled = false
        staticModelChip.shapeStyle = .capsule
        staticModelChip.borderStroke = NSColor(AppTheme.hairline)
        staticModelChip.borderWidth = 1
        staticModelChip.horizontalPadding = 10
        staticModelChip.spacing = 5

        subagentButton.shapeStyle = .rounded(MacRadius.medium)
        subagentButton.hoverFill = palette.hover
        subagentButton.horizontalPadding = 8
        subagentButton.spacing = 5
        subagentButton.toolTip = "View subsessions, pending requests, and recent activity"
        subagentButton.onTap = { [weak self] in self?.toggleTasksPopover() }

        shiftReturnHint.stringValue = L10n.tr("⇧↩ for a new line")
        optionsInlineContainer.addSubview(shiftReturnHint)

        usageButton.shapeStyle = .rounded(MacRadius.medium)
        usageButton.hoverFill = palette.hover
        usageButton.horizontalPadding = 5
        usageButton.spacing = 5
        usageButton.accessibilityCustomLabel = "View usage limits"
        usageButton.toolTip = "View usage limits and context"
        usageButton.onTap = { [weak self] in self?.toggleUsagePopover() }
        composerCard.addSubview(usageButton)

        composerCard.addSubview(recoveryField)
        composerCard.addSubview(connectionFeedbackButton)
        composerCard.addSubview(taskFeedbackButton)

        browserButton.shapeStyle = .circle
        browserButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.08)
        browserButton.accessibilityCustomLabel = "Browser"
        browserButton.toolTip = "Show this session's browser"
        browserButton.onTap = { [weak self] in self?.model.showBrowser() }
        composerCard.addSubview(browserButton)

        sendButton.shapeStyle = .circle
        sendButton.accessibilityCustomLabel = "Send Message"
        sendButton.onTap = { [weak self] in self?.submitDraft() }
        composerCard.addSubview(sendButton)

        stopButton.shapeStyle = .circle
        stopButton.identifier = NSUserInterfaceItemIdentifier("agent-stop")
        stopButton.setAccessibilityIdentifier("agent-stop")
        stopButton.onTap = { [weak self] in self?.pressStop() }
        composerCard.addSubview(stopButton)
    }

    func rebind(model nextModel: AgentStreamModel, style nextStyle: AgentPaneStyle) {
        let modelChanged = model !== nextModel
        let styleChanged = style.bodySize != nextStyle.bodySize || style.columnWidth != nextStyle.columnWidth || style.typeface != nextStyle.typeface
        if modelChanged {
            disarmStop()
            slashCompletion.hide()
            attachmentPicker.cancel()
            unbindModel(model)
            model.bindBackgroundTaskWindow(nil)
            model = nextModel
            bindModel(nextModel)
        }
        style = nextStyle
        if modelChanged || styleChanged {
            syncAndLayout(width: bounds.width > 1 ? bounds.width : 640)
        }
    }

    private func unbindModel(_ m: AgentStreamModel) {
        m.paneGate.removeDirectObserver(self)
        m.composer.removeDirectObserver(self)
        m.backgroundTaskControls.removeDirectObserver(self)
    }

    private func bindModel(_ m: AgentStreamModel) {
        m.paneGate.observeDirectly(self) { [weak self] in self?.scheduleCoalescedSync() }
        m.composer.observeDirectly(self) { [weak self] in self?.scheduleCoalescedSync() }
        m.backgroundTaskControls.observeDirectly(self) { [weak self] in self?.scheduleCoalescedSync() }
        syncBackgroundTaskWindowBinding()
    }

    private func scheduleCoalescedSync() {
        guard !needsCoalescedSync else { return }
        needsCoalescedSync = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.needsCoalescedSync = false
            self.syncBackgroundTaskWindowBinding()
            self.relayoutIfMounted()
        }
    }

    private func syncBackgroundTaskWindowBinding() {
        let activeID = (window != nil && model.paneGate.isVisible) ? windowID : nil
        model.bindBackgroundTaskWindow(activeID)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            attachmentPicker.cancel()
        }
        syncBackgroundTaskWindowBinding()
        if window != nil, bounds.width > 1 {
            _ = syncAndLayout(width: bounds.width)
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: measuredHeight)
    }

    override func layout() {
        super.layout()
        if bounds.width > 1 {
            let prev = measuredHeight
            let next = syncAndLayout(width: bounds.width)
            if abs(next - prev) > 0.5 {
                onIntrinsicHeightChanged?()
            }
        }
    }

    //
    private var stopArmedTurn: (model: AgentStreamModel, turn: String?)?
    private var stopDisarm: Task<Void, Never>?
    private var stopArmed: Bool { stopArmedTurn != nil }

    private func pressStop() {
        let target = model
        guard target.connected, target.showsStop else { return }
        if let armed = stopArmedTurn, armed.model === target, armed.turn == target.activeTurnID {
            disarmStop()
            target.cancel()
            return
        }
        stopArmedTurn = (target, target.activeTurnID)
        stopDisarm?.cancel()
        stopDisarm = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.disarmStop()
        }
        relayoutIfMounted()
    }

    private func disarmStop() {
        stopDisarm?.cancel()
        stopDisarm = nil
        guard stopArmedTurn != nil else { return }
        stopArmedTurn = nil
        relayoutIfMounted()
    }

    private func relayoutIfMounted() {
        let targetW = bounds.width > 1 ? bounds.width : 640
        let prev = measuredHeight
        let next = syncAndLayout(width: targetW)
        if abs(next - prev) > 0.5 {
            invalidateIntrinsicContentSize()
            onIntrinsicHeightChanged?()
        }
    }

    var agentLabel: String {
        switch model.agentName ?? model.agentTool {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "opencode": return "OpenCode"
        case "deepseek": return "DeepSeek"
        case "kimi": return "Kimi Code"
        case "minimax": return "MiniMax Code"
        case "grok": return "Grok Build"
        case "antigravity": return "Antigravity"
        case "texo-agent": return "Texo Agent"
        default: break
        }
        let name = (model.modelName ?? "").lowercased()
        if name.hasPrefix("claude") { return "Claude" }
        return name.hasPrefix("gpt") || name.contains("codex") ? "Codex" : "Agent"
    }

    private var placeholderText: String {
        let label = agentLabel
        if !model.connected { return "Draft now; send once the origin machine connects…" }
        if !model.configurationReady {
            return model.error == nil ? L10n.tr("Starting %@…", label) : "Launch failed; check the status in the composer"
        }
        if let input = model.pendingUserInput, !input.isAsync {
            if let terminal = input.terminalCard {
                return terminal.kind == "theme" ? "Complete the setup above first" : "Complete the action above first"
            }
            return "Answer the question above first"
        }
        if model.pendingApproval != nil { return L10n.tr("Handle the approval above first") }
        if model.busy {
            return model.supportsSteer
                ? L10n.tr("%@ is working. You can add instructions at any time.", label)
                : L10n.tr("%@ is replying…", label)
        }
        return model.ongoingActivityLabel ?? L10n.tr("Reply, or type / for common commands")
    }

    private var canSend: Bool {
        !model.composer.hasDraftConflict && model.canSubmit(model.composer.draft)
    }

    private func submitDraft() {
        model.composer.submit(to: model)
    }

    private func pickAttachments() {
        attachmentPicker.show(
            in: window ?? NSApp.keyWindow,
            supportsFiles: model.supportsFiles,
            message: L10n.tr("Choose attachments for %@", agentLabel)
        ) { [weak model] urls in
            model?.attach(urls: urls)
        }
    }

    private func toggleUsagePopover() {
        if let existing = usageCard, existing.isShown {
            existing.close()
            return
        }
        let vc = NativeUsagePopoverController(model: model, style: style)
        let card = AnchoredCard()
        vc.card = card
        vc.loadViewIfNeeded()
        let palette = NativePanePalette.resolve(style)
        card.onClose = { [weak self] in self?.usageButton.normalFill = .clear }
        usageButton.normalFill = palette.hover
        card.show(vc, size: vc.preferredContentSize, anchor: usageButton)
        usageCard = card
    }

    static func subagentApproval(in model: AgentStreamModel)
        -> (task: AgentBackgroundTask, target: AgentTaskControlTarget, approval: AgentStreamApproval)? {
        for task in model.backgroundTasks where task.showsApprovalControls {
            guard let target = model.backgroundTaskControls.targets[task.id], let request = task.requestID else { continue }
            let approval = AgentStreamApproval(
                id: "subagent:\(task.id):\(request)",
                callID: request,
                name: "subagent_request",
                summary: task.displayRequestSummary ?? "A subagent is waiting for your approval",
                allowedDecisions: ["allow_once", "deny"]
            )
            return (task, target, approval)
        }
        return nil
    }

    static let keepsSubagentButtonInComposer = false

    private func toggleTasksPopover(anchor: NSView? = nil) {
        if let existing = tasksPopover, existing.isShown {
            existing.performClose(nil)
            return
        }
        model.backgroundTaskControls.selectedTaskID = nil
        let vc = NativeBackgroundTasksPopoverController(streamModel: model, style: style)
        let pop = NSPopover()
        pop.behavior = .transient
        vc.popover = pop
        pop.contentViewController = vc
        vc.loadViewIfNeeded()
        if vc.preferredContentSize.width > 0, vc.preferredContentSize.height > 0 {
            pop.contentSize = vc.preferredContentSize
        }
        let target = anchor ?? subagentButton
        pop.show(relativeTo: target.bounds, of: target, preferredEdge: anchor == nil ? .minY : .maxY)
        tasksPopover = pop
    }

    private func presentPlusMenu() {
        let menu = TexoMenu.make("Add")
        let canAttach = model.connected && (model.supportsImages || model.supportsFiles)
        if model.supportsBrowser { menu.addSection("Add") }
        menu.addActionItem(title: L10n.tr("Add Attachment…"), enabled: canAttach,
                           toolTip: canAttach ? nil : L10n.tr("This agent doesn't accept attachments, or isn't connected yet")) { [weak self] in
            self?.pickAttachments()
        }
        menu.addActionItem(title: model.capturingScreenshot ? L10n.tr("Taking a screenshot…") : L10n.tr("Screenshot"),
                           enabled: canAttach && !model.capturingScreenshot,
                           toolTip: L10n.tr("Drag to select, Space to switch windows, Esc to cancel")) { [weak self] in
            self?.model.captureScreenshot()
        }
        let promptHasErr = SavedPromptLibrary.shared.loadError != nil
        menu.addActionItem(title: promptHasErr ? L10n.tr("Common Commands (needs attention)…") : L10n.tr("Common Commands…")) { [weak self] in
            self?.toggleSavedPromptsPopover()
        }
        if model.supportsBrowser {
            menu.addSection("Browser")
            menu.addActionItem(title: L10n.tr("Quote Browser Page"), enabled: model.connected) { [weak self] in
                self?.model.showBrowser()
            }
        }
        plusMenuAnchor.popUp(SnapshotMenu(of: menu))
    }

    private func toggleSavedPromptsPopover() {
        if let existing = savedPromptsPopover, existing.isShown {
            existing.performClose(nil)
            return
        }
        let pop = NSPopover()
        pop.behavior = .transient
        let vc = NativeSavedPromptsPopoverController(
            style: style,
            getDraft: { [weak self] in self?.model.composer.draft ?? "" },
            setDraft: { [weak self] next in self?.model.composer.draft = next },
            canEdit: { [weak self] in self?.model.canEditDraft ?? false },
            onClose: { [weak pop] in pop?.performClose(nil) }
        )
        vc.popover = pop
        pop.contentViewController = vc
        vc.loadViewIfNeeded()
        if vc.preferredContentSize.width > 0, vc.preferredContentSize.height > 0 {
            pop.contentSize = vc.preferredContentSize
        }
        pop.show(relativeTo: addAttachmentButton.bounds, of: addAttachmentButton, preferredEdge: .minY)
        savedPromptsPopover = pop
    }

    // MARK: - Synchronous Single-Pass Layout

    @discardableResult
    func syncAndLayout(width: CGFloat) -> CGFloat {
        let palette = NativePanePalette.resolve(style)
        let clampedW = max(120, width)
        let colW = min(style.columnWidth, max(88, clampedW - 32))
        let colX = max(16, floor((clampedW - colW) * 0.5))

        var y: CGFloat = 4

        // 1. Optional Approval Card
        if let approval = model.pendingApproval {
            let card = approvalCardView ?? {
                let v = NativeApprovalCardView(frame: .zero)
                v.onIntrinsicHeightChanged = { [weak self] in self?.relayoutIfMounted() }
                return v
            }()
            approvalCardView = card
            if card.superview !== self { addSubview(card) }
            let approvalID = approval.id
            let ah = card.configure(
                approval: approval,
                agentLabel: agentLabel,
                style: style,
                supportsSessionApproval: model.supportsSessionApproval,
                connected: model.connected,
                remote: model.agentRemote,
                cwd: model.cwd,
                confirmingWorkspaceTrust: model.workspaceTrustPendingID == approvalID,
                openURL: { [weak self] url in self?.openURLHandler(url) },
                width: colW
            ) { [weak model] decision in
                _ = model?.decide(decision, approvalID: approvalID)
            }
            card.frame = NSRect(x: colX, y: y, width: colW, height: ah)
            y += ah + 8
        } else if let pending = Self.subagentApproval(in: model) {
            let card = approvalCardView ?? {
                let v = NativeApprovalCardView(frame: .zero)
                v.onIntrinsicHeightChanged = { [weak self] in self?.relayoutIfMounted() }
                return v
            }()
            approvalCardView = card
            if card.superview !== self { addSubview(card) }
            let target = pending.target
            let ah = card.configure(
                approval: pending.approval,
                agentLabel: pending.task.displayTitle,
                style: style,
                supportsSessionApproval: false,
                connected: model.canControlBackgroundTasks && !model.backgroundTaskControls.blocked(pending.task),
                remote: model.agentRemote,
                cwd: nil,
                openURL: { [weak self] url in self?.openURLHandler(url) },
                source: L10n.tr("From subagent “%@”", pending.task.displayTitle),
                width: colW
            ) { [weak model] decision in
                _ = model?.controlBackgroundTask(decision == "deny" ? .deny(target) : .approve(target))
            }
            card.frame = NSRect(x: colX, y: y, width: colW, height: ah)
            y += ah + 8
        } else {
            approvalCardView?.removeFromSuperview()
        }

        // 2. Optional Attached AgentToolBanner (0pt gap above composerCard)
        if let toolID = model.agentTool {
            let banner = toolBannerView ?? {
                let v = NativeAgentToolBannerView(frame: .zero)
                v.onHeightChanged = { [weak self] in self?.relayoutIfMounted() }
                return v
            }()
            toolBannerView = banner
            if banner.superview !== self { addSubview(banner) }
            let bh = banner.configure(
                toolID: toolID,
                style: style,
                attached: true,
                tools: AgentTools.forRemote(model.agentRemote),
                width: colW
            )
            banner.frame = NSRect(x: colX, y: y, width: colW, height: bh)
            y += bh
        } else {
            toolBannerView?.removeFromSuperview()
        }

        // 3. Composer Card interior
        composerCard.fillColor = MacShell.glass ? .clear : palette.card
        composerCard.borderColor = model.pendingUserInput != nil
            ? NativePanePalette.stateWaiting.withAlphaComponent(0.45)
            : (MacShell.glass ? MacGlass.lightOnly(palette.ring) : palette.ring)

        var cardY: CGFloat = 0
        let cardInnerW = max(60, colW - 28)

        // 3a. Optional UserInputCard
        if let input = model.pendingUserInput {
            let uCard = userInputCardView ?? {
                let v = NativeUserInputCardView(frame: .zero)
                v.onIntrinsicHeightChanged = { [weak self] in self?.relayoutIfMounted() }
                return v
            }()
            userInputCardView = uCard
            if uCard.superview !== composerCard { composerCard.addSubview(uCard) }
            if userInputDivider.superview !== composerCard { composerCard.addSubview(userInputDivider) }
            let reqID = input.id
            let menuID = input.terminalMenu?.identity
            let uh = uCard.configure(
                input: input,
                agentLabel: agentLabel,
                style: style,
                navigating: model.navigatingTerminalMenu,
                width: cardInnerW
            ) { [weak model] answers in
                _ = model?.respond(answers, requestID: reqID, menuIdentity: menuID)
            }
            uCard.frame = NSRect(x: 14, y: cardY + 12, width: cardInnerW, height: uh)
            cardY += 12 + uh + 12
            userInputDivider.frame = NSRect(x: 0, y: cardY, width: colW, height: 1)
            cardY += 1
        } else {
            userInputCardView?.removeFromSuperview()
            userInputDivider.removeFromSuperview()
        }

        // 3b. Optional Pending Attachments Strip
        if model.hasPendingAttachments {
            let strip = pendingStripScroll ?? {
                let sc = NSScrollView(frame: .zero)
                sc.drawsBackground = false
                sc.borderType = .noBorder
                sc.hasHorizontalScroller = false
                sc.hasVerticalScroller = false
                sc.documentView = pendingStripContent
                return sc
            }()
            pendingStripScroll = strip
            if strip.superview !== composerCard { composerCard.addSubview(strip) }
            let stripH = rebuildPendingAttachmentsStrip(palette: palette)
            cardY += 12
            strip.frame = NSRect(x: 14, y: cardY, width: cardInnerW, height: stripH)
            cardY += stripH
        } else {
            if pendingStripInput != nil {
                pendingStripInput = nil
                pendingStripContent.subviews.forEach { $0.removeFromSuperview() }
            }
            pendingStripScroll?.removeFromSuperview()
        }

        // 3c. Optional Draft Conflict Bar
        if let original = model.composer.draftConflict {
            let cc = conflictContainer ?? FlippedStackContainer(frame: .zero)
            conflictContainer = cc
            if cc.superview !== composerCard { composerCard.addSubview(cc) }
            cardY += 10
            let ch = rebuildConflictBar(in: cc, original: original.text, width: cardInnerW, palette: palette)
            cc.frame = NSRect(x: 14, y: cardY, width: cardInnerW, height: ch)
            cardY += ch
        } else {
            conflictContainer?.removeFromSuperview()
        }

        // 3d. NativeChatInputView
        cardY += model.hasPendingAttachments ? 8 : 12
        chatInputView.configure(
            text: model.composer.draft,
            placeholder: placeholderText,
            placeholderColor: palette.muted,
            fontSize: style.bodySize,
            typeface: style.typeface,
            isVisible: model.paneGate.isVisible,
            isEditable: model.canEditDraft,
            onPasteImage: model.connected && model.supportsImages
                ? { [weak model] data, name, mime in model?.attach(data: data, name: name, mime: mime) }
                : nil,
            onPasteFiles: model.connected && (model.supportsFiles || model.supportsImages)
                ? { [weak model] urls in model?.attach(urls: urls) }
                : nil
        )
        let inputH = min(max(model.composer.inputHeight, 24), 160)
        chatInputView.frame = NSRect(x: 14, y: cardY, width: cardInnerW, height: inputH)
        cardY += inputH + 4

        // 3e. Bottom Toolbar Row (padding: horizontal 12, top 6, bottom 10; row height 32)
        let barTop = cardY + 6
        let barCenterY = barTop + 16
        var leftX: CGFloat = 12

        let promptHasErr = SavedPromptLibrary.shared.loadError != nil
        addAttachmentButton.isHidden = false
        addAttachmentButton.isEnabled = true
        addAttachmentButton.iconImage = NativePanePalette.symbol(promptHasErr ? "exclamationmark.circle" : "plus", size: MacType.body,
                                                                 color: promptHasErr ? NativePanePalette.stateWaiting : palette.muted)
        addAttachmentButton.toolTip = promptHasErr ? "Commands need attention; attachments and screenshots are here too" : "Attachments, Screenshots, Commands"
        addAttachmentButton.frame = NSRect(x: leftX, y: barCenterY - 14, width: 28, height: 28)
        leftX += 28 + 4
        screenshotButton.isHidden = true
        savedPromptsButton.isHidden = true

        // Right-side actions (from colW - 12 leftward)
        var rightX = colW - 12

        // Primary action(s): Stop / Send / Browser
        let blockingSyncInput = model.pendingUserInput?.isAsync == false
        if blockingSyncInput {
            stopButton.isHidden = true
            sendButton.isHidden = true
        } else if model.showsStop {
            stopButton.isHidden = false
            stopButton.isEnabled = model.connected
            if stopArmed {
                let failed = NSColor(AppTheme.stateFailed)
                stopButton.shapeStyle = .capsule
                stopButton.normalFill = failed
                stopButton.hoverFill = failed
                stopButton.iconImage = nil
                stopButton.titleFont = .systemFont(ofSize: MacType.secondary, weight: .semibold)
                stopButton.titleColor = NSColor(AppTheme.canvas)
                stopButton.titleText = L10n.tr("Press again to stop")
                stopButton.horizontalPadding = 12
                stopButton.accessibilityCustomLabel = "Press again to stop"
                stopButton.toolTip = "Press again within 3 seconds (or Esc) to stop; otherwise it resumes"
                let width = ceil(stopButton.fittingWidth())
                rightX -= width
                stopButton.frame = NSRect(x: rightX, y: barCenterY - 15, width: width, height: 30)
            } else {
                stopButton.shapeStyle = .circle
                stopButton.titleText = ""
                stopButton.normalFill = palette.foreground.withAlphaComponent(0.14)
                stopButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.20)
                stopButton.iconImage = NativePanePalette.symbol("stop.fill", size: MacType.caption, weight: .bold, color: palette.foreground)
                stopButton.accessibilityCustomLabel = model.hasOngoingActivity ? "Stop Ongoing Task" : "Stop This Turn"
                stopButton.toolTip = (model.ongoingActivityLabel ?? "Stop This Turn") + "(press twice, or Esc twice)"
                rightX -= 32
                stopButton.frame = NSRect(x: rightX, y: barCenterY - 15, width: 30, height: 30)
            }

            if (!model.busy || model.supportsSteer) && canSend {
                rightX -= 8 + 32
                configureSendButton(at: rightX, centerY: barCenterY, palette: palette, help: "Add instructions and continue this turn")
            } else {
                sendButton.isHidden = true
            }
        } else {
            stopButton.isHidden = true
            rightX -= 32
            configureSendButton(at: rightX, centerY: barCenterY, palette: palette, help: model.connected ? "Send Message (↩)" : "Send once the origin machine connects")
        }

        browserButton.isHidden = true

        // Task feedback button
        if let taskErr = model.backgroundTaskControls.feedbackError {
            taskFeedbackButton.configure(title: "Background task control needs attention", error: taskErr)
            let fw = taskFeedbackButton.fittingSize.width
            rightX -= 4 + fw
            taskFeedbackButton.frame = NSRect(x: rightX, y: barCenterY - 13, width: fw, height: 26)
        } else {
            taskFeedbackButton.configure(title: "", error: nil)
        }

        // Connection feedback button
        if let connErr = model.composer.feedbackError {
            let hasConn = model.composer.connectionError != nil
            connectionFeedbackButton.configure(
                title: hasConn ? "Connection and Delivery Status" : "Session needs attention",
                error: connErr,
                label: hasConn ? (model.connected ? "Delivery unconfirmed" : "Connection problem") : nil,
                recoveryTitle: hasConn ? "Reconnect" : nil,
                recover: hasConn ? { [weak model] in model?.reconnect() } : nil,
                secondaryTitle: model.canEndDeliveryWait ? "Keep the Message and Stop Waiting" : nil,
                secondaryAction: model.canEndDeliveryWait ? { [weak model] in model?.endDeliveryWait() } : nil
            )
            let fw = connectionFeedbackButton.fittingSize.width
            rightX -= 4 + fw
            connectionFeedbackButton.frame = NSRect(x: rightX, y: barCenterY - 13, width: fw, height: 26)
        } else {
            connectionFeedbackButton.configure(title: "", error: nil)
        }

        // Recovery label
        if let rec = model.recoveryLabel, !rec.isEmpty {
            recoveryField.isHidden = false
            recoveryField.textColor = palette.muted
            recoveryField.stringValue = rec
            recoveryField.sizeToFit()
            let rw = min(140, ceil(recoveryField.frame.width))
            rightX -= 4 + rw
            recoveryField.frame = NSRect(x: rightX, y: barCenterY - 7, width: rw, height: 15)
        } else {
            recoveryField.isHidden = true
        }

        // Usage button
        let showsUsageBtn = model.panelCapabilities.supports(.usage) || !model.usage.windows.isEmpty || model.usage.context != nil || model.usage.supported == true
        if showsUsageBtn {
            usageButton.isHidden = false
            let activeModelID = model.selectedModel
            let activeModelName = activeModelID.map { model.displayName(of: $0) } ?? model.modelName
            let windows = model.usage.relevantWindows(forModel: activeModelID, displayName: activeModelName)
            let fraction = windows.map(\.fraction).max()
            let state: (percent: Int, tier: Int) = if let fraction {
                (Int((fraction * 100).rounded()), fraction >= 0.95 ? 2 : fraction >= 0.8 ? 1 : 0)
            } else {
                (-1, -1)
            }
            if usageRingState.map({ $0.percent != state.percent || $0.tier != state.tier }) ?? true {
                usageRingState = state
                usageButton.iconImage = NativeUsagePopoverController.ring(fraction: fraction)
            }
            usageButton.titleText = ""
            let prefix = L10n.tr("Usage limits:")
            let sep = prefix.hasSuffix(":") ? " " : ""
            usageButton.toolTip = windows.isEmpty ? L10n.tr("View usage limits and context")
                : prefix + sep + windows.map { L10n.tr("%@: %@ used", $0.localizedLabel, $0.percent) }.joined(separator: L10n.tr(", "))
            rightX -= 4 + 26
            usageButton.frame = NSRect(x: rightX, y: barCenterY - 13, width: 26, height: 26)
        } else {
            usageButton.isHidden = true
        }

        // Middle Options Area (Synchronous 1-pass fit check!)
        let availOptionsW = max(0, rightX - 4 - leftX)
        layoutOptionsArea(leftX: leftX, centerY: barCenterY, availableWidth: availOptionsW, palette: palette)

        let cardH = barTop + 32 + 10
        composerCard.frame = NSRect(x: colX, y: y, width: colW, height: cardH)
        if MacShell.glass { composerGlass.frame = composerCard.bounds }
        let totalH = ceil(y + cardH + 16)
        let heightChanged = abs(totalH - measuredHeight) > 0.5
        measuredHeight = totalH
        if heightChanged {
            invalidateIntrinsicContentSize()
        }
        return totalH
    }

    private func configureSendButton(at x: CGFloat, centerY: CGFloat, palette: NativePanePalette.Resolved, help: String) {
        sendButton.isHidden = false
        let enabled = model.connected && canSend
        sendButton.isEnabled = enabled
        sendButton.normalFill = enabled ? palette.primary : palette.foreground.withAlphaComponent(0.08)
        sendButton.hoverFill = enabled ? NSColor(AppTheme.controlPrimaryHover) : .clear
        sendButton.iconImage = NativePanePalette.symbol("arrow.up", size: MacType.list, weight: .semibold, color: enabled ? NSColor(AppTheme.onControlPrimary) : palette.muted)
        sendButton.toolTip = help
        sendButton.frame = NSRect(x: x, y: centerY - 15, width: 30, height: 30)
    }

    private func ensurePermissionControl(palette: NativePanePalette.Resolved) -> (view: NSView, width: CGFloat) {
        let container: FlippedStackContainer
        let popup: NSPopUpButton
        let displayBtn: NativeCustomButton
        if let existingC = permissionContainer, let existingP = permissionPopUp, let existingB = permissionLabelButton {
            container = existingC
            popup = existingP
            displayBtn = existingB
        } else {
            let c = FlippedStackContainer(frame: .zero)
            let b = NativeCustomButton(frame: .zero)
            b.shapeStyle = .capsule
            b.hoverFill = palette.hover
            b.borderStroke = NSColor(AppTheme.hairline)
            b.borderWidth = 1
            b.horizontalPadding = 10
            b.spacing = 3
            c.addSubview(b)

            // Persistent NSPopUpButton initialized ONCE per composer instance!
            let p = NSPopUpButton(frame: .zero, pullsDown: true)
            p.isBordered = false
            p.alphaValue = 0.02
            (p.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
            c.addSubview(p)

            permissionContainer = c
            permissionPopUp = p
            permissionLabelButton = b
            container = c
            popup = p
            displayBtn = b
        }

        let canSelect = model.canSelect(.permission)
        displayBtn.titleFont = style.typeface.nsFont(size: 12)
        displayBtn.titleColor = canSelect ? palette.foreground : palette.foreground.withAlphaComponent(0.5)
        displayBtn.titleText = model.modeSelectionLabel
        displayBtn.secondaryIconImage = model.isSelectionPending(.permission)
            ? NativePanePalette.symbol("clock", size: MacType.footnote, color: palette.muted) : nil
        displayBtn.trailingIconImage = nil
        let w = displayBtn.fittingWidth()
        displayBtn.frame = NSRect(x: 0, y: 0, width: w, height: 26)

        popup.menu = AgentNativeMenus.permissionMenu(for: model)
        popup.isEnabled = canSelect
        popup.toolTip = model.selectionHelp(.permission)
        popup.frame = NSRect(x: 0, y: 0, width: w, height: 26)
        container.frame = NSRect(x: 0, y: 0, width: w, height: 26)
        return (container, w)
    }

    private func layoutOptionsArea(leftX: CGFloat, centerY: CGFloat, availableWidth: CGFloat, palette: NativePanePalette.Resolved) {
        let smallFont = style.typeface.nsFont(size: style.smallSize)
        let tinyFont = style.typeface.nsFont(size: style.tinySize)

        var baseItems: [(view: NSView, width: CGFloat)] = []
        let hasPerm = model.supportsPermissionMode && !model.permissionModes.isEmpty
        let permFirst = model.panelCapabilities.supports(.sessionMode)

        if hasPerm && permFirst {
            baseItems.append(ensurePermissionControl(palette: palette))
        } else if !hasPerm {
            permissionContainer?.removeFromSuperview()
        }

        logsButton.removeFromSuperview()

        if model.supportsModelSelect, !model.models.isEmpty || model.supportsModelRefresh {
            staticModelChip.removeFromSuperview()
            let efforts = model.effortMenuLevels
            let hasSwitch = model.selectedThinkingOptions != nil
            let mergesEffort = hasSwitch || !efforts.isEmpty
            let canSelModel = model.canSelect(.model) || (mergesEffort && model.canSelect(hasSwitch ? .model : .effort))
            let mTitle = model.selectedModel.map(model.displayName(of:)) ?? agentLabel
            let effortShort = model.effortChipValue
            let chipTitle = mergesEffort && !effortShort.isEmpty ? "\(mTitle) · \(effortShort)" : mTitle
            modelMenuButton.isEnabled = canSelModel
            modelMenuButton.titleFont = style.typeface.nsFont(size: 12)
            modelMenuButton.titleColor = canSelModel ? palette.foreground : palette.foreground.withAlphaComponent(0.5)
            modelMenuButton.titleText = chipTitle
            modelMenuButton.secondaryIconImage = model.isSelectionPending(.model)
                ? NativePanePalette.symbol("clock", size: MacType.footnote, color: palette.muted) : nil
            modelMenuButton.trailingIconImage = nil
            modelMenuButton.accessibilityCustomLabel = "Model:" + chipTitle
            modelMenuButton.toolTip = mergesEffort
                ? "Model and thinking." + model.selectionHelp(.model)
                : model.selectionHelp(.model)
            baseItems.append((modelMenuButton, modelMenuButton.fittingWidth()))
            effortMenuButton.removeFromSuperview()
        } else {
            modelMenuButton.removeFromSuperview()
            effortMenuButton.removeFromSuperview()
            staticModelChip.iconImage = nil
            staticModelChip.titleFont = smallFont
            staticModelChip.titleColor = palette.foreground
            staticModelChip.titleText = model.modelName ?? agentLabel
            baseItems.append((staticModelChip, staticModelChip.fittingWidth()))
        }

        if hasPerm && !permFirst {
            baseItems.append(ensurePermissionControl(palette: palette))
        }

        if Self.keepsSubagentButtonInComposer, model.supportsBackgroundTasks, !model.backgroundTasks.isEmpty {
            subagentButton.iconImage = NativePanePalette.symbol("person.2", size: MacType.caption, color: palette.muted)
            subagentButton.titleFont = MetricTypography.font(size: style.smallSize)
            subagentButton.titleColor = palette.muted
            subagentButton.titleText = L10n.tr("Subsessions %lld", model.backgroundTasks.count)
            if let attn = AgentBackgroundTask.attentionSummary(model.backgroundTasks) {
                subagentButton.badgeText = "· \(attn)"
                subagentButton.badgeColor = NativePanePalette.stateWaiting
            } else {
                subagentButton.badgeText = nil
            }
            baseItems.append((subagentButton, subagentButton.fittingWidth()))
        } else {
            subagentButton.removeFromSuperview()
        }

        let baseWidth = baseItems.reduce(CGFloat(0)) { $0 + $1.width } + CGFloat(max(0, baseItems.count - 1)) * 2
        let fullWidth = baseWidth

        let showsHint = model.configurationReady && model.canAcceptPrompt
        var hintW: CGFloat = 0
        if showsHint {
            shiftReturnHint.font = tinyFont
            shiftReturnHint.textColor = palette.muted
            shiftReturnHint.sizeToFit()
            hintW = ceil(shiftReturnHint.frame.width)
        }

        let neededForInline = fullWidth + ComposerFit.gap + (showsHint ? 8 + hintW : 0)
        let isCompact = neededForInline > availableWidth + 0.5

        var activeSet: Set<ObjectIdentifier> = []
        var ox: CGFloat = 0
        for (idx, item) in baseItems.enumerated() {
            if idx > 0 { ox += 2 }
            activeSet.insert(ObjectIdentifier(item.view))
            if item.view.superview !== optionsBar { optionsBar.addSubview(item.view) }
            item.view.frame = NSRect(x: ox, y: 0, width: item.width, height: 26)
            ox += item.width
        }


        for sub in optionsBar.subviews where !activeSet.contains(ObjectIdentifier(sub)) {
            sub.removeFromSuperview()
        }
        optionsBar.frame = NSRect(x: 0, y: 0, width: ox, height: 26)

        if isCompact {
            optionsInlineContainer.isHidden = true
            optionsScroll.isHidden = false
            if optionsScroll.documentView !== optionsBar {
                optionsScroll.documentView = optionsBar
            }
            optionsScroll.frame = NSRect(x: leftX, y: centerY - 13, width: availableWidth, height: 26)
        } else {
            optionsScroll.isHidden = true
            if optionsScroll.documentView === optionsBar {
                optionsScroll.documentView = nil
            }
            optionsInlineContainer.isHidden = false
            if optionsBar.superview !== optionsInlineContainer {
                optionsInlineContainer.addSubview(optionsBar)
            }
            optionsInlineContainer.frame = NSRect(x: leftX, y: centerY - 13, width: availableWidth, height: 26)
            if showsHint {
                shiftReturnHint.isHidden = false
                let hh = ceil(shiftReturnHint.frame.height)
                shiftReturnHint.frame = NSRect(x: max(ox + 8, availableWidth - hintW), y: floor((26 - hh) * 0.5), width: hintW, height: hh)
            } else {
                shiftReturnHint.isHidden = true
            }
        }
    }

    private func rebuildPendingAttachmentsStrip(palette: NativePanePalette.Resolved) -> CGFloat {
        let items = model.pendingImages + model.pendingFiles
        let tinyFont = style.typeface.nsFont(size: style.tinySize)
        let input = StripInput(model: ObjectIdentifier(model), ids: items.map(\.id), font: tinyFont,
                               foreground: palette.foreground, muted: palette.muted, surface: palette.messageSurface)
        if pendingStripInput == input { return pendingStripContent.frame.height }
        pendingStripInput = input
        pendingStripContent.subviews.forEach { $0.removeFromSuperview() }
        var x: CGFloat = 0
        var maxH: CGFloat = 38

        for (idx, item) in items.enumerated() {
            if idx > 0 { x += 8 }
            let slot = FlippedStackContainer(frame: .zero)
            let bodySize: NSSize
            if let preview = item.preview {
                let thumb = NativeImageThumbnailButton(frame: .zero)
                let itemName = item.name
                let sz = thumb.configure(image: preview, name: itemName, maxSize: NSSize(width: 120, height: 64)) { [weak self] in
                    NativeImagePreviewSheet.present(AgentImagePreviewItem(image: preview, name: itemName), in: self?.window)
                }
                thumb.frame = NSRect(x: 0, y: 5, width: sz.width, height: sz.height)
                slot.addSubview(thumb)
                bodySize = sz
            } else {
                let chip = NativeSurfaceView(frame: .zero)
                chip.cornerRadius = MacRadius.medium
                chip.fillColor = palette.messageSurface
                chip.toolTip = item.name
                let iv = NSImageView(frame: NSRect(x: 10, y: 11, width: 13, height: 14))
                iv.image = NativePanePalette.symbol("doc", size: MacType.secondary, color: palette.muted)
                let lbl = NativeLabel.make(font: tinyFont, color: palette.foreground, lines: 1, breakMode: .byTruncatingMiddle)
                lbl.stringValue = item.name
                lbl.sizeToFit()
                let tw = min(142, ceil(lbl.frame.width))
                lbl.frame = NSRect(x: 28, y: 10, width: tw, height: 16)
                chip.addSubview(iv)
                chip.addSubview(lbl)
                let cw = 28 + tw + 10
                chip.frame = NSRect(x: 0, y: 5, width: cw, height: 36)
                slot.addSubview(chip)
                bodySize = NSSize(width: cw, height: 36)
            }

            let rm = NativeCustomButton(frame: NSRect(x: bodySize.width - 11, y: 0, width: 16, height: 16))
            rm.shapeStyle = .circle
            rm.normalFill = NSColor(AppTheme.mediaScrim).withAlphaComponent(0.65)
            rm.iconImage = NativePanePalette.symbol("xmark", size: MacIcon.micro, weight: .bold, color: NSColor(AppTheme.onMedia))
            rm.toolTip = L10n.tr("Remove %@", item.name)
            rm.accessibilityCustomLabel = L10n.tr("Remove %@", item.name)
            let itemID = item.id
            rm.onTap = { [weak model] in model?.removePending(itemID) }
            slot.addSubview(rm)

            let sw = bodySize.width + 5
            let sh = bodySize.height + 5
            slot.frame = NSRect(x: x, y: 0, width: sw, height: sh)
            pendingStripContent.addSubview(slot)
            x += sw
            maxH = max(maxH, sh)
        }

        pendingStripContent.frame = NSRect(x: 0, y: 0, width: x + 5, height: maxH)
        return maxH
    }

    private func rebuildConflictBar(in container: FlippedStackContainer, original: String, width: CGFloat, palette: NativePanePalette.Resolved) -> CGFloat {
        container.subviews.forEach { $0.removeFromSuperview() }
        let smallFont = style.typeface.nsFont(size: style.smallSize)
        let toggle = NativeCustomButton(frame: .zero)
        toggle.horizontalPadding = 0
        toggle.iconImage = NativePanePalette.symbol(draftConflictExpanded ? "chevron.down" : "chevron.right", size: MacIcon.small, weight: .semibold, color: NativePanePalette.stateWaiting)
        toggle.titleText = L10n.tr("Draft updated elsewhere")
        toggle.titleFont = smallFont
        toggle.titleColor = NativePanePalette.stateWaiting
        toggle.onTap = { [weak self] in
            self?.draftConflictExpanded.toggle()
            self?.relayoutIfMounted()
        }
        toggle.frame = NSRect(x: 0, y: 0, width: toggle.fittingWidth() + 8, height: 20)
        container.addSubview(toggle)
        guard draftConflictExpanded else { return 20 }

        var y: CGFloat = 26
        let note = NativeLabel.make(font: smallFont, color: palette.muted, lines: 1)
        note.stringValue = L10n.tr("Your current input is kept; check the other draft before choosing.")
        note.frame = NSRect(x: 0, y: y, width: width, height: 16)
        container.addSubview(note)
        y += 22

        let sc = NSScrollView(frame: .zero)
        sc.drawsBackground = false
        sc.borderType = .noBorder
        sc.hasVerticalScroller = true
        let doc = FlippedApprovalTextView()
        let fullH = doc.configure(text: original.isEmpty ? "(empty draft)" : original, typeface: style.typeface, size: style.smallSize, mono: false, color: palette.foreground, width: width, verticalPad: 4)
        let sh = min(120, fullH)
        sc.documentView = doc
        sc.frame = NSRect(x: 0, y: y, width: width, height: sh)
        container.addSubview(sc)
        y += sh + 8

        let useOrig = NativeCustomButton(frame: .zero)
        useOrig.shapeStyle = .rounded(MacRadius.medium)
        useOrig.normalFill = NativePanePalette.text.withAlphaComponent(0.08)
        useOrig.hoverFill = palette.hover
        useOrig.titleFont = smallFont
        useOrig.titleColor = palette.foreground
        useOrig.titleText = L10n.tr("Use the Other Draft")
        useOrig.onTap = { [weak self] in self?.model.composer.useOriginalDraft() }
        let uw = useOrig.fittingWidth()
        useOrig.frame = NSRect(x: 0, y: y, width: uw, height: 26)
        container.addSubview(useOrig)

        let keepLocal = NativeCustomButton(frame: .zero)
        keepLocal.shapeStyle = .rounded(MacRadius.medium)
        keepLocal.hoverFill = palette.hover
        keepLocal.titleFont = smallFont
        keepLocal.titleColor = palette.muted
        keepLocal.titleText = L10n.tr("Keep Current Text")
        keepLocal.onTap = { [weak self] in _ = self?.model.composer.keepLocalDraft() }
        let kw = keepLocal.fittingWidth()
        keepLocal.frame = NSRect(x: uw + 8, y: y, width: kw, height: 26)
        container.addSubview(keepLocal)

        return y + 26
    }
}
