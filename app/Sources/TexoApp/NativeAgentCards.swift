import AppKit
import TexoCore
import CoreText

// MARK: - Shared Menu Action Holder

@MainActor
final class NativeMenuActionTarget: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func invoke(_ sender: Any?) { handler() }
}

@MainActor
final class NativeActionHoldingMenu: NSMenu {
    var targets: [NativeMenuActionTarget] = []

    @discardableResult
    func addActionItem(
        title: String,
        subtitle: String? = nil,
        checked: Bool = false,
        enabled: Bool = true,
        toolTip: String? = nil,
        identifier: String? = nil,
        image: NSImage? = nil,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        action: @escaping () -> Void
    ) -> NSMenuItem {
        let target = NativeMenuActionTarget(action)
        targets.append(target)
        let item = NSMenuItem(title: title, action: #selector(NativeMenuActionTarget.invoke(_:)), keyEquivalent: keyEquivalent)
        item.target = target
        item.keyEquivalentModifierMask = modifiers
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        if let subtitle, !subtitle.isEmpty { item.subtitle = subtitle }
        if let toolTip { item.toolTip = toolTip }
        if let image { item.image = image }
        if let identifier { item.identifier = NSUserInterfaceItemIdentifier(identifier) }
        addItem(item)
        return item
    }

    @discardableResult
    func addDisabledLabel(_ title: String, toolTip: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        if let toolTip { item.toolTip = toolTip }
        addItem(item)
        return item
    }
}

// MARK: - Flipped Document Views for Scrollable Regions

@MainActor
final class FlippedApprovalTextView: NSTextView {
    private var lastApplied: (text: String, typeface: AgentTypeface, size: CGFloat, mono: Bool, colorKey: UInt32, width: CGFloat, vPad: CGFloat)?
    private(set) var fullHeight: CGFloat = 20

    convenience init() {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        manager.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        isRichText = false
        allowsUndo = false
        drawsBackground = false
        isHorizontallyResizable = false
        isVerticallyResizable = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticLinkDetectionEnabled = false
    }

    @discardableResult
    func configure(text: String, typeface: AgentTypeface, size: CGFloat, mono: Bool, color: NSColor, width: CGFloat, verticalPad: CGFloat) -> CGFloat {
        let clampedW = max(1, width)
        let cKey = NativePanePalette.rgbaKey(color)
        if let last = lastApplied,
           last.text == text, last.typeface == typeface, last.size == size,
           last.mono == mono, last.colorKey == cKey, abs(last.width - clampedW) < 0.25, last.vPad == verticalPad {
            return fullHeight
        }
        textContainerInset = NSSize(width: 0, height: verticalPad)
        let attr = NativePlainTextMeasure.buildAttributed(text, typeface: typeface, size: size, mono: mono, color: color)
        textStorage?.setAttributedString(attr)
        if let container = textContainer, let manager = layoutManager {
            let target = NSSize(width: clampedW, height: CGFloat.greatestFiniteMagnitude)
            if container.size != target { container.size = target }
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            let font = mono ? typeface.monoBlock(size: size) : typeface.nsFont(size: size)
            let minLine = ceil(manager.defaultLineHeight(for: font))
            fullHeight = max(minLine, ceil(used.height)) + verticalPad * 2
        }
        lastApplied = (text, typeface, size, mono, cKey, clampedW, verticalPad)
        frame = NSRect(x: 0, y: 0, width: clampedW, height: fullHeight)
        return fullHeight
    }
}

// MARK: - 1. NativeApprovalCardView (Command, Workspace Trust, Exit Plan Mode)

@MainActor
final class NativeApprovalCardView: NativeSurfaceView {
    private var currentApproval: AgentStreamApproval?
    private var agentLabel: String = "Agent"
    private var style: AgentPaneStyle = .current
    private var supportsSessionApproval = false
    private var connected = true
    private var remote: String?
    private var cwd: String?
    private var confirmingWorkspaceTrust = false
    private var decideHandler: (String) -> Void = { _ in }
    var onIntrinsicHeightChanged: (() -> Void)?
    private(set) var measuredHeight: CGFloat = 56

    // Command subviews
    private let detailsButton = NSButton()
    private var showsRawDetails = false
    private let toolIconView = NSImageView()
    private let metaLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 1, breakMode: .byTruncatingMiddle)
    private let commandScroll = NSScrollView()
    private let commandTextView = FlippedApprovalTextView()
    private var reasonTextView: NativeSelectableTextView?

