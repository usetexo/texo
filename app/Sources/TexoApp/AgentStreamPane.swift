import AppKit
import Combine
import TexoCore
import Foundation

/// 100% Pure AppKit Session Conversation View (zero NSHostingView, zero SwiftUI ViewGraph).
@MainActor
final class AgentStreamPaneNSView: NativeSurfaceView {
    static let sharesComposerGate = ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT_SHARED_GATE"] == "1"
    static let usesTextKit =
        ProcessInfo.processInfo.environment["TEXO_TRANSCRIPT"] == "textkit"
            || UserDefaults.standard.bool(forKey: "textkitTranscript")

    private(set) var model: AgentStreamModel
    private(set) var style: AgentPaneStyle
    private(set) var transcriptLayout: AgentTranscriptLayout
    var openURLHandler: (URL) -> Void = { NSWorkspace.shared.open($0) } {
        didSet {
            composerContainer.openURLHandler = openURLHandler
        }
    }
    private let remoteFilesProxy = DynamicRemoteFiles()
    var remoteFiles: any RemoteFileReading {
        get { remoteFilesProxy.current }
        set { remoteFilesProxy.current = newValue }
    }
    private(set) var isDark = false
    var isPaneEnabled: Bool = true
    var windowID: UUID? {
        didSet { composerContainer.windowID = windowID }
    }