    // Plan subviews
    private let planIconView = NSImageView()
    private let planTitleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption, weight: .medium), color: NativePanePalette.text, lines: 1)
    private let planScroll = NSScrollView()
    private let planMarkdown = NativeMarkdownContainerView(frame: .zero)
    private let planDetailsState = AgentMarkdownDetailsState()

    // Shared command/plan actions
    private let denyButton = NativeCustomButton(frame: .zero)
    private let primaryGroup = NativeSurfaceView(frame: .zero)
    private let allowOnceButton = NativeCustomButton(frame: .zero)
    private let splitDivider = NativeSurfaceView(frame: .zero)
    private let sessionButton = NativeCustomButton(frame: .zero)

    // Workspace trust subviews
    private var trustContainer: NativeWorkspaceTrustContentView?

    private static var cachedEightRowHeights: [String: CGFloat] = [:]

    static func eightRowCapHeight(for style: AgentPaneStyle) -> CGFloat {
        let key: String = switch style.typeface {
        case .system: "system"
        case .named(let name): "named:\(name)"
        }
        if let hit = cachedEightRowHeights[key] { return hit }
        let sample = (1...8).map { "Line \($0) 汉字" }.joined(separator: "\n")
        let attr = NativePlainTextMeasure.buildAttributed(sample, typeface: style.typeface, size: 12.5, mono: true, color: .white)
        let framesetter = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter, CFRange(location: 0, length: attr.length), nil,
            CGSize(width: 300, height: CGFloat.greatestFiniteMagnitude), nil
        )
        let height = ceil(suggested.height) + 4
        cachedEightRowHeights[key] = height
        return height
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cornerRadius = MacRadius.large
        borderWidth = 1
        identifier = NSUserInterfaceItemIdentifier("agent-approval-card")
        setAccessibilityIdentifier("agent-approval-card")

        detailsButton.bezelStyle = .inline
        detailsButton.target = self
        detailsButton.action = #selector(toggleToolDetails)
        detailsButton.identifier = NSUserInterfaceItemIdentifier("agent-approval-details")

        commandScroll.drawsBackground = false
        commandScroll.borderType = .noBorder
        commandScroll.hasVerticalScroller = true
        commandScroll.hasHorizontalScroller = false
        commandScroll.autohidesScrollers = true
        commandScroll.verticalScrollElasticity = .automatic
        commandScroll.documentView = commandTextView
        commandScroll.identifier = NSUserInterfaceItemIdentifier("agent-approval-text")
        commandScroll.setAccessibilityIdentifier("agent-approval-text")

        planScroll.drawsBackground = false
        planScroll.borderType = .noBorder
        planScroll.hasVerticalScroller = true
        planScroll.hasHorizontalScroller = false
        planScroll.autohidesScrollers = true
        planScroll.documentView = planMarkdown
        planMarkdown.onIntrinsicHeightChanged = { [weak self] in
            guard let self else { return }
            let h = self.layoutContents(width: max(1, self.bounds.width))
            if abs(h - self.measuredHeight) > 0.5 {
                self.measuredHeight = h
                self.onIntrinsicHeightChanged?()
            }
        }

        denyButton.horizontalPadding = 6
        denyButton.onTap = { [weak self] in self?.decideHandler("deny") }

        primaryGroup.cornerRadius = MacRadius.medium
        allowOnceButton.horizontalPadding = 12
        allowOnceButton.identifier = NSUserInterfaceItemIdentifier("agent-approval-allow")
        allowOnceButton.setAccessibilityIdentifier("agent-approval-allow")
        allowOnceButton.onTap = { [weak self] in self?.decideHandler("allow_once") }
        primaryGroup.addSubview(allowOnceButton)
        primaryGroup.addSubview(splitDivider)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func approvalTitle(_ name: String) -> String {
        switch name {
        case "shell", "Bash": "Run Command"
        case "edit_file", "write_file", "apply_refactor", "apply_patch", "Edit", "Write", "MultiEdit", "NotebookEdit": L10n.tr("Edit File")
        case "Read": "Read File"
        case "web_fetch", "web_search", "WebFetch", "WebSearch": "Access Network"
        case "Task", "Agent", "subagent": "Start Subsession"
        default: L10n.tr("Using %@", ToolDisplayName.title(name))
        }
    }

    @discardableResult
    func configure(
        approval: AgentStreamApproval,
        agentLabel: String,
        style: AgentPaneStyle,
        supportsSessionApproval: Bool,
        connected: Bool,
        remote: String?,
        cwd: String?,
        confirmingWorkspaceTrust: Bool = false,
        openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
        source: String? = nil,
        width: CGFloat,
        decide: @escaping (String) -> Void
    ) -> CGFloat {
        if currentApproval?.id != approval.id { showsRawDetails = false }
        self.currentApproval = approval
        self.source = source
        self.agentLabel = agentLabel
        self.style = style
        self.supportsSessionApproval = supportsSessionApproval
        self.connected = connected
        self.remote = remote
        self.cwd = cwd
        self.confirmingWorkspaceTrust = confirmingWorkspaceTrust
        self.decideHandler = decide
        self.openURLHandler = openURL

        fillColor = NativePanePalette.surface
        borderColor = NativePanePalette.stateWaiting.withAlphaComponent(0.45)
        borderWidth = 1
        cornerRadius = MacRadius.large

        let h = layoutContents(width: max(120, width))
        let heightChanged = abs(h - measuredHeight) > 0.5
        measuredHeight = h
        if heightChanged {
            invalidateIntrinsicContentSize()
        }
        return h
    }

    private var openURLHandler: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private var source: String?

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: measuredHeight)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if bounds.width > 1 {
            let h = layoutContents(width: bounds.width)
            if abs(h - measuredHeight) > 0.5 {
                measuredHeight = h
                invalidateIntrinsicContentSize()
                onIntrinsicHeightChanged?()
            }
        }
    }

    @objc private func toggleToolDetails() {
        showsRawDetails.toggle()
        needsLayout = true
        layoutSubtreeIfNeeded()
    }


    func approveFromReturn() -> Bool {
        guard superview != nil, connected, let approval = currentApproval, approval.name != "workspace_trust",
              allowOnceButton.isEnabled else { return false }
        decideHandler("allow_once")
        return true
    }

    private func configureActionsBar(approval: AgentStreamApproval, palette: NativePanePalette.Resolved) -> NSSize {
        let isPlan = approval.name == "exit_plan_mode"
        denyButton.titleText = isPlan ? "Request Changes" : L10n.tr("Decline")
        denyButton.titleFont = style.typeface.nsFont(size: 12)
        denyButton.titleColor = palette.foreground
        denyButton.shapeStyle = .rounded(MacRadius.medium)
        denyButton.borderStroke = NSColor(AppTheme.hairline)
        denyButton.borderWidth = 1
        denyButton.horizontalPadding = 12
        denyButton.isEnabled = connected
        let denyW = ceil(denyButton.fittingWidth())

        allowOnceButton.titleText = isPlan ? "Approve Plan ↩" : L10n.tr("Approve ↩")
        allowOnceButton.titleFont = style.typeface.nsFont(size: 12, weight: .semibold)
        allowOnceButton.titleColor = NSColor(AppTheme.onControlPrimary)
        allowOnceButton.horizontalPadding = 14
        allowOnceButton.isEnabled = connected
        let allowW = ceil(allowOnceButton.fittingWidth())
        allowOnceButton.frame = NSRect(x: 0, y: 0, width: allowW, height: 28)
        splitDivider.isHidden = true

        let wantsSession = !isPlan && supportsSessionApproval && (approval.allowedDecisions?.contains("allow_session") != false)
        var sessionW: CGFloat = 0
        if wantsSession {
            sessionButton.titleText = approval.name == "Computer Use" ? L10n.tr("Approve This App for This Session") : L10n.tr("Approve All for This Session")
            sessionButton.titleFont = style.typeface.nsFont(size: 12)
            sessionButton.titleColor = NSColor(AppTheme.accentInk)
            sessionButton.shapeStyle = .rounded(MacRadius.medium)
            sessionButton.hoverFill = palette.hover
            sessionButton.horizontalPadding = 10
            sessionButton.isEnabled = connected
            sessionButton.setAccessibilityIdentifier("agent-approval-session")
            sessionButton.onTap = { [weak self] in
                guard let self, self.connected else { return }
                self.decideHandler("allow_session")
            }
            sessionW = ceil(sessionButton.fittingWidth())
        }
        primaryGroup.fillColor = connected ? palette.primary : palette.primary.withAlphaComponent(0.4)
        primaryGroup.cornerRadius = MacRadius.medium
        return NSSize(width: denyW + 8 + (sessionW > 0 ? sessionW + 8 : 0) + allowW, height: 28)
    }

    private func placeActionsBar(at origin: NSPoint, actionsSize: NSSize) {
        let denyW = ceil(denyButton.fittingWidth())
        let allowW = allowOnceButton.frame.width
        denyButton.frame = NSRect(x: origin.x, y: origin.y, width: denyW, height: 28)
        var x = origin.x + denyW + 8
        if !sessionButton.titleText.isEmpty, actionsSize.width > denyW + 8 + allowW + 1 {
            let sessionW = ceil(sessionButton.fittingWidth())
            sessionButton.frame = NSRect(x: x, y: origin.y, width: sessionW, height: 28)
            if sessionButton.superview !== self { addSubview(sessionButton) }
            x += sessionW + 8
        } else {
            sessionButton.removeFromSuperview()
        }
        primaryGroup.frame = NSRect(x: x, y: origin.y, width: allowW, height: 28)
        if denyButton.superview !== self { addSubview(denyButton) }
        if primaryGroup.superview !== self { addSubview(primaryGroup) }
    }

    private func layoutContents(width: CGFloat) -> CGFloat {
        guard let approval = currentApproval else { return 56 }
        let palette = NativePanePalette.resolve(style)
        let innerW = max(80, width - 24)

        let input = approval.rawInput?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDetails = approval.name != "workspace_trust" && approval.name != "exit_plan_mode"
            && input?.isEmpty == false && input != "{}"
        if !hasDetails { detailsButton.removeFromSuperview() }
        if approval.name == "workspace_trust" {
            toolIconView.removeFromSuperview()
            metaLabel.removeFromSuperview()
            commandScroll.removeFromSuperview()
            reasonTextView?.removeFromSuperview()
            planIconView.removeFromSuperview()
            planTitleLabel.removeFromSuperview()
            planScroll.removeFromSuperview()
            denyButton.removeFromSuperview()
            primaryGroup.removeFromSuperview()

            let trust = trustContainer ?? NativeWorkspaceTrustContentView(frame: .zero)
            trustContainer = trust
            if trust.superview !== self { addSubview(trust) }
            let th = trust.configure(
                path: approval.workspacePath ?? approval.summary,
                agentLabel: agentLabel,
                connected: connected,
                processOnly: approval.trustScope == "process" || approval.requiresTerminal == true,
                confirming: confirmingWorkspaceTrust,
                style: style,
                width: innerW,
                decide: decideHandler
            )
            trust.frame = NSRect(x: 12, y: 12, width: innerW, height: th)
            return ceil(th + 24)
        }

        trustContainer?.removeFromSuperview()

        if approval.name == "exit_plan_mode" {
            toolIconView.removeFromSuperview()
            metaLabel.removeFromSuperview()
            commandScroll.removeFromSuperview()
            reasonTextView?.removeFromSuperview()

            if planIconView.superview !== self { addSubview(planIconView) }
            if planTitleLabel.superview !== self { addSubview(planTitleLabel) }
            if planScroll.superview !== self { addSubview(planScroll) }

            planIconView.image = NativePanePalette.symbol("list.bullet.clipboard", size: MacType.secondary)
            planIconView.contentTintColor = NativePanePalette.stateWaiting
            planIconView.setAccessibilityLabel(L10n.tr("Approval Required"))
            planTitleLabel.font = style.typeface.nsFont(size: 11, weight: .medium)
            planTitleLabel.textColor = palette.foreground
            planTitleLabel.stringValue = L10n.tr("Plan from %@", agentLabel)
            planTitleLabel.sizeToFit()

            let headerH = max(16, ceil(planTitleLabel.frame.height))
            planIconView.frame = NSRect(x: 12, y: 12 + floor((headerH - 13) * 0.5), width: 14, height: 13)
            planTitleLabel.frame = NSRect(x: 32, y: 12, width: max(1, innerW - 20), height: headerH)

            let pStyle = AgentProseStyle(
                bodySize: 13,
                lineSpacing: max(style.lineSpacing - 2, 2),
                blockSpacing: 8,
                itemSpacing: 3,
                foreground: style.foreground,
                strongWeight: style.strongWeight,
                typeface: style.typeface,
                componentSpacing: AgentContentSpacing.component,
                strongForeground: style.strongForeground
            )
            let mdCfg = NativeMarkdownConfiguration(
                proseStyle: pStyle,
                isDark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua,
                visualizationRemote: remote,
                imageDirectory: cwd,
                detailsPrefix: "approval-plan"
            )
            let mdH = planMarkdown.configure(
                text: approval.summary,
                config: mdCfg,
                detailsState: planDetailsState,
                openURL: openURLHandler,
                width: innerW
            )
            planMarkdown.frame = NSRect(x: 0, y: 0, width: innerW, height: mdH + 6)
            let scrollH = min(260, mdH + 6)
            let scrollY = 12 + headerH + 8
            planScroll.frame = NSRect(x: 12, y: scrollY, width: innerW, height: scrollH)

            let actionsSz = configureActionsBar(approval: approval, palette: palette)
            let actionsY = scrollY + scrollH + 8
            placeActionsBar(at: NSPoint(x: width - 12 - actionsSz.width, y: actionsY), actionsSize: actionsSz)
            return ceil(actionsY + actionsSz.height + 12)
        }

        // Standard command / tool approval
        planIconView.removeFromSuperview()
        planTitleLabel.removeFromSuperview()
        planScroll.removeFromSuperview()

        if toolIconView.superview !== self { addSubview(toolIconView) }
        if metaLabel.superview !== self { addSubview(metaLabel) }
        if commandScroll.superview !== self { addSubview(commandScroll) }

        let (summary, reason) = AgentPresentation.splitApproval(approval.name.hasPrefix("mcp__") ? ToolDisplayName.summary(approval.summary, name: approval.name) : approval.summary)
        let command = showsRawDetails && hasDetails
            ? [approval.name, approval.rawInput ?? approval.summary].joined(separator: "\n")
            : summary
        let actionsSz = configureActionsBar(approval: approval, palette: palette)

        let padX: CGFloat = 14
        let padY: CGFloat = 12
        let gap: CGFloat = 10
        let contentW = max(40, width - padX * 2)
        toolIconView.image = NativePanePalette.symbol("exclamationmark.circle", size: MacType.list, weight: .medium)
        toolIconView.contentTintColor = NativePanePalette.stateWaiting
        toolIconView.setAccessibilityLabel(L10n.tr("Approval Required"))
        metaLabel.font = style.typeface.nsFont(size: 12, weight: .semibold)
        metaLabel.textColor = NativePanePalette.stateWaiting
        metaLabel.stringValue = L10n.tr("Waiting for your approval · ") + (source ?? Self.approvalTitle(approval.name))
        metaLabel.toolTip = (cwd?.isEmpty == false) ? cwd : nil
        metaLabel.sizeToFit()
        let headerH = max(16, ceil(metaLabel.frame.height))
        toolIconView.frame = NSRect(x: padX, y: padY + floor((headerH - 14) * 0.5), width: 14, height: 14)
        metaLabel.frame = NSRect(x: padX + 14 + 8, y: padY, width: max(1, contentW - 22), height: headerH)

        let eightCap = Self.eightRowCapHeight(for: style)
        let commandY = padY + headerH + gap
        let fullCmdH = commandTextView.configure(
            text: command, typeface: style.typeface, size: 12.5, mono: true,
            color: palette.foreground, width: contentW, verticalPad: 2
        )
        commandScroll.frame = NSRect(x: padX, y: commandY, width: contentW, height: min(fullCmdH, eightCap))
        // Force immediate clipView geometry so first layoutSubtreeIfNeeded() sees exact bounds!
        commandScroll.tile()
        if commandTextView.frame.width != commandScroll.contentSize.width {
            _ = commandTextView.configure(
                text: command, typeface: style.typeface, size: 12.5, mono: true,
                color: palette.foreground, width: max(1, commandScroll.contentSize.width), verticalPad: 2
            )
            let adjusted = min(commandTextView.fullHeight, eightCap)
            if abs(adjusted - commandScroll.frame.height) > 0.5 {
                commandScroll.frame.size.height = adjusted
                commandScroll.tile()
            }
        }

        var footerY = commandScroll.frame.maxY + gap
        let sideW = contentW - actionsSz.width - 12
        if let reason, !reason.isEmpty {
            let rv = reasonTextView ?? NativeSelectableTextView()
            reasonTextView = rv
            if rv.superview !== self { addSubview(rv) }
            if sideW >= 160 {
                let rsz = rv.configure(text: reason, typeface: style.typeface, size: 11, color: palette.muted, width: sideW)
                let rowH = max(actionsSz.height, ceil(rsz.height))
                rv.frame = NSRect(x: padX, y: footerY + floor((rowH - ceil(rsz.height)) * 0.5), width: sideW, height: ceil(rsz.height))
                placeActionsBar(at: NSPoint(x: width - padX - actionsSz.width, y: footerY + floor((rowH - actionsSz.height) * 0.5)),
                                actionsSize: actionsSz)
                footerY += rowH
            } else {
                let rsz = rv.configure(text: reason, typeface: style.typeface, size: 11, color: palette.muted, width: contentW)
                rv.frame = NSRect(x: padX, y: footerY, width: contentW, height: ceil(rsz.height))
                footerY += ceil(rsz.height) + 8
                placeActionsBar(at: NSPoint(x: width - padX - actionsSz.width, y: footerY), actionsSize: actionsSz)
                footerY += actionsSz.height
            }
        } else {
            reasonTextView?.removeFromSuperview()
            placeActionsBar(at: NSPoint(x: width - padX - actionsSz.width, y: footerY), actionsSize: actionsSz)
            footerY += actionsSz.height
        }

        if hasDetails {
            if detailsButton.superview !== self { addSubview(detailsButton) }
            detailsButton.title = L10n.tr(showsRawDetails ? "Collapse Tool Details" : "View Tool Details")
            detailsButton.sizeToFit()
            detailsButton.frame.origin = NSPoint(x: padX, y: footerY + 4)
            return ceil(detailsButton.frame.maxY + padY)
        }
        return ceil(footerY + padY)
    }
}

@MainActor
private final class NativeWorkspaceTrustContentView: NSView {
    private let icon = NSImageView()
    private let titleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.body, weight: .medium), color: NativePanePalette.text, lines: 1)
    private let pathScroll = NSScrollView()
    private let pathTextView = FlippedApprovalTextView()
    private let noteLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 0, breakMode: .byWordWrapping)
    private let cancelButton = NativeCustomButton(frame: .zero)
    private let approveButton = NativeCustomButton(frame: .zero)

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("workspace-trust-card")
        setAccessibilityIdentifier("workspace-trust-card")

        addSubview(icon)
        addSubview(titleLabel)

        pathScroll.drawsBackground = false
        pathScroll.borderType = .noBorder
        pathScroll.hasVerticalScroller = true
        pathScroll.hasHorizontalScroller = false
        pathScroll.autohidesScrollers = true
        pathScroll.documentView = pathTextView
        pathScroll.identifier = NSUserInterfaceItemIdentifier("workspace-trust-path")
        pathScroll.setAccessibilityIdentifier("workspace-trust-path")
        addSubview(pathScroll)

        addSubview(noteLabel)

        cancelButton.horizontalPadding = 8
        cancelButton.identifier = NSUserInterfaceItemIdentifier("workspace-trust-cancel")
        cancelButton.setAccessibilityIdentifier("workspace-trust-cancel")
        addSubview(cancelButton)

        approveButton.horizontalPadding = 12
        approveButton.shapeStyle = .rounded(MacRadius.medium)
        approveButton.identifier = NSUserInterfaceItemIdentifier("workspace-trust-approve")
        approveButton.setAccessibilityIdentifier("workspace-trust-approve")
        addSubview(approveButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(
        path: String,
        agentLabel: String = "Claude",
        connected: Bool,
        processOnly: Bool,
        confirming: Bool,
        style: AgentPaneStyle,
        width: CGFloat,
        decide: @escaping (String) -> Void
    ) -> CGFloat {
        let palette = NativePanePalette.resolve(style)
        let titleFont = style.typeface.nsFont(size: style.bodySize, weight: .medium)
        icon.image = NativePanePalette.symbol("folder.badge.questionmark", size: style.bodySize, weight: .medium)
        icon.contentTintColor = NativePanePalette.stateWaiting
        icon.setAccessibilityLabel(L10n.tr("Approval Required"))
        titleLabel.font = titleFont
        titleLabel.textColor = palette.foreground
        titleLabel.stringValue = L10n.tr("Trust This Folder?")
        titleLabel.sizeToFit()
        let headerH = max(18, ceil(titleLabel.frame.height))
        icon.frame = NSRect(x: 0, y: floor((headerH - 16) * 0.5), width: 18, height: 16)
        titleLabel.frame = NSRect(x: 24, y: 0, width: max(1, width - 24), height: headerH)

        var y = headerH + 12
        let mono12 = NSFont.monospacedSystemFont(ofSize: MacType.secondary, weight: .regular)
        let fiveRowCap = ceil((mono12.ascender - mono12.descender + mono12.leading) * 5) + 2
        let fullPathH = pathTextView.configure(
            text: path,
            typeface: .system,
            size: 12,
            mono: true,
            color: palette.foreground,
            width: width,
            verticalPad: 0
        )
        let pathScrollH = min(fullPathH, fiveRowCap)
        pathScroll.frame = NSRect(x: 0, y: y, width: width, height: pathScrollH)
        pathScroll.tile()
        y += pathScrollH + 12

        let captionFont = style.typeface.nsFont(size: 11)
        noteLabel.font = captionFont
        noteLabel.textColor = palette.muted
        noteLabel.stringValue = processOnly
            ? L10n.tr("If you confirm, %@ will load project settings, hooks, and MCP configuration from this directory for this conversation using existing permissions. Trust applies only to the current %@ process.", agentLabel, agentLabel)
            : L10n.tr("%@ will load project settings, hooks, and MCP configuration from this directory and use its existing permissions to read and write files and run commands. Only trust projects from sources you know.", agentLabel)
        let noteH = ceil(noteLabel.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height)
        noteLabel.frame = NSRect(x: 0, y: y, width: width, height: noteH)
        y += noteH + 12

        let btnFont = style.typeface.nsFont(size: 11, weight: .medium)
        let stableApproveTitle = L10n.tr("Trust This Folder and Continue")
        let stableApproveW = ceil((stableApproveTitle as NSString).size(withAttributes: [.font: btnFont]).width) + 24
        approveButton.titleFont = btnFont
        approveButton.titleText = confirming ? L10n.tr("Confirming…") : stableApproveTitle
        approveButton.titleColor = NSColor(AppTheme.onControlPrimary)
        approveButton.normalFill = connected ? palette.primary : palette.primary.withAlphaComponent(0.4)
        approveButton.isEnabled = connected && !confirming
        approveButton.onTap = { decide("allow_once") }
        approveButton.frame = NSRect(x: width - stableApproveW, y: y, width: stableApproveW, height: 30)

        cancelButton.titleFont = btnFont
        cancelButton.titleText = L10n.tr("Cancel Launch")
        cancelButton.titleColor = connected ? palette.muted : palette.muted.withAlphaComponent(0.4)
        cancelButton.isEnabled = connected
        cancelButton.onTap = { decide("deny") }
        let cancelW = cancelButton.fittingWidth()
        cancelButton.frame = NSRect(x: approveButton.frame.minX - 10 - cancelW, y: y, width: cancelW, height: 30)

        return y + 30
    }
}

// MARK: - 2. NativeAgentToolBannerView (CLI Status / Install / Upgrade Tray)