    private let historySyncBanner = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.mutedText, lines: 1)

    // Default Native Table Transcript
    private var tableCoordinator: TranscriptTableCoordinator?
    private var tableScrollView: TranscriptTableScrollView?

    // Experimental TextKit 2 Transcript
    private var textKitHistoryButton: TranscriptHistoryButton.Control?
    private var textKitScrollView: TranscriptNativeScrollView?
    private var textKitKeeper: TranscriptTextView.Keeper?
    private var textKitLiveRing: BusyRingLayerView?
    private var textKitLiveLabel: NSTextField?
    private var textKitLiveTimer: Timer?

    // Overlay & Composer
    private let unseenPill = NativeUnseenPillView(frame: .zero)
    let composerContainer: AgentComposerContainerNSView

    private var stopped = false

    private let inspector = AgentSessionInspectorView(frame: .zero)
    private let topFade = ScrollEdgeFadeView(edge: .top)
    private let bottomFade = ScrollEdgeFadeView(edge: .bottom)
    private weak var inspectorWorkspace: WorkspaceModel?
    private var inspectorSessionID: String?
    private weak var inspectorWindow: WindowState?
    private var inspectorColumn: WorkspaceModel.PaneColumn = .left
    private var inspectorCard: SessionCardInfo?
    private var inspectorSubscriptions: [AnyCancellable] = []
    private var inspectorModelSubscription: AnyCancellable?
    private var preferenceSubscription: AnyCancellable?
    private var inspectorWidthSubscription: AnyCancellable?
    private var inspectorFloatingSubscription: AnyCancellable?
    private var requestedInspectorImages = Set<String>()
    var inspectorCardOverride: SessionCardInfo? {
        didSet { inspectorCard = inspectorCardOverride; needsLayout = true; refreshInspector(card: false) }
    }
    var splitOpen = false {
        didSet { if splitOpen != oldValue { inspector.plain = splitOpen } }
    }
    var isInspectorShown: Bool { !inspector.isHidden }
    var isInspectorFloating: Bool { !inspector.isHidden && inspector.floating }
    var inspectorContent: AgentInspectorContent? { inspector.content }

    init(
        model: AgentStreamModel,
        style: AgentPaneStyle = .current,
        layout: AgentTranscriptLayout = AgentTranscriptLayout()
    ) {
        self.model = model
        self.style = style
        self.transcriptLayout = layout
        self.composerContainer = AgentComposerContainerNSView(model: model, style: style)
        super.init(frame: .zero)

        isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        fillColor = MacShell.glass ? .clear : NSColor(style.canvas)

        historySyncBanner.alignment = .center
        historySyncBanner.isHidden = true
        addSubview(historySyncBanner)

        setupTranscriptViews()

        unseenPill.onJump = { [weak self] in self?.model.jumpToBottom() }
        addSubview(unseenPill)

        composerContainer.onIntrinsicHeightChanged = { [weak self] in
            guard let self else { return }
            self.needsLayout = true
            if self.window != nil {
                self.layoutSubtreeIfNeeded()
            }
        }
        addSubview(composerContainer)

        inspector.isHidden = true
        addSubview(inspector)
        inspector.imageProvider = { [weak self] id in self?.model.imageCache[id] }
        inspector.onOpenImage = { [weak self] id, name, fallback in
            guard let self else { return }
            Task { @MainActor in
                let original = await self.model.fullSizeImage(id: id, name: name)
                NativeImagePreviewSheet.present(AgentImagePreviewItem(image: original ?? fallback, name: name), in: self.window)
            }
        }
        inspector.onRequestImage = { [weak self] id, name in
            guard let self, !self.requestedInspectorImages.contains(id) else { return }
            self.requestedInspectorImages.insert(id)
            Task { @MainActor in
                await self.model.loadImageFromDisk(id: id, name: name)
                if self.model.imageCache[id] != nil { self.refreshInspector(card: false) }
            }
        }
        preferenceSubscription = AgentInspectorPreference.shared.$visible
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.needsLayout = true
                self.refreshInspector(card: true)
            }
        inspectorWidthSubscription = AgentInspectorPreference.shared.$width
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.needsLayout = true
                self.layoutSubtreeIfNeeded()
            }
        inspectorFloatingSubscription = AgentInspectorPreference.shared.$floatingTarget
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.needsLayout = true
                self.refreshInspector(card: true)
            }

        bindModel()
        syncAll()
    }

    func attachInspector(workspace: WorkspaceModel, sessionID: String, window: WindowState?, column: WorkspaceModel.PaneColumn = .left) {
        inspectorWindow = window
        let columnChanged = inspectorColumn != column
        inspectorColumn = column
        guard inspectorWorkspace !== workspace || inspectorSessionID != sessionID else {
            if columnChanged { needsLayout = true }
            return
        }
        inspectorWorkspace = workspace
        inspectorSessionID = sessionID
        inspectorSubscriptions.removeAll()
        workspace.objectWillChange
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.refreshInspector(card: true) }
            .store(in: &inspectorSubscriptions)
        needsLayout = true
        refreshInspector(card: true)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        refreshInspector(card: true)
    }

    var inspectorFloatingTarget: AgentInspectorFloatingTarget {
        AgentInspectorFloatingTarget(
            windowID: (inspectorWindow ?? inspectorWorkspace?.activeWindow)?.id ?? windowID,
            column: inspectorColumn,
            sessionID: inspectorSessionID ?? model.sessionID
        )
    }

    private var hasInspectorSource: Bool {
        inspectorWorkspace != nil || inspectorCardOverride != nil
    }

    var inspectorDisplayMode: AgentInspectorDisplayMode {
        guard hasInspectorSource else { return .hidden }
        return AgentInspectorPreference.shared.displayMode(inPaneWidth: bounds.width, target: inspectorFloatingTarget)
    }

    private func refreshInspector(card: Bool) {
        guard !stopped, !isHiddenOrHasHiddenAncestor,
              !inspector.isHidden || inspectorDisplayMode != .hidden else { return }
        if card, inspectorCardOverride == nil, let workspace = inspectorWorkspace, let id = inspectorSessionID {
            inspectorCard = workspace.sessionCardInfo(id, in: inspectorWindow ?? workspace.activeWindow)
        }
        model.loadOriginPromptIfNeeded()
        let prompt = model.inspectorFirstPrompt
        let content = AgentInspectorContent(
            card: inspectorCard,
            model: model.inspectorModelLine,
            context: model.inspectorContextLine,
            firstPrompt: prompt.text,
            firstPromptPartial: prompt.partial,
            firstPromptImages: prompt.images.map {
                .init(id: $0.id, name: $0.name, ready: model.imageCache[$0.id] != nil)
            }
        )
        inspector.apply(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        guard isDark != dark else { return }
        isDark = dark
        syncTranscriptAndOverlay()
    }

    private static func makeProseStyle(from style: AgentPaneStyle) -> TranscriptProseStyle {
        let prose = AgentProseStyle(
            bodySize: style.bodySize,
            lineSpacing: style.lineSpacing,
            blockSpacing: style.blockSpacing,
            itemSpacing: style.itemSpacing,
            foreground: style.foreground,
            strongWeight: style.strongWeight,
            typeface: style.typeface,
            componentSpacing: AgentContentSpacing.component,
            strongForeground: style.strongForeground
        )
        return TranscriptProseStyle(
            prose: prose,
            columnWidth: style.columnWidth,
            margin: 16,
            inset: 4,
            gap: style.componentSpacing,
            userBubble: TranscriptUserBubbleStyle(
                font: style.typeface.nsFont(size: style.bodySize),
                foreground: NSColor(style.foreground),
                surface: NSColor(style.messageSurface),
                lineSpacing: style.lineSpacing,
                radius: style.bubbleRadius,
                columnWidth: style.columnWidth,
                margin: 16,
                gap: style.componentSpacing,
                turnGap: style.turnGap
            )
        )
    }

    private func setupTranscriptViews() {
        if Self.usesTextKit {
            let hBtn = TranscriptHistoryButton.Control()
            hBtn.isHidden = true
            addSubview(hBtn)
            textKitHistoryButton = hBtn

            let scroll = TranscriptNativeScrollView()
            scroll.verticalScrollElasticity = .automatic
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false

            let text = NSTextView(usingTextLayoutManager: true)
            text.minSize = NSSize(width: 0, height: 0)
            text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            text.frame = NSRect(x: 0, y: 0, width: 600, height: 10)
            text.textContainer?.widthTracksTextView = true
            text.textContainer?.containerSize = NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
            text.isEditable = false
            text.isSelectable = true
            let bg = NSColor(style.canvas)
            text.drawsBackground = true
            text.backgroundColor = bg
            text.isVerticallyResizable = true
            text.isHorizontallyResizable = false
            text.autoresizingMask = [.width]
            text.textContainerInset = NSSize(width: 0, height: 8)
            text.linkTextAttributes = [.cursor: NSCursor.pointingHand]
            scroll.documentView = text

            let keeper = TranscriptTextView.Keeper()
            text.delegate = keeper
            keeper.text = text
            keeper.model = model
            keeper.layout = transcriptLayout
            keeper.watchScrolling(scroll)
            keeper.onToggle = { [weak self] toggle in
                self?.handleTextKitToggle(toggle)
            }
            keeper.onOpenImage = { [weak self] item in
                NativeImagePreviewSheet.present(item, in: self?.window)
            }

            addSubview(scroll)
            textKitScrollView = scroll
            textKitKeeper = keeper

            let ring = BusyRingLayerView()
            ring.isHidden = true
            addSubview(ring)
            textKitLiveRing = ring

            let lbl = NativeLabel.make(font: style.typeface.nsFont(size: style.bodySize), color: NSColor(style.muted), lines: 1)
            lbl.isHidden = true
            addSubview(lbl)
            textKitLiveLabel = lbl
        } else {
            let pStyle = Self.makeProseStyle(from: style)
            let coord = TranscriptTableCoordinator(model: model, layout: transcriptLayout, proseStyle: pStyle)
            let scroll = coord.makeScrollView()
            scroll.isHidden = !model.paneGate.isVisible
            addSubview(scroll)
            tableCoordinator = coord
            tableScrollView = scroll
        }
    }

    private func handleTextKitToggle(_ toggle: TranscriptTextView.Toggle) {
        switch toggle {
        case .group(let id): model.toggleGroup(id)
        case .tool(let id): model.toggleTool(id)
        case .reasoning(let id): model.toggleReasoning(id)
        case .plan(let id): model.togglePlan(id)
        case .subtasks(let id): model.toggleSubtasks(id)
        case .subtask(let id, let task): model.toggleSubtask(id, task: task)
        case .subtaskInstructions(let id, let task): model.toggleSubtask(id, task: task, instructions: true)
        case .image(let id):
            if let image = model.imageCache[id] {
                NativeImagePreviewSheet.present(AgentImagePreviewItem(image: image, name: id), in: window)
            }
        case .link(let raw):
            if let url = URL(string: raw) { openURLHandler(url) }
        }
    }

    private func unbindModel(_ m: AgentStreamModel) {
        m.paneGate.removeDirectObserver(self)
        m.transcriptGate.removeDirectObserver(self)
        m.removeLayoutObserver(self)
    }

    private func bindModel() {
        unbindModel(model)
        let gate = Self.sharesComposerGate ? model.paneGate : model.transcriptGate
        gate.observeDirectly(self) { [weak self] in
            self?.syncTranscriptAndOverlay()
        }
        model.observeLayoutRequests(self) { [weak self] request in
            self?.transcriptLayout.receive(request)
        }
        inspectorModelSubscription = model.objectWillChange
            .throttle(for: .milliseconds(400), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.refreshInspector(card: false) }
    }

    func rebindIfNeeded(model nextModel: AgentStreamModel, style nextStyle: AgentPaneStyle, layout nextLayout: AgentTranscriptLayout) {
        let modelChanged = model !== nextModel
        let layoutChanged = transcriptLayout !== nextLayout
        let styleChanged = style.bodySize != nextStyle.bodySize || style.columnWidth != nextStyle.columnWidth || style.typeface != nextStyle.typeface

        if modelChanged || layoutChanged {
            unbindModel(model)
            tearDownTranscriptOnly()
            model = nextModel
            style = nextStyle
            transcriptLayout = nextLayout
            composerContainer.rebind(model: nextModel, style: nextStyle)
            setupTranscriptViews()
            // Keep unseenPill, composerContainer and inspector above transcript scroll view
            unseenPill.removeFromSuperview()
            composerContainer.removeFromSuperview()
            inspector.removeFromSuperview()
            addSubview(unseenPill)
            addSubview(composerContainer)
            addSubview(inspector)
            bindModel()
            syncAll()
        } else if styleChanged {
            style = nextStyle
            composerContainer.rebind(model: nextModel, style: nextStyle)
            syncAll()
        } else {
            syncTranscriptAndOverlay()
        }
    }

    func syncAll() {
        syncTranscriptAndOverlay()
        if bounds.width > 1 {
            _ = composerContainer.syncAndLayout(width: bounds.width)
            needsLayout = true
        }
    }

    func syncTranscriptAndOverlay() {
        guard !stopped else { return }
        let visible = model.paneGate.isVisible
        if !inspector.isHidden { refreshInspector(card: false) }

        if let syncText = model.historySyncStatus, !syncText.isEmpty {
            historySyncBanner.stringValue = syncText
            historySyncBanner.textColor = NSColor(style.muted)
            historySyncBanner.isHidden = false
        } else {
            historySyncBanner.isHidden = true
        }

        if Self.usesTextKit {
            syncTextKitTranscript(visible: visible)
        } else if let coord = tableCoordinator, let scroll = tableScrollView {
            scroll.isHidden = !visible
            coord.updateNative(
                entries: model.transcriptEntries,
                revision: model.displayRevision,
                presentationSerial: model.presentationSerial,
                tailUpdate: model.presentationTailUpdate,
                isDark: isDark,
                isEnabled: isPaneEnabled,
                remoteFiles: remoteFilesProxy,
                openURL: { [weak self] url in self?.openURLHandler(url) },
                openImage: { [weak self] item in
                    NativeImagePreviewSheet.present(item, in: self?.window)
                },
                proseStyle: Self.makeProseStyle(from: style)
            )
            coord.syncPaneVisibility(visible)
        }

        unseenPill.update(unseen: model.unseen, away: model.awayFromBottom)
        composerContainer.isHidden = !visible
        needsLayout = true
    }

    private func syncTextKitTranscript(visible: Bool) {
        textKitScrollView?.isHidden = !visible
        if let hBtn = textKitHistoryButton {
            if model.historyBefore != nil {
                hBtn.isHidden = false
                let loading = model.historyRequestLoading
                let err = model.historyError
                hBtn.title = loading ? "Loading…" : err == nil ? "Load Earlier Messages" : "Failed to load; click to retry"
                hBtn.isEnabled = !loading && isPaneEnabled
                hBtn.contentTintColor = NSColor(style.muted)
                hBtn.toolTip = err ?? "Scroll up to load earlier messages, or click to load"
                hBtn.activate = { [weak model] in model?.loadEarlier() }
            } else {
                hBtn.isHidden = true
            }
        }
        if let keeper = textKitKeeper {
            keeper.onToggle = { [weak self] toggle in
                self?.handleTextKitToggle(toggle)
            }
            keeper.apply(
                rows: model.displayRows,
                revision: model.displayRevision,
                expanded: .init(
                    groups: model.expandedGroups,
                    tools: model.expandedTools,
                    reasoning: model.expandedReasoning,
                    plans: model.expandedPlans,
                    subtasks: model.expandedSubtasks,
                    subtaskDetails: model.expandedSubtaskDetails,
                    subtaskInstructions: model.expandedSubtaskInstructions
                ),
                bodySize: style.bodySize,
                foreground: NSColor(style.foreground)
            )
        }
        updateTextKitLiveRow()
    }

    private func updateTextKitLiveRow() {
        guard let ring = textKitLiveRing, let lbl = textKitLiveLabel else { return }
        if model.showsLiveActivity {
            ring.isHidden = false
            ring.configure(color: NSColor(style.muted).withAlphaComponent(0.75),
                           spinning: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            lbl.isHidden = false
            applyTextKitLiveText()
            if model.turnStartedAt != nil, textKitLiveTimer == nil {
                let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.window != nil, self.model.showsLiveActivity else {
                            self?.textKitLiveTimer?.invalidate()
                            self?.textKitLiveTimer = nil
                            return
                        }
                        self.applyTextKitLiveText()
                    }
                }
                RunLoop.main.add(t, forMode: .common)
                textKitLiveTimer = t
            }
        } else {
            ring.isHidden = true
            ring.configure(color: .clear, spinning: false)
            lbl.isHidden = true
            textKitLiveTimer?.invalidate()
            textKitLiveTimer = nil
        }
    }

    private func applyTextKitLiveText() {
        guard let lbl = textKitLiveLabel else { return }
        let base = model.liveActivityLabel
        let muted = NSColor(style.muted)
        let textFont = style.typeface.nsFont(size: style.bodySize)
        if let started = model.turnStartedAt {
            let secs = max(0, Int(Date().timeIntervalSince(started)))
            let attr = NSMutableAttributedString(string: base, attributes: [.font: textFont, .foregroundColor: muted])
            attr.append(NSAttributedString(
                string: String(format: L10n.tr(" · Elapsed %d:%02d"), secs / 60, secs % 60),
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: style.bodySize, weight: .regular), .foregroundColor: muted]
            ))
            lbl.attributedStringValue = attr
        } else {
            lbl.font = textFont
            lbl.textColor = muted
            lbl.stringValue = base
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        guard bounds.width > 1, h > 1 else { return }
        let preference = AgentInspectorPreference.shared
        let target = inspectorFloatingTarget
        if hasInspectorSource && preference.canDock(inPaneWidth: bounds.width) && preference.floatingTarget == target {
            DispatchQueue.main.async {
                AgentInspectorPreference.shared.dismissFloating(for: target)
            }
        }
        let mode = inspectorDisplayMode
        let dockedWidth = mode == .docked ? preference.width(forPaneWidth: bounds.width) : 0
        let w = bounds.width - dockedWidth
        switch mode {
        case .hidden:
            if inspector.floating { inspector.floating = false }
            if !inspector.isHidden { inspector.isHidden = true }
        case .docked:
            if inspector.floating { inspector.floating = false }
            inspector.frame = NSRect(x: w, y: 0, width: dockedWidth, height: h)
            if inspector.isHidden {
                inspector.isHidden = false
                refreshInspector(card: true)
            }
        case .floating:
            if !inspector.floating { inspector.floating = true }
            let cardWidth = preference.floatingWidth(forPaneWidth: bounds.width)
            inspector.frame = AgentSessionInspectorView.floatingFrame(inPaneBounds: bounds, width: cardWidth)
            if subviews.last !== inspector {
                addSubview(inspector, positioned: .above, relativeTo: nil)
            }
            if inspector.isHidden {
                inspector.isHidden = false
                refreshInspector(card: true)
            }
        }

        var topY: CGFloat = 0
        if !historySyncBanner.isHidden {
            historySyncBanner.frame = NSRect(x: 8, y: 8, width: max(1, w - 16), height: 16)
            topY = 32
        }

        let composerH = composerContainer.syncAndLayout(width: w)
        let composerY = max(topY, h - composerH)
        let targetComposerFrame = NSRect(x: 0, y: composerY, width: w, height: composerH)
        if composerContainer.frame != targetComposerFrame {
            composerContainer.frame = targetComposerFrame
        }

        let transcriptBottom = composerY
        let scroll: NSScrollView?
        let frame: NSRect

        if Self.usesTextKit {
            var tkTop = topY
            if let hBtn = textKitHistoryButton, !hBtn.isHidden {
                hBtn.sizeToFit()
                let bw = min(w - 32, ceil(hBtn.frame.width) + 16)
                hBtn.frame = NSRect(x: floor((w - bw) * 0.5), y: tkTop + 6, width: bw, height: 18)
                tkTop += 30
            }
            var tkBottom = transcriptBottom
            if model.showsLiveActivity, let ring = textKitLiveRing, let lbl = textKitLiveLabel {
                let colW = min(style.columnWidth, max(80, w - 32))
                let colX = max(16, floor((w - colW) * 0.5))
                let rowY = max(tkTop, tkBottom - 48)
                ring.frame = NSRect(x: colX + 4, y: rowY + 16, width: 16, height: 16)
                lbl.sizeToFit()
                let lh = ceil(lbl.frame.height)
                lbl.frame = NSRect(x: colX + 30, y: rowY + 12 + floor((24 - lh) * 0.5), width: max(20, colW - 32), height: lh)
                tkBottom = rowY
            }
            scroll = textKitScrollView
            frame = NSRect(x: 0, y: tkTop, width: w, height: max(0, tkBottom - tkTop))
        } else {
            scroll = tableScrollView
            frame = NSRect(x: 0, y: topY, width: w, height: max(0, transcriptBottom - topY))
        }
        if let scroll {
            for fade in [topFade, bottomFade] {
                fade.color = NSColor(style.canvas)
                if fade.superview !== self
                    || (subviews.firstIndex(of: fade) ?? 0) < (subviews.firstIndex(of: scroll) ?? 0) {
                    fade.removeFromSuperview()
                    addSubview(fade, positioned: .above, relativeTo: scroll)
                }
            }
            topFade.frame = NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: MacShell.scrollEdgeFade)
            bottomFade.frame = NSRect(x: frame.minX, y: frame.maxY - MacShell.scrollEdgeFade,
                                      width: frame.width, height: MacShell.scrollEdgeFade)
        }
        if let scroll, scroll.frame != frame {
            // AppKit may notify before it clamps the clip to the new viewport.
            if let controller = transcriptLayout.history.controller {
                controller.performLayoutTransaction { scroll.frame = frame }
            } else {
                scroll.frame = frame
            }
        }

        if !unseenPill.isHidden {
            let ps = unseenPill.frame.size
            unseenPill.frame = NSRect(
                x: floor((w - ps.width) * 0.5),
                y: max(topY + 4, transcriptBottom - 12 - ps.height),
                width: ps.width,
                height: ps.height
            )
        }
    }

    private func tearDownTranscriptOnly() {
        tableCoordinator?.stop()
        tableCoordinator = nil
        tableScrollView?.removeFromSuperview()
        tableScrollView = nil

        textKitLiveTimer?.invalidate()
        textKitLiveTimer = nil
        textKitKeeper?.stop()
        textKitKeeper = nil
        textKitScrollView?.removeFromSuperview()
        textKitScrollView = nil
        textKitHistoryButton?.removeFromSuperview()
        textKitHistoryButton = nil
        textKitLiveRing?.removeFromSuperview()
        textKitLiveRing = nil
        textKitLiveLabel?.removeFromSuperview()
        textKitLiveLabel = nil
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        inspector.floating = false
        inspector.isHidden = true
        inspectorSubscriptions.removeAll()
        inspectorModelSubscription = nil
        preferenceSubscription = nil
        inspectorWidthSubscription = nil
        inspectorFloatingSubscription = nil
        unbindModel(model)
        tearDownTranscriptOnly()
        model.bindBackgroundTaskWindow(nil)
    }
}

final class ComposerFit {
    static let gap: CGFloat = 12
    private static let spacing: CGFloat = 8
    var options: CGFloat = 0
    var hint: CGFloat = 0
    var available: CGFloat = 0

    func wantsCompact(showsHint: Bool) -> Bool? {
        guard options > 0, available > 0 else { return nil }
        var needed = options + Self.spacing + Self.gap
        if showsHint { needed += Self.spacing + hint }
        return needed > available + 0.5
    }
}