@MainActor
final class NativeAgentToolBannerView: NSView {
    private let tray = NativeSurfaceView(frame: .zero)
    private let spinner = NSProgressIndicator()
    private let iconView = NSImageView()
    private let titleField = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.text, lines: 1, breakMode: .byTruncatingTail)
    private let detailField = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.mutedText, lines: 1, breakMode: .byTruncatingMiddle)
    private let actionButton = NativeCustomButton(frame: .zero)
    private let closeButton = NativeCustomButton(frame: .zero)
    private var tailTextView: NativeSelectableTextView?

    private var toolID: String = ""
    private var style: AgentPaneStyle = .current
    private var afterInstall = "Reopen this session to use it"
    private var attached = false
    private var checksOnAppear = true
    private var tools: AgentTools?
    private var didCheckOnAppear = false
    var onHeightChanged: (() -> Void)?
    private(set) var measuredHeight: CGFloat = 0

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        tray.borderWidth = 1
        addSubview(tray)

        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isDisplayedWhenStopped = false
        tray.addSubview(spinner)
        tray.addSubview(iconView)
        tray.addSubview(titleField)
        tray.addSubview(detailField)

        actionButton.shapeStyle = .capsule
        actionButton.horizontalPadding = 10
        actionButton.normalFill = NativePanePalette.text.withAlphaComponent(0.08)
        actionButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.14)
        tray.addSubview(actionButton)

        closeButton.shapeStyle = .circle
        closeButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.08)
        tray.addSubview(closeButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, checksOnAppear, !didCheckOnAppear {
            didCheckOnAppear = true
            tools?.start()
        }
    }

    @discardableResult
    func configure(
        toolID: String,
        style: AgentPaneStyle = .current,
        afterInstall: String = "Reopen this session to use it",
        attached: Bool = false,
        checksOnAppear: Bool = true,
        tools: AgentTools,
        width: CGFloat
    ) -> CGFloat {
        let toolsChanged = self.tools !== tools
        if self.toolID != toolID || toolsChanged {
            didCheckOnAppear = false
        }
        self.toolID = toolID
        self.style = style
        self.afterInstall = afterInstall
        self.attached = attached
        self.checksOnAppear = checksOnAppear
        self.tools = tools

        if toolsChanged {
            self.tools?.removeDirectObserver(self)
            tools.observeDirectly(self) { [weak self] in
                guard let self else { return }
                let prev = self.measuredHeight
                let next = self.rebuild(width: max(1, self.bounds.width > 1 ? self.bounds.width : width))
                if abs(next - prev) > 0.5 {
                    self.onHeightChanged?()
                }
            }
        }
        if window != nil, checksOnAppear, !didCheckOnAppear {
            didCheckOnAppear = true
            tools.start()
        }
        return rebuild(width: width)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: measuredHeight)
    }

    override func layout() {
        super.layout()
        if bounds.width > 1 {
            let prev = measuredHeight
            let next = rebuild(width: bounds.width)
            if abs(next - prev) > 0.5 {
                onHeightChanged?()
            }
        }
    }

    private struct BannerSpec {
        var spinning = false
        var iconName: String? = nil
        var iconColor = NSColor(AppTheme.text)
        var title: String
        var detail: String = ""
        var helpText: String? = nil
        var actionTitle: String? = nil
        var actionHelp: String? = nil
        var actionHandler: (() -> Void)? = nil
        var closeHelp: String? = nil
        var closeHandler: (() -> Void)? = nil
        var failedTail: [String] = []
    }

    private func computeSpec() -> BannerSpec? {
        guard let tools, !toolID.isEmpty else { return nil }
        let palette = NativePanePalette.resolve(style)
        let prefix = tools.remote.map { "\($0) · " } ?? ""
        let fallbackName: String = switch toolID {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "opencode": "OpenCode"
        default: toolID
        }
        let name = tools.statuses[toolID]?.name ?? fallbackName

        if let job = tools.jobs[toolID] {
            let tid = toolID
            switch job.phase {
            case .running:
                return BannerSpec(
                    spinning: true,
                    title: prefix + (job.kind == .install ? L10n.tr("Installing %@…", name) : L10n.tr("Updating %@…", name)),
                    detail: job.latest
                )
            case .succeeded:
                return BannerSpec(
                    iconName: "checkmark.circle",
                    iconColor: NSColor(AppTheme.statePassed),
                    title: prefix + job.latest.trimmingCharacters(in: CharacterSet(charactersIn: "✓ ")),
                    detail: job.kind == .install ? afterInstall : "Running sessions must be reopened to use the new version",
                    closeHelp: "Collapse",
                    closeHandler: { [weak tools] in tools?.clearJob(tid) }
                )
            case .failed:
                return BannerSpec(
                    iconName: "xmark.circle",
                    iconColor: NativePanePalette.stateFailed,
                    title: prefix + (job.kind == .install ? L10n.tr("Could not install %@", name) : L10n.tr("Could not update %@", name)),
                    actionTitle: "Retry",
                    actionHandler: { [weak tools] in tools?.run(job.kind, tid) },
                    closeHelp: "Collapse",
                    closeHandler: { [weak tools] in tools?.clearJob(tid) },
                    failedTail: job.tail
                )
            }
        } else if tools.remote != nil, let failure = tools.checkFailure {
            return BannerSpec(
                iconName: "exclamationmark.circle",
                iconColor: NativePanePalette.stateWaiting,
                title: L10n.tr("No agent found on %@", tools.location),
                detail: failure,
                helpText: failure,
                actionTitle: "Check Again",
                actionHandler: { [weak tools] in tools?.refresh() }
            )
        } else if tools.remote != nil, tools.statuses[toolID] == nil {
            return BannerSpec(
                spinning: true,
                title: L10n.tr("Checking agents on %@…", tools.location)
            )
        } else if let status = tools.statuses[toolID], let notice = tools.notice(for: toolID) {
            let tid = toolID
            switch notice {
            case .missing:
                return BannerSpec(
                    iconName: "exclamationmark.circle",
                    iconColor: NativePanePalette.stateWaiting,
                    title: L10n.tr("%@ does not have %@ installed", tools.location, status.name),
                    actionTitle: L10n.tr("Install %@", status.name),
                    actionHelp: L10n.tr("Run on %@: %@", tools.location, status.installCommand),
                    actionHandler: { [weak tools] in tools?.run(.install, tid) }
                )
            case let .update(from, to):
                return BannerSpec(
                    iconName: "arrow.up.circle",
                    iconColor: palette.primary,
                    title: L10n.tr("%@%@ %@ available", prefix, status.name, to),
                    detail: L10n.tr("Current version: %@", from),
                    actionTitle: "Upgrade",
                    actionHelp: L10n.tr("Run on %@: %@", tools.location, status.upgradeCommand ?? ""),
                    actionHandler: { [weak tools] in tools?.run(.upgrade, tid) },
                    closeHelp: "Don't Show Again for This Version",
                    closeHandler: { [weak tools] in tools?.dismiss(tid) }
                )
            }
        }
        return nil
    }

    private func rebuild(width: CGFloat) -> CGFloat {
        guard let spec = computeSpec() else {
            spinner.stopAnimation(nil)
            tray.isHidden = true
            let heightChanged = abs(measuredHeight) > 0.5
            measuredHeight = 0
            if heightChanged {
                invalidateIntrinsicContentSize()
            }
            return 0
        }
        tray.isHidden = false
        let palette = NativePanePalette.resolve(style)
        let colW = min(style.columnWidth, max(80, width))
        let colX = max(0, floor((width - colW) * 0.5))
        let hInset = attached ? AgentToolBanner.attachedInset : 0
        let trayW = max(60, colW - hInset * 2)

        tray.cornerRadius = attached ? 12 : style.radius
        tray.openBottom = attached
        tray.fillColor = palette.card
        tray.borderColor = palette.ring
        tray.toolTip = spec.helpText

        let rowH: CGFloat = 24
        if spec.spinning {
            iconView.isHidden = true
            spinner.isHidden = false
            spinner.frame = NSRect(x: 12, y: 5 + 5, width: 14, height: 14)
            if window != nil { spinner.startAnimation(nil) }
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            iconView.isHidden = false
            if let sym = spec.iconName {
                iconView.image = NativePanePalette.symbol(sym, size: MacType.secondary, color: spec.iconColor)
            }
            iconView.frame = NSRect(x: 12, y: 5 + 5, width: 14, height: 14)
        }

        var trailingX = trayW - 8
        if let closeHandler = spec.closeHandler {
            closeButton.isHidden = false
            closeButton.iconImage = NativePanePalette.symbol("xmark", size: MacIcon.micro, weight: .semibold, color: NativePanePalette.faintText)
            closeButton.toolTip = spec.closeHelp
            closeButton.accessibilityCustomLabel = spec.closeHelp ?? "Close"
            closeButton.onTap = closeHandler
            trailingX -= 22
            closeButton.frame = NSRect(x: trailingX, y: 5 + 1, width: 22, height: 22)
        } else {
            closeButton.isHidden = true
        }

        if let actTitle = spec.actionTitle, let actHandler = spec.actionHandler {
            if !closeButton.isHidden { trailingX -= 4 }
            actionButton.isHidden = false
            actionButton.titleFont = style.typeface.nsFont(size: 11, weight: .medium)
            actionButton.titleColor = palette.foreground
            actionButton.titleText = actTitle
            actionButton.toolTip = spec.actionHelp
            actionButton.onTap = actHandler
            let aw = actionButton.fittingWidth()
            trailingX -= aw
            actionButton.frame = NSRect(x: trailingX, y: 5 + 1, width: aw, height: 22)
        } else {
            actionButton.isHidden = true
        }

        let smallFont = style.typeface.nsFont(size: style.smallSize)
        titleField.font = smallFont
        titleField.textColor = palette.foreground
        titleField.stringValue = spec.title
        titleField.sizeToFit()

        let textLeft: CGFloat = 34
        let textRight = max(textLeft + 24, trailingX - 8)
        let titleW = min(ceil(titleField.frame.width), textRight - textLeft)
        let titleH = ceil(titleField.frame.height)
        titleField.frame = NSRect(x: textLeft, y: 5 + floor((rowH - titleH) * 0.5), width: titleW, height: titleH)

        if !spec.detail.isEmpty, textLeft + titleW + 16 < textRight {
            detailField.isHidden = false
            detailField.font = smallFont
            detailField.textColor = palette.muted
            detailField.stringValue = spec.detail
            detailField.sizeToFit()
            let detX = textLeft + titleW + 8
            let detW = min(ceil(detailField.frame.width), textRight - detX)
            let detH = ceil(detailField.frame.height)
            detailField.frame = NSRect(x: detX, y: 5 + floor((rowH - detH) * 0.5), width: detW, height: detH)
        } else {
            detailField.isHidden = true
        }

        var y: CGFloat = 5 + rowH
        if !spec.failedTail.isEmpty {
            y += 6
            let tv = tailTextView ?? NativeSelectableTextView()
            tailTextView = tv
            if tv.superview !== tray { tray.addSubview(tv) }
            let tailText = spec.failedTail.suffix(6).joined(separator: "\n")
            let tailW = max(20, trayW - 34 - 10)
            let sz = tv.configure(text: tailText, typeface: style.typeface, size: 11, mono: true, color: palette.muted, width: tailW)
            tv.frame = NSRect(x: 34, y: y, width: tailW, height: ceil(sz.height))
            y += ceil(sz.height)
        } else {
            tailTextView?.removeFromSuperview()
        }

        let totalH = ceil(y + 5)
        tray.frame = NSRect(x: colX + hInset, y: 0, width: trayW, height: totalH)
        let heightChanged = abs(totalH - measuredHeight) > 0.5
        measuredHeight = totalH
        if heightChanged {
            invalidateIntrinsicContentSize()
        }
        return totalH
    }
}

// MARK: - 3. NativeUserInputCardView & Terminal Interaction Cards

private extension AgentPaneStyle {
    func matchesLayout(_ other: AgentPaneStyle) -> Bool {
        columnWidth == other.columnWidth
            && bodySize == other.bodySize
            && smallSize == other.smallSize
            && tinySize == other.tinySize
            && lineSpacing == other.lineSpacing
            && typeface == other.typeface
    }
}

@MainActor
final class NativeUserInputCardView: NSView, NSTextFieldDelegate {
    private var picked: [String: Set<String>] = [:]
    private var custom: [String: String] = [:]
    private var currentInput: AgentStreamUserInput?
    private var lastPresentationID: String?
    private var agentLabel: String = "Agent"
    private var style: AgentPaneStyle = .current
    private var navigating = false
    private var onSubmit: (AgentUserInputResponse) -> Void = { _ in }
    private var customFields: [String: NSTextField] = [:]
    private var terminalView: NativeTerminalInteractionContentView?
    private var lastBuiltConfig: (input: AgentStreamUserInput, presentationID: String, agentLabel: String, style: AgentPaneStyle, navigating: Bool, width: CGFloat)?
    var onIntrinsicHeightChanged: (() -> Void)?
    private(set) var measuredHeight: CGFloat = 80

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func prepareState(for input: AgentStreamUserInput) {
        picked = input.terminalQuestionnaire.map { [AgentTerminalQuestionnaire.questionID: $0.initialPicked] } ?? [:]
        custom = [:]
        if let terminal = input.terminalQuestionnaire, !terminal.initialText.isEmpty {
            custom[AgentTerminalQuestionnaire.questionID] = terminal.initialText
        }
    }

    private func toggleOption(_ label: String, in question: AgentStreamUserInput.Question) {
        var set = picked[question.id] ?? []
        if question.multiSelect {
            if set.contains(label) { set.remove(label) } else { set.insert(label) }
        } else {
            let selecting = !set.contains(label)
            set = selecting ? [label] : []
            if selecting {
                custom[question.id] = ""
                if let field = customFields[question.id] {
                    if field.currentEditor() != nil {
                        window?.makeFirstResponder(nil)
                    }
                    field.stringValue = ""
                }
            }
        }
        picked[question.id] = set
        guard bounds.width > 1 else { return }
        let prev = measuredHeight
        let next = rebuild(width: bounds.width)
        if abs(next - prev) > 0.5 { onIntrinsicHeightChanged?() }
    }

    private func answer(for question: AgentStreamUserInput.Question) -> String? {
        let allowsText = question.options.isEmpty || question.allowOther
        let typed = allowsText ? (custom[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let chosen = question.options.map(\.label).filter { picked[question.id]?.contains($0) ?? false }
        if question.multiSelect {
            let parts = chosen + (typed.isEmpty ? [] : [typed])
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
        if !typed.isEmpty { return typed }
        return chosen.isEmpty ? nil : chosen.joined(separator: ", ")
    }

    private func isComplete(_ input: AgentStreamUserInput) -> Bool {
        let questions = input.questionnaireQuestions
        guard !questions.isEmpty else { return false }
        return questions.allSatisfy { !$0.required || answer(for: $0) != nil }
            && questions.contains { answer(for: $0) != nil }
    }

    private func buildResponse(_ input: AgentStreamUserInput) -> AgentUserInputResponse? {
        guard isComplete(input) else { return nil }
        if let terminal = input.terminalQuestionnaire {
            return terminal.response(
                picked: picked[AgentTerminalQuestionnaire.questionID] ?? [],
                custom: custom[AgentTerminalQuestionnaire.questionID] ?? ""
            )
        }
        let dict = Dictionary(uniqueKeysWithValues: input.questionnaireQuestions.compactMap { q in
            answer(for: q).map { (q.id, $0) }
        })
        return .answers(dict)
    }

    @discardableResult
    func configure(
        input: AgentStreamUserInput,
        agentLabel: String,
        style: AgentPaneStyle,
        navigating: Bool,
        width: CGFloat,
        onSubmit: @escaping (AgentUserInputResponse) -> Void
    ) -> CGFloat {
        let clampedWidth = max(100, width)
        self.currentInput = input
        self.agentLabel = agentLabel
        self.style = style
        self.navigating = navigating
        self.onSubmit = onSubmit
        if lastPresentationID != input.presentationID {
            lastPresentationID = input.presentationID
            lastBuiltConfig = nil
            prepareState(for: input)
        }
        if let last = lastBuiltConfig,
           last.input == input,
           last.presentationID == input.presentationID,
           last.agentLabel == agentLabel,
           last.style.matchesLayout(style),
           last.navigating == navigating,
           abs(last.width - clampedWidth) <= 0.25 {
            return measuredHeight
        }
        return rebuild(width: clampedWidth)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let qid = field.identifier?.rawValue else { return }
        custom[qid] = field.stringValue
        if let question = currentInput?.questionnaireQuestions.first(where: { $0.id == qid }),
           !question.multiSelect,
           !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            picked[qid] = []
        }
        if bounds.width > 1 {
            let prev = measuredHeight
            let next = rebuild(width: bounds.width)
            if abs(next - prev) > 0.5 { onIntrinsicHeightChanged?() }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() {
            submitQuestionnaire()
            return true
        }
        return false
    }

    private func submitQuestionnaire() {
        guard let input = currentInput, !navigating, let resp = buildResponse(input) else { return }
        onSubmit(resp)
    }

    private func makePill(_ title: String, primary: Bool, enabled: Bool = true, action: @escaping () -> Void) -> NativeCustomButton {
        let palette = NativePanePalette.resolve(style)
        let btn = NativeCustomButton(frame: .zero)
        btn.shapeStyle = .capsule
        btn.titleText = title
        btn.titleFont = style.typeface.nsFont(size: 12, weight: .medium)
        btn.horizontalPadding = primary ? 14 : 10
        if primary {
            btn.titleColor = NSColor(AppTheme.onControlPrimary)
            btn.normalFill = enabled ? palette.primary : palette.primary.withAlphaComponent(0.4)
            btn.hoverFill = NSColor(AppTheme.controlPrimaryHover)
        } else {
            btn.titleColor = palette.muted
            btn.hoverFill = palette.hover
        }
        btn.isEnabled = enabled && !navigating
        btn.onTap = action
        return btn
    }

    private func rebuild(width: CGFloat) -> CGFloat {
        guard let input = currentInput else { return 0 }
        if let terminalCard = input.terminalCard {
            subviews.filter { $0 !== terminalView }.forEach { $0.removeFromSuperview() }
            let tv = terminalView ?? NativeTerminalInteractionContentView(frame: .zero)
            terminalView = tv
            tv.onHeightChanged = { [weak self] in
                guard let self, self.bounds.width > 1 else { return }
                let prev = self.measuredHeight
                let next = self.rebuild(width: self.bounds.width)
                if abs(next - prev) > 0.5 { self.onIntrinsicHeightChanged?() }
            }
            if tv.superview !== self { addSubview(tv) }
            let th = tv.configure(interaction: terminalCard, style: style, navigating: navigating, width: width) { [weak self] action in
                self?.onSubmit(.terminal(action))
            }
            tv.frame = NSRect(x: 0, y: 0, width: width, height: th)
            measuredHeight = th
            lastBuiltConfig = (input, input.presentationID, agentLabel, style, navigating, width)
            return th
        }

        terminalView?.removeFromSuperview()
        let preservedFields = Set(
            input.questionnaireQuestions
                .filter { $0.options.isEmpty || $0.allowOther }
                .map(\.id)
        )
        for (k, f) in customFields where !preservedFields.contains(k) {
            f.superview?.removeFromSuperview()
            customFields.removeValue(forKey: k)
        }
        // Detach transient children except custom text field wrappers that might hold keyboard focus
        let focusedField = window?.firstResponder as? NSTextView
        var focusedQuestionID: String?
        for (qid, f) in customFields where f.currentEditor() === focusedField {
            focusedQuestionID = qid
        }
        for sub in subviews {
            if let qid = focusedQuestionID, let f = customFields[qid], f.isDescendant(of: sub) {
                continue
            }
            sub.removeFromSuperview()
        }

        let palette = NativePanePalette.resolve(style)
        var y: CGFloat = 0

        let qIcon = NSImageView(frame: NSRect(x: 0, y: 2, width: 14, height: 14))
        qIcon.image = NativePanePalette.symbol("questionmark.bubble", size: MacType.secondary, color: NativePanePalette.stateWaiting)
        addSubview(qIcon)

        let hTitle = NativeLabel.make(font: style.typeface.nsFont(size: 11, weight: .medium), color: palette.foreground, lines: 1)
        hTitle.stringValue = L10n.tr("%@ has a question", agentLabel)
        hTitle.sizeToFit()
        hTitle.frame = NSRect(x: 20, y: 0, width: max(1, width - 20), height: max(16, ceil(hTitle.frame.height)))
        addSubview(hTitle)
        y += max(16, ceil(hTitle.frame.height)) + 12

        if let tq = input.terminalQuestionnaire, !tq.progress.isEmpty {
            let pLabel = NativeLabel.make(font: style.typeface.nsFont(size: style.smallSize), color: palette.muted, lines: 0, breakMode: .byWordWrapping)
            pLabel.stringValue = tq.progress
            let ph = ceil(pLabel.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height)
            pLabel.frame = NSRect(x: 0, y: y, width: width, height: ph)
            addSubview(pLabel)
            y += ph + 12
        }

        let bodyFont = style.typeface.nsFont(size: style.bodySize)
        let smallFont = style.typeface.nsFont(size: style.smallSize)

        for question in input.questionnaireQuestions {
            let tag = NativeSurfaceView(frame: .zero)
            tag.fillColor = NativePanePalette.text.withAlphaComponent(0.06)
            let tagLabel = NativeLabel.make(font: style.typeface.nsFont(size: 10, weight: .medium), color: palette.muted, lines: 1)
            tagLabel.stringValue = question.header
            tagLabel.sizeToFit()
            let tagW = ceil(tagLabel.frame.width) + 12
            let tagH = ceil(tagLabel.frame.height) + 4
            tag.cornerRadius = tagH * 0.5
            tag.frame = NSRect(x: 0, y: y + 1, width: tagW, height: tagH)
            tagLabel.frame = NSRect(x: 6, y: 2, width: ceil(tagLabel.frame.width), height: ceil(tagLabel.frame.height))
            tag.addSubview(tagLabel)
            addSubview(tag)

            let qText = NativeSelectableTextView()
            let qW = max(40, width - tagW - 8)
            let qSz = qText.configure(text: question.question, typeface: style.typeface, size: style.bodySize, color: palette.foreground, width: qW)
            qText.frame = NSRect(x: tagW + 8, y: y, width: qW, height: ceil(qSz.height))
            addSubview(qText)
            y += max(tagH, ceil(qSz.height)) + 6

            for option in question.options {
                let on = picked[question.id]?.contains(option.label) ?? false
                let optCard = NativeSurfaceView(frame: .zero)
                optCard.cornerRadius = MacRadius.medium
                optCard.fillColor = on ? palette.primary.withAlphaComponent(0.12) : NativePanePalette.text.withAlphaComponent(0.03)

                let glyphName = question.multiSelect
                    ? (on ? "checkmark.square.fill" : "square")
                    : (on ? "largecircle.fill.circle" : "circle")
                let glyphView = NSImageView()
                glyphView.image = NativePanePalette.symbol(glyphName, size: MacType.secondary, color: on ? palette.primary : palette.muted)
                optCard.addSubview(glyphView)

                let textX: CGFloat = 28
                let textW = max(30, width - textX - 8)
                let lbl = NativeLabel.make(font: bodyFont, color: palette.foreground, lines: 0, breakMode: .byWordWrapping)
                lbl.stringValue = option.label
                let lh = ceil(lbl.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
                lbl.frame = NSRect(x: textX, y: 5, width: textW, height: lh)
                optCard.addSubview(lbl)

                var cardH = 5 + lh
                if !option.description.isEmpty {
                    let desc = NativeLabel.make(font: smallFont, color: palette.muted, lines: 0, breakMode: .byWordWrapping)
                    desc.stringValue = option.description
                    let dh = ceil(desc.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
                    desc.frame = NSRect(x: textX, y: cardH + 3, width: textW, height: dh)
                    optCard.addSubview(desc)
                    cardH += 3 + dh
                }
                cardH += 5
                glyphView.frame = NSRect(x: 8, y: 7, width: 14, height: 14)

                let hitBtn = NativeCustomButton(frame: NSRect(x: 0, y: 0, width: width, height: cardH))
                hitBtn.shapeStyle = .rounded(MacRadius.medium)
                hitBtn.hoverFill = NativePanePalette.text.withAlphaComponent(0.03)
                hitBtn.isEnabled = !navigating
                let qCopy = question
                let optLabel = option.label
                hitBtn.onTap = { [weak self] in
                    self?.toggleOption(optLabel, in: qCopy)
                }
                optCard.addSubview(hitBtn)
                optCard.frame = NSRect(x: 0, y: y, width: width, height: cardH)
                addSubview(optCard)
                y += cardH + 6
            }

            let showTextField = question.options.isEmpty || question.allowOther
            if showTextField {
                let allowsCustom = input.terminalQuestionnaire?.allowsCustom != false
                let field: NSTextField
                let fieldBox: NativeSurfaceView
                if let existing = customFields[question.id], let existingBox = existing.superview as? NativeSurfaceView {
                    field = existing
                    fieldBox = existingBox
                } else {
                    let box = NativeSurfaceView(frame: .zero)
                    box.cornerRadius = MacRadius.medium
                    box.fillColor = NativePanePalette.text.withAlphaComponent(0.03)
                    let tf = NSTextField(string: "")
                    tf.identifier = NSUserInterfaceItemIdentifier(question.id)
                    tf.isBezeled = false
                    tf.drawsBackground = false
                    tf.focusRingType = .none
                    tf.delegate = self
                    box.addSubview(tf)
                    customFields[question.id] = tf
                    field = tf
                    fieldBox = box
                }
                field.placeholderString = L10n.tr(question.options.isEmpty
                    ? (question.required ? "Type an answer…" : "Type an answer (optional)…")
                    : "Other…")
                field.font = bodyFont
                field.textColor = palette.foreground
                let targetCustom = custom[question.id] ?? ""
                if field.currentEditor() == nil || (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
                    if field.stringValue != targetCustom { field.stringValue = targetCustom }
                }
                field.isEditable = allowsCustom && !navigating
                field.isEnabled = allowsCustom && !navigating
                let fH = ceil(bodyFont.ascender - bodyFont.descender + bodyFont.leading)
                let boxH = max(30, fH + 10)
                fieldBox.frame = NSRect(x: 0, y: y, width: width, height: boxH)
                field.frame = NSRect(x: 8, y: floor((boxH - fH) * 0.5), width: max(1, width - 16), height: fH)
                if fieldBox.superview !== self { addSubview(fieldBox) }
                y += boxH

                if !allowsCustom {
                    y += 6
                    let hint = NativeLabel.make(font: smallFont, color: palette.muted, lines: 1)
                    hint.stringValue = L10n.tr("Reopen this session to enter another answer")
                    hint.sizeToFit()
                    hint.frame = NSRect(x: 0, y: y, width: width, height: ceil(hint.frame.height))
                    addSubview(hint)
                    y += ceil(hint.frame.height)
                }
                y += 12
            } else {
                y += 6
            }
        }

        // Bottom actions row
        var leftX: CGFloat = 0
        if input.terminalQuestionnaire?.hasPages == true {
            let prevBtn = makePill("Previous Question", primary: false) { [weak self] in self?.onSubmit(.terminal(.key(.left))) }
            let pw = prevBtn.fittingWidth()
            prevBtn.frame = NSRect(x: leftX, y: y, width: pw, height: 30)
            addSubview(prevBtn)
            leftX += pw + 6

            let nextBtn = makePill("Next Question", primary: false) { [weak self] in self?.onSubmit(.terminal(.key(.right))) }
            let nw = nextBtn.fittingWidth()
            nextBtn.frame = NSRect(x: leftX, y: y, width: nw, height: 30)
            addSubview(nextBtn)
        }

        let complete = isComplete(input)
        let submitBtn = makePill(L10n.tr("Answer"), primary: true, enabled: complete) { [weak self] in self?.submitQuestionnaire() }
        let subW = submitBtn.fittingWidth()
        submitBtn.frame = NSRect(x: width - subW, y: y, width: subW, height: 30)
        addSubview(submitBtn)

        let cancelBtn = makePill("Skip", primary: false) { [weak self] in self?.onSubmit(.cancel) }
        let canW = cancelBtn.fittingWidth()
        cancelBtn.frame = NSRect(x: submitBtn.frame.minX - 6 - canW, y: y, width: canW, height: 30)
        addSubview(cancelBtn)
        y += 30

        if let chatIdx = input.terminalQuestionnaire?.chatIndex {
            y += 10
            let chatBtn = NativeCustomButton(frame: .zero)
            chatBtn.horizontalPadding = 0
            chatBtn.titleText = L10n.tr("Let's Discuss This First")
            chatBtn.titleFont = smallFont
            chatBtn.titleColor = palette.muted
            chatBtn.isEnabled = !navigating
            chatBtn.onTap = { [weak self] in self?.onSubmit(.terminal(.choose("menu:\(chatIdx)"))) }
            chatBtn.frame = NSRect(x: 0, y: y, width: chatBtn.fittingWidth(), height: 18)
            addSubview(chatBtn)
            y += 18
        }

        if navigating {
            y += 8
            let navLbl = NativeLabel.make(font: smallFont, color: palette.muted, lines: 1)
            navLbl.stringValue = L10n.tr("Confirming answer…")
            navLbl.sizeToFit()
            navLbl.frame = NSRect(x: 0, y: y, width: width, height: ceil(navLbl.frame.height))
            addSubview(navLbl)
            y += ceil(navLbl.frame.height)
        }

        measuredHeight = ceil(y)
        lastBuiltConfig = (input, input.presentationID, agentLabel, style, navigating, width)
        return measuredHeight
    }
}

@MainActor
private final class NativeTerminalInteractionContentView: NSView, NSTextFieldDelegate {
    private var currentInteraction: AgentTerminalInteraction?
    private var selectedChoice: String?
    private var inputText: String = ""
    private var showsRawTerminalInUsage = false
    private var showsModelsInUsage = false
    private var style: AgentPaneStyle = .current
    private var navigating = false
    private var onSubmit: (AgentTerminalAction) -> Void = { _ in }
    private var terminalInputField: NSTextField?
    private var lastBuiltConfig: (interaction: AgentTerminalInteraction, selection: String?, rawUsage: Bool, modelsUsage: Bool, style: AgentPaneStyle, navigating: Bool, width: CGFloat)?
    private var measuredHeight: CGFloat = 0
    var onHeightChanged: (() -> Void)?

    override var isFlipped: Bool { true }

    private var effectiveSelection: String? { selectedChoice ?? currentInteraction?.selected }

    func configure(
        interaction: AgentTerminalInteraction,
        style: AgentPaneStyle,
        navigating: Bool,
        width: CGFloat,
        onSubmit: @escaping (AgentTerminalAction) -> Void
    ) -> CGFloat {
        if currentInteraction != interaction {
            selectedChoice = nil
            lastBuiltConfig = nil
        }
        currentInteraction = interaction
        self.style = style
        self.navigating = navigating
        self.onSubmit = onSubmit
        if let last = lastBuiltConfig,
           last.interaction == interaction,
           last.selection == effectiveSelection,
           last.rawUsage == showsRawTerminalInUsage,
           last.modelsUsage == showsModelsInUsage,
           last.style.matchesLayout(style),
           last.navigating == navigating,
           abs(last.width - width) <= 0.25 {
            return measuredHeight
        }
        let h = rebuild(width: width)
        measuredHeight = h
        lastBuiltConfig = (interaction, effectiveSelection, showsRawTerminalInUsage, showsModelsInUsage, style, navigating, width)
        return h
    }

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSTextField, field === terminalInputField {
            inputText = field.stringValue
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)), !inputText.isEmpty, !navigating {
            onSubmit(.text(inputText))
            return true
        }
        return false
    }

    private func makePill(_ title: String, primary: Bool, enabled: Bool = true, action: @escaping () -> Void) -> NativeCustomButton {
        let palette = NativePanePalette.resolve(style)
        let btn = NativeCustomButton(frame: .zero)
        btn.shapeStyle = .capsule
        btn.titleText = title
        btn.titleFont = style.typeface.nsFont(size: 12, weight: .medium)
        btn.horizontalPadding = primary ? 14 : 10
        if primary {
            btn.titleColor = NSColor(AppTheme.onControlPrimary)
            btn.normalFill = enabled ? palette.primary : palette.primary.withAlphaComponent(0.4)
            btn.hoverFill = NSColor(AppTheme.controlPrimaryHover)
        } else {
            btn.titleColor = palette.muted
            btn.hoverFill = palette.hover
        }
        btn.isEnabled = enabled && !navigating
        btn.onTap = action
        return btn
    }

    private func rebuild(width: CGFloat) -> CGFloat {
        guard let interaction = currentInteraction else { return 0 }
        let focused = window?.firstResponder
        let keepInput = terminalInputField != nil && terminalInputField?.currentEditor() === focused
        for sub in subviews {
            if keepInput, let tf = terminalInputField, tf.isDescendant(of: sub) { continue }
            sub.removeFromSuperview()
        }

        if interaction.kind == "terminal", let usage = TerminalUsage.parse(interaction.screen) {
            return buildUsageCard(usage: usage, interaction: interaction, width: width)
        }

        let palette = NativePanePalette.resolve(style)
        var y: CGFloat = 0

        let iconName = interaction.kind == "theme" ? "paintpalette" : (interaction.kind == "menu" ? "person.crop.circle" : "terminal")
        let hIcon = NSImageView(frame: NSRect(x: 0, y: 2, width: 15, height: 15))
        hIcon.image = NativePanePalette.symbol(iconName, size: MacType.secondary, weight: .medium, color: palette.foreground)
        addSubview(hIcon)

        let hTitle = NativeLabel.make(font: style.typeface.nsFont(size: 12, weight: .medium), color: palette.foreground, lines: 1)
        hTitle.stringValue = interaction.title
        hTitle.sizeToFit()
        let hh = max(18, ceil(hTitle.frame.height))
        hTitle.frame = NSRect(x: 21, y: 0, width: max(1, width - 21), height: hh)
        addSubview(hTitle)
        y += hh + 12

        let bodyFont = style.typeface.nsFont(size: style.bodySize)
        let smallFont = style.typeface.nsFont(size: style.smallSize)

        if interaction.kind == "auto_setup" {
            let screenView = NativeSelectableTextView()
            let ssz = screenView.configure(text: interaction.screen, typeface: style.typeface, size: style.bodySize, color: palette.muted, width: width)
            screenView.frame = NSRect(x: 0, y: y, width: width, height: ceil(ssz.height))
            addSubview(screenView)
            y += ceil(ssz.height) + 10

            if interaction.options.count == 4 {
                let row0Lbl = NativeLabel.make(font: bodyFont, color: palette.foreground, lines: 1)
                row0Lbl.stringValue = L10n.tr("How You Use Claude")
                row0Lbl.sizeToFit()
                row0Lbl.frame = NSRect(x: 0, y: y + 4, width: ceil(row0Lbl.frame.width), height: ceil(row0Lbl.frame.height))
                addSubview(row0Lbl)

                let rightArrow = makePill("›", primary: false) { [weak self] in self?.onSubmit(.adjust(0, .right)) }
                rightArrow.accessibilityCustomLabel = "Next use case"
                rightArrow.frame = NSRect(x: width - 28, y: y, width: 28, height: 26)
                addSubview(rightArrow)

                let descRaw = interaction.options[0].description ?? ""
                let mapped = ["Work": "Work", "Open source": "Open Source", "Hobby": "Personal", "Mixed": "Mixed"][descRaw] ?? descRaw
                let valLbl = NativeLabel.make(font: bodyFont, color: palette.foreground, lines: 1)
                valLbl.stringValue = mapped
                valLbl.sizeToFit()
                valLbl.frame = NSRect(x: rightArrow.frame.minX - 6 - ceil(valLbl.frame.width), y: y + 4, width: ceil(valLbl.frame.width), height: ceil(valLbl.frame.height))
                addSubview(valLbl)

                let leftArrow = makePill("‹", primary: false) { [weak self] in self?.onSubmit(.adjust(0, .left)) }
                leftArrow.accessibilityCustomLabel = "Previous use case"
                leftArrow.frame = NSRect(x: valLbl.frame.minX - 6 - 28, y: y, width: 28, height: 26)
                addSubview(leftArrow)
                y += 34

                for idx in 1..<3 {
                    let lbl = NativeLabel.make(font: bodyFont, color: palette.foreground, lines: 1)
                    lbl.stringValue = idx == 1 ? "Also scan shell history" : "Also scan other repositories"
                    lbl.sizeToFit()
                    lbl.frame = NSRect(x: 0, y: y + 5, width: ceil(lbl.frame.width), height: ceil(lbl.frame.height))
                    addSubview(lbl)

                    let enabled = interaction.options[idx].description == "true"
                    let toggleBtn = makePill(enabled ? "On" : "Off", primary: false) { [weak self] in
                        self?.onSubmit(.adjust(idx, .right))
                    }
                    toggleBtn.accessibilityCustomLabel = idx == 1 ? "Toggle shell history scanning" : "Toggle other repository scanning"
                    toggleBtn.accessibilityCustomValue = enabled ? "On" : "Off"
                    let tw = toggleBtn.fittingWidth()
                    toggleBtn.frame = NSRect(x: width - tw, y: y, width: tw, height: 28)
                    addSubview(toggleBtn)
                    y += 36
                }

                let escBtn = makePill("Cancel", primary: false) { [weak self] in self?.onSubmit(.key(.escape)) }
                escBtn.frame = NSRect(x: 0, y: y, width: escBtn.fittingWidth(), height: 30)
                addSubview(escBtn)

                let goBtn = makePill("Continue", primary: true) { [weak self] in self?.onSubmit(.choose("menu:3")) }
                let gw = goBtn.fittingWidth()
                goBtn.frame = NSRect(x: width - gw, y: y, width: gw, height: 30)
                addSubview(goBtn)
                y += 30
            }
            return ceil(y)
        }

        if interaction.kind == "theme" || interaction.kind == "menu" {
            if interaction.controls?.contains("left") == true {
                let sc = NSScrollView(frame: NSRect(x: 0, y: y, width: width, height: 160))
                sc.drawsBackground = false
                sc.borderType = .noBorder
                sc.hasVerticalScroller = true
                sc.autohidesScrollers = true
                let doc = FlippedApprovalTextView()
                _ = doc.configure(text: interaction.screen, typeface: style.typeface, size: style.bodySize, mono: false, color: palette.muted, width: width, verticalPad: 0)
                sc.documentView = doc
                addSubview(sc)
                y += 168
            } else {
                let prompt = interaction.kind == "theme" ? "Choose Terminal Theme" : interaction.screen
                let pv = NativeSelectableTextView()
                let psz = pv.configure(text: prompt, typeface: style.typeface, size: style.bodySize, color: palette.muted, width: width)
                pv.frame = NSRect(x: 0, y: y, width: width, height: ceil(psz.height))
                addSubview(pv)
                y += ceil(psz.height) + 8
            }

            let curSel = effectiveSelection
            for option in interaction.options {
                let on = curSel == option.id
                let card = NativeSurfaceView(frame: .zero)
                card.cornerRadius = MacRadius.medium
                card.fillColor = on ? palette.primary.withAlphaComponent(0.12) : .clear

                let glyph = NSImageView()
                glyph.image = NativePanePalette.symbol(on ? "largecircle.fill.circle" : "circle", size: MacType.list, color: on ? palette.primary : palette.muted)
                card.addSubview(glyph)

                let textX: CGFloat = 28
                let textW = max(30, width - textX - 8)
                let lbl = NativeLabel.make(font: bodyFont, color: palette.foreground, lines: 0, breakMode: .byWordWrapping)
                lbl.stringValue = option.label
                let lh = ceil(lbl.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
                lbl.frame = NSRect(x: textX, y: 5, width: textW, height: lh)
                card.addSubview(lbl)

                var ch = 5 + lh
                if let desc = option.description, !desc.isEmpty {
                    let dl = NativeLabel.make(font: smallFont, color: palette.muted, lines: 0, breakMode: .byWordWrapping)
                    dl.stringValue = desc
                    let dh = ceil(dl.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
                    dl.frame = NSRect(x: textX, y: ch + 3, width: textW, height: dh)
                    card.addSubview(dl)
                    ch += 3 + dh
                }
                ch += 5
                glyph.frame = NSRect(x: 8, y: 7, width: 14, height: 14)

                let hit = NativeCustomButton(frame: NSRect(x: 0, y: 0, width: width, height: ch))
                hit.shapeStyle = .rounded(MacRadius.medium)
                hit.hoverFill = NativePanePalette.text.withAlphaComponent(0.03)
                hit.isEnabled = !navigating
                let optID = option.id
                hit.onTap = { [weak self] in
                    self?.selectedChoice = optID
                    self?.onHeightChanged?()
                }
                card.addSubview(hit)
                card.frame = NSRect(x: 0, y: y, width: width, height: ch)
                addSubview(card)
                y += ch + 6
            }

            if let footer = interaction.footer, !footer.isEmpty {
                let fv = NativeSelectableTextView()
                let fsz = fv.configure(text: footer, typeface: style.typeface, size: style.smallSize, color: palette.muted, width: width)
                fv.frame = NSRect(x: 0, y: y, width: width, height: ceil(fsz.height))
                addSubview(fv)
                y += ceil(fsz.height) + 8
            }

            var leftX: CGFloat = 0
            if interaction.controls?.contains("left") == true {
                let back = makePill("Go Back and Edit", primary: false) { [weak self] in self?.onSubmit(.key(.left)) }
                let bw = back.fittingWidth()
                back.frame = NSRect(x: leftX, y: y, width: bw, height: 30)
                addSubview(back)
                leftX += bw + 8
            }
            if navigating {
                let nav = NativeLabel.make(font: smallFont, color: palette.muted, lines: 1)
                nav.stringValue = L10n.tr("Switching option…")
                nav.sizeToFit()
                nav.frame = NSRect(x: leftX, y: y + 7, width: ceil(nav.frame.width), height: ceil(nav.frame.height))
                addSubview(nav)
            }
            let go = makePill("Continue", primary: true, enabled: curSel != nil) { [weak self] in
                if let sel = self?.effectiveSelection { self?.onSubmit(.choose(sel)) }
            }
            let gw = go.fittingWidth()
            go.frame = NSRect(x: width - gw, y: y, width: gw, height: 30)
            addSubview(go)
            return ceil(y + 30)
        }

        // Raw terminal interaction
        let screenLines = interaction.screen.split(separator: "\n", omittingEmptySubsequences: false).count
        let termH = min(240, max(52, CGFloat(screenLines) * 16 + 20))
        let termBg = NativeSurfaceView(frame: NSRect(x: 0, y: y, width: width, height: termH))
        termBg.cornerRadius = MacRadius.medium
        termBg.fillColor = NSColor(AppTheme.insetFill).withAlphaComponent(0.16)
        let termScroll = NSScrollView(frame: termBg.bounds)
        termScroll.drawsBackground = false
        termScroll.borderType = .noBorder
        termScroll.hasVerticalScroller = true
        termScroll.hasHorizontalScroller = true
        termScroll.autohidesScrollers = true
        let termDoc = FlippedApprovalTextView()
        let longestLineW = max(width, CGFloat(interaction.screen.split(separator: "\n").map(\.count).max() ?? 40) * 8.2 + 24)
        _ = termDoc.configure(text: interaction.screen, typeface: .system, size: 12, mono: true, color: palette.foreground, width: longestLineW, verticalPad: 10)
        termScroll.documentView = termDoc
        termBg.addSubview(termScroll)
        addSubview(termBg)
        y += termH + 10

        var kx: CGFloat = 0
        for (title, a11y, keyAct) in [
            ("Back", nil as String?, AgentTerminalAction.Key.escape),
            ("↑", "Previous", AgentTerminalAction.Key.up),
            ("↓", "Next", AgentTerminalAction.Key.down)
        ] {
            let b = makePill(title, primary: false) { [weak self] in self?.onSubmit(.key(keyAct)) }
            if let a11y { b.accessibilityCustomLabel = a11y }
            let bw = b.fittingWidth()
            b.frame = NSRect(x: kx, y: y, width: bw, height: 30)
            addSubview(b)
            kx += bw + 8
        }
        let enterBtn = makePill("Continue", primary: true) { [weak self] in self?.onSubmit(.key(.enter)) }
        let ew = enterBtn.fittingWidth()
        enterBtn.frame = NSRect(x: width - ew, y: y, width: ew, height: 30)
        addSubview(enterBtn)
        y += 38

        if let controls = interaction.controls, !controls.isEmpty {
            var cx: CGFloat = 0
            let extras: [(String, String, String?, AgentTerminalAction.Key)] = [
                ("left", "←", "Left", .left),
                ("right", "→", "Right", .right),
                ("space", "Toggle Selection", nil, .space),
                ("tab", "Next Page", nil, .tab)
            ]
            for (flag, title, a11y, keyAct) in extras where controls.contains(flag) {
                let b = makePill(title, primary: false) { [weak self] in self?.onSubmit(.key(keyAct)) }
                if let a11y { b.accessibilityCustomLabel = a11y }
                let bw = b.fittingWidth()
                b.frame = NSRect(x: cx, y: y, width: bw, height: 30)
                addSubview(b)
                cx += bw + 8
            }
            if cx > 0 { y += 38 }
        }

        let sendBtn = makePill("Send", primary: false, enabled: !inputText.isEmpty) { [weak self] in
            guard let self, !self.inputText.isEmpty else { return }
            self.onSubmit(.text(self.inputText))
        }
        let sw = sendBtn.fittingWidth()
        sendBtn.frame = NSRect(x: width - sw, y: y, width: sw, height: 32)
        addSubview(sendBtn)

        let boxW = max(60, width - sw - 8)
        let tf: NSTextField
        let box: NativeSurfaceView
        if let existing = terminalInputField, let existingBox = existing.superview as? NativeSurfaceView {
            tf = existing
            box = existingBox
        } else {
            let b = NativeSurfaceView(frame: .zero)
            b.cornerRadius = MacRadius.medium
            b.fillColor = NativePanePalette.text.withAlphaComponent(0.03)
            let f = NSTextField(string: "")
            f.placeholderString = L10n.tr("Type something…")
            f.isBezeled = false
            f.drawsBackground = false
            f.focusRingType = .none
            f.delegate = self
            b.addSubview(f)
            terminalInputField = f
            tf = f
            box = b
        }
        tf.font = bodyFont
        tf.textColor = palette.foreground
        if tf.stringValue != inputText { tf.stringValue = inputText }
        tf.isEnabled = !navigating
        let tfH = ceil(bodyFont.ascender - bodyFont.descender + bodyFont.leading)
        box.frame = NSRect(x: 0, y: y, width: boxW, height: 32)
        tf.frame = NSRect(x: 8, y: floor((32 - tfH) * 0.5), width: boxW - 16, height: tfH)
        if box.superview !== self { addSubview(box) }
        return ceil(y + 32)
    }

    private static func localizeUsageLabel(_ raw: String) -> String {
        switch raw {
        case "Total cost": "Session Cost"
        case "Total duration (API)": "API Time"
        case "Total duration (wall)": "Session Duration"
        case "Total code changes": "Code Changes"
        case "Current session": "Current Period"
        case "Current week (all models)": "This Week · All Models"
        case "Current week (Sonnet only)": "This Week · Sonnet"
        case "Extra usage": "Extra Usage"
        case "input": "Input"
        case "output": "Output"
        case "cache read": "Cache Read"
        case "cache write": "Cache Write"
        default: raw
        }
    }

    private func buildUsageCard(usage: TerminalUsage, interaction: AgentTerminalInteraction, width: CGFloat) -> CGFloat {
        let palette = NativePanePalette.resolve(style)
        let smallFont = style.typeface.nsFont(size: style.smallSize)
        let tinyFont = style.typeface.nsFont(size: style.tinySize)
        var y: CGFloat = 0

        let icon = NSImageView(frame: NSRect(x: 0, y: 2, width: 15, height: 15))
        icon.image = NativePanePalette.symbol("chart.bar", size: MacType.secondary, weight: .medium, color: palette.foreground)
        addSubview(icon)

        let title = NativeLabel.make(font: style.typeface.nsFont(size: 12, weight: .medium), color: palette.foreground, lines: 1)
        title.stringValue = L10n.tr("Claude Usage")
        title.sizeToFit()
        title.frame = NSRect(x: 21, y: 0, width: ceil(title.frame.width), height: 18)
        addSubview(title)

        let usedLbl = NativeLabel.make(font: tinyFont, color: palette.muted, lines: 1)
        usedLbl.stringValue = L10n.tr("Used")
        usedLbl.sizeToFit()
        usedLbl.frame = NSRect(x: width - ceil(usedLbl.frame.width), y: 2, width: ceil(usedLbl.frame.width), height: ceil(usedLbl.frame.height))
        addSubview(usedLbl)
        y += 18 + 16

        for win in usage.windows {
            let wLbl = NativeLabel.make(font: smallFont, color: palette.foreground, lines: 1)
            wLbl.stringValue = Self.localizeUsageLabel(win.label)
            wLbl.sizeToFit()
            wLbl.frame = NSRect(x: 0, y: y + 2, width: ceil(wLbl.frame.width), height: ceil(wLbl.frame.height))
            addSubview(wLbl)

            if let pct = win.percent {
                let pLbl = NativeLabel.make(font: .monospacedDigitSystemFont(ofSize: 16, weight: .medium), color: palette.foreground, lines: 1)
                pLbl.stringValue = "\(pct.formatted(.number.precision(.fractionLength(0...1))))%"
                pLbl.sizeToFit()
                pLbl.frame = NSRect(x: width - ceil(pLbl.frame.width), y: y, width: ceil(pLbl.frame.width), height: ceil(pLbl.frame.height))
                addSubview(pLbl)
                y += max(ceil(wLbl.frame.height), ceil(pLbl.frame.height)) + 6

                let track = NativeSurfaceView(frame: NSRect(x: 0, y: y, width: width, height: 6))
                track.cornerRadius = MacRadius.small
                track.fillColor = palette.border
                let bar = NativeSurfaceView(frame: NSRect(x: 0, y: 0, width: max(0, min(width, width * CGFloat(pct) / 100)), height: 6))
                bar.cornerRadius = MacRadius.small
                bar.fillColor = pct >= 95 ? NSColor(AppTheme.stateFailed) : pct >= 80 ? NSColor(AppTheme.stateWaiting) : palette.primary
                track.addSubview(bar)
                addSubview(track)
                y += 12
            } else {
                y += ceil(wLbl.frame.height) + 6
            }

            for det in win.details {
                let dv = NativeSelectableTextView()
                let dsz = dv.configure(text: det, typeface: style.typeface, size: style.tinySize, color: palette.muted, width: width)
                dv.frame = NSRect(x: 0, y: y, width: width, height: ceil(dsz.height))
                addSubview(dv)
                y += ceil(dsz.height) + 4
            }
            y += 10
        }

        let metrics = usage.summary.filter { !$0.label.hasPrefix("Prompt cache") }
        if !metrics.isEmpty {
            let cols = max(1, Int(floor((width + 12) / 142)))
            let cellW = floor((width - CGFloat(cols - 1) * 12) / CGFloat(cols))
            var idx = 0
            while idx < metrics.count {
                let rowItems = Array(metrics[idx ..< min(metrics.count, idx + cols)])
                let rowH: CGFloat = 58
                for (col, detail) in rowItems.enumerated() {
                    let card = NativeSurfaceView(frame: NSRect(x: CGFloat(col) * (cellW + 12), y: y, width: cellW, height: rowH))
                    card.cornerRadius = MacRadius.medium
                    card.fillColor = palette.card
                    let kLbl = NativeLabel.make(font: tinyFont, color: palette.muted, lines: 1)
                    kLbl.stringValue = Self.localizeUsageLabel(detail.label)
                    kLbl.frame = NSRect(x: 10, y: 10, width: cellW - 20, height: 14)
                    card.addSubview(kLbl)

                    let vLbl = NativeLabel.make(font: .monospacedDigitSystemFont(ofSize: detail.label == "Total cost" ? 18 : 14, weight: .medium), color: palette.foreground, lines: 1, breakMode: .byTruncatingTail)
                    vLbl.stringValue = detail.value
                    vLbl.frame = NSRect(x: 10, y: 27, width: cellW - 20, height: 22)
                    card.addSubview(vLbl)
                    addSubview(card)
                }
                y += rowH + 12
                idx += cols
            }
        }

        for note in usage.notes {
            let nv = NativeSelectableTextView()
            let nsz = nv.configure(text: note, typeface: style.typeface, size: style.smallSize, color: palette.muted, width: width)
            nv.frame = NSRect(x: 0, y: y, width: width, height: ceil(nsz.height))
            addSubview(nv)
            y += ceil(nsz.height) + 8
        }

        if !usage.models.isEmpty || usage.summary.contains(where: { $0.label.hasPrefix("Prompt cache") }) {
            let discBtn = NativeCustomButton(frame: .zero)
            discBtn.horizontalPadding = 0
            discBtn.iconImage = NativePanePalette.symbol(showsModelsInUsage ? "chevron.down" : "chevron.right", size: MacIcon.small, weight: .semibold, color: palette.muted)
            discBtn.titleText = L10n.tr("Model and Cache Details")
            discBtn.titleFont = smallFont
            discBtn.titleColor = palette.muted
            discBtn.onTap = { [weak self] in
                self?.showsModelsInUsage.toggle()
                self?.onHeightChanged?()
            }
            discBtn.frame = NSRect(x: 0, y: y, width: discBtn.fittingWidth() + 8, height: 20)
            addSubview(discBtn)
            y += 26
            if showsModelsInUsage {
                var lines: [String] = []
                for m in usage.models {
                    let toks = m.tokens.map { "\(Self.localizeUsageLabel($0.label)): \($0.value)" }.joined(separator: " · ")
                    lines.append("\(m.name)\(m.cost.map { " (\($0))" } ?? "")\n\(toks)")
                }
                for d in usage.summary where d.label.hasPrefix("Prompt cache") {
                    lines.append(L10n.tr("Prompt cache: %@", d.value))
                }
                let mv = NativeSelectableTextView()
                let msz = mv.configure(text: lines.joined(separator: "\n\n"), typeface: style.typeface, size: style.tinySize, lineSpacing: 3, color: palette.muted, width: width - 12)
                mv.frame = NSRect(x: 12, y: y, width: width - 12, height: ceil(msz.height))
                addSubview(mv)
                y += ceil(msz.height) + 10
            }
        }

        let rawBtn = NativeCustomButton(frame: .zero)
        rawBtn.horizontalPadding = 0
        rawBtn.iconImage = NativePanePalette.symbol(showsRawTerminalInUsage ? "chevron.down" : "chevron.right", size: MacIcon.small, weight: .semibold, color: palette.muted)
        rawBtn.titleText = L10n.tr("View Raw Terminal Output")
        rawBtn.titleFont = tinyFont
        rawBtn.titleColor = palette.muted
        rawBtn.onTap = { [weak self] in
            self?.showsRawTerminalInUsage.toggle()
            self?.onHeightChanged?()
        }
        rawBtn.frame = NSRect(x: 0, y: y, width: rawBtn.fittingWidth() + 8, height: 18)
        addSubview(rawBtn)
        y += 24

        if showsRawTerminalInUsage {
            let rawBg = NativeSurfaceView(frame: NSRect(x: 0, y: y, width: width, height: 220))
            rawBg.cornerRadius = MacRadius.medium
            rawBg.fillColor = palette.inset
            let sc = NSScrollView(frame: rawBg.bounds)
            sc.drawsBackground = false
            sc.borderType = .noBorder
            sc.hasVerticalScroller = true
            sc.hasHorizontalScroller = true
            let doc = FlippedApprovalTextView()
            let maxW = max(width, CGFloat(interaction.screen.split(separator: "\n").map(\.count).max() ?? 40) * 7.8 + 24)
            _ = doc.configure(text: interaction.screen, typeface: .system, size: 11, mono: true, color: palette.muted, width: maxW, verticalPad: 10)
            sc.documentView = doc
            rawBg.addSubview(sc)
            addSubview(rawBg)
            y += 230
        }

        var bx: CGFloat = 0
        if interaction.controls?.contains("left") == true {
            let b = makePill("‹ Previous", primary: false) { [weak self] in self?.onSubmit(.key(.left)) }
            let bw = b.fittingWidth()
            b.frame = NSRect(x: bx, y: y, width: bw, height: 30)
            addSubview(b)
            bx += bw + 8
        }
        if interaction.controls?.contains("right") == true {
            let b = makePill("Next ›", primary: false) { [weak self] in self?.onSubmit(.key(.right)) }
            let bw = b.fittingWidth()
            b.frame = NSRect(x: bx, y: y, width: bw, height: 30)
            addSubview(b)
        } else if interaction.controls?.contains("tab") == true {
            let b = makePill("Next Page", primary: false) { [weak self] in self?.onSubmit(.key(.tab)) }
            let bw = b.fittingWidth()
            b.frame = NSRect(x: bx, y: y, width: bw, height: 30)
            addSubview(b)
        }

        let closeBtn = makePill("Close", primary: true) { [weak self] in self?.onSubmit(.key(.escape)) }
        let cw = closeBtn.fittingWidth()
        closeBtn.frame = NSRect(x: width - cw, y: y, width: cw, height: 30)
        addSubview(closeBtn)
        return ceil(y + 30)
    }
}
