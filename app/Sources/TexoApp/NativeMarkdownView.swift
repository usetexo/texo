import AppKit
import TexoCore
import Observation
import CEFBridge

@MainActor
final class NativeMarkdownRuleView: NSView {
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(AppTheme.hairline).cgColor
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(AppTheme.hairline).setFill()
        bounds.fill()
    }
}

/// Shared bounded component pool across rows in a pane to avoid per-row view hoarding.
@MainActor
final class NativeMarkdownComponentPool {
    let transcriptBodies = TranscriptBodyCache()
    private var proseViews: [AgentProseTextView] = []
    private var tableViews: [AgentNativeTableView] = []
    private var ruleViews: [NativeMarkdownRuleView] = []
    private var fileCards: [AgentFileCardButton] = []

    func takeProse() -> AgentProseTextView {
        proseViews.popLast() ?? AgentProseTextView()
    }

    func giveProse(_ view: AgentProseTextView) {
        view.onOpen = nil
        if view.selectedRange() != NSRange(location: 0, length: 0) {
            view.setSelectedRange(NSRange(location: 0, length: 0))
        }
        if proseViews.count < 16 { proseViews.append(view) }
    }

    func takeTable() -> AgentNativeTableView {
        tableViews.popLast() ?? AgentNativeTableView()
    }

    func giveTable(_ view: AgentNativeTableView) {
        view.onOpen = nil
        if tableViews.count < 8 { tableViews.append(view) }
    }

    func takeRule() -> NativeMarkdownRuleView {
        ruleViews.popLast() ?? NativeMarkdownRuleView(frame: .zero)
    }

    func giveRule(_ view: NativeMarkdownRuleView) {
        if ruleViews.count < 8 { ruleViews.append(view) }
    }

    func takeFileCard(citation: AgentFileCitation) -> AgentFileCardButton {
        if let card = fileCards.popLast() {
            card.citation = citation
            return card
        }
        return AgentFileCardButton(citation: citation)
    }

    func giveFileCard(_ view: AgentFileCardButton) {
        view.onOpen = { _ in }
        if fileCards.count < 8 { fileCards.append(view) }
    }

    func purge() {
        transcriptBodies.removeAll()
        proseViews.removeAll(keepingCapacity: false)
        tableViews.removeAll(keepingCapacity: false)
        ruleViews.removeAll(keepingCapacity: false)
        fileCards.removeAll(keepingCapacity: false)
    }
}

enum NativeMarkdownSegment {
    case prose(AgentProse.Built)
    case flowchart(String, AgentFlowchart)
    case rule
    case table([String], [[String]])
    case fileCitation(AgentFileCitation)
    case image(AgentMarkdownImage)
    case details(AgentMarkdownDetails, Int)
    case visualization(AgentVisualization)

    static func buildSegments(from blocks: [AgentMarkdown.Block], style: AgentProseStyle) -> [NativeMarkdownSegment] {
        guard !blocks.isEmpty else { return [] }
        var out: [NativeMarkdownSegment] = []
        var run: [AgentMarkdown.Block] = []
        func flush() {
            guard !run.isEmpty else { return }
            out.append(.prose(AgentProse.build(run, style: style)))
            run.removeAll(keepingCapacity: true)
        }
        for (idx, block) in blocks.enumerated() {
            switch block {
            case .heading, .paragraph, .code, .bullets, .ordered, .quote:
                run.append(block)
            case .flowchart(let source, let chart):
                flush()
                out.append(.flowchart(source, chart))
            case .rule:
                flush()
                out.append(.rule)
            case .table(let head, let rows):
                flush()
                out.append(.table(head, rows))
            case .fileCitation(let citation):
                flush()
                out.append(.fileCitation(citation))
            case .image(let img):
                flush()
                out.append(.image(img))
            case .details(let det):
                flush()
                out.append(.details(det, idx))
            case .visualization(let viz):
                flush()
                out.append(.visualization(viz))
            }
        }
        flush()
        return out
    }
}

struct NativeMarkdownConfiguration: Equatable {
    var proseStyle: AgentProseStyle
    var isDark: Bool = true
    var visualizationRemote: String? = nil
    var imageDirectory: String? = nil
    var detailsPrefix: String = "body"
    var maxImageSize: NSSize = NSSize(width: 360, height: 300)

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.proseStyle == rhs.proseStyle
            && lhs.isDark == rhs.isDark
            && lhs.visualizationRemote == rhs.visualizationRemote
            && lhs.imageDirectory == rhs.imageDirectory
            && lhs.detailsPrefix == rhs.detailsPrefix
            && lhs.maxImageSize == rhs.maxImageSize
    }
}

/// Pure AppKit Markdown image block (thumbnail + async loader + placeholder + details popover).
@MainActor
final class NativeMarkdownImageBlockView: NSView {
    private let imageFiles: any AgentImageFiles = AgentImageFileService()
    private var loadedImage: NSImage?
    private var originalImage: NSImage?
    private var loadFailure: String?
    private var approvedSource: AgentMarkdownImage?
    private(set) var awaitingUserApproval = false
    private var currentRequest: RequestKey?
    private var reloadID = 0
    private var sourceImage: AgentMarkdownImage?
    private var directory: String?
    private var remote: String?
    private var remoteFiles: any RemoteFileReading = UnavailableRemoteFiles()
    private var maxSize = NSSize(width: 360, height: 300)
    var onHeightChanged: (() -> Void)?

    private var thumbnailButton: NativeImageThumbnailButton?
    private var placeholderView: NativeMarkdownImagePlaceholderView?
    private var loadTask: Task<Void, Never>?
    private(set) var measuredHeight: CGFloat = 56

    private struct RequestKey: Equatable {
        let source: AgentMarkdownImage
        let directory: String?
        let remote: String?
        let reloadID: Int
        let remoteApproved: Bool
    }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func cancelTasks() {
        loadTask?.cancel()
        loadTask = nil
    }

    override func removeFromSuperview() {
        super.removeFromSuperview()
    }

    func configure(
        source: AgentMarkdownImage,
        directory: String?,
        remote: String?,
        remoteFiles: any RemoteFileReading,
        maxSize: NSSize,
        width: CGFloat
    ) -> CGFloat {
        self.sourceImage = source
        self.directory = directory
        self.remote = remote
        self.remoteFiles = remoteFiles
        self.maxSize = maxSize

        let approved = approvedSource == source
        let req = RequestKey(
            source: source, directory: directory, remote: remote,
            reloadID: reloadID, remoteApproved: approved
        )
        if req != currentRequest {
            currentRequest = req
            loadedImage = nil
            originalImage = nil
            loadFailure = nil
            loadTask?.cancel()
            loadTask = nil
            if source.isRemoteHTTP && !approved {
                awaitingUserApproval = true
            } else {
                awaitingUserApproval = false
                loadTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        let loaded = try await AgentMarkdownImageLoader.load(
                            source, directory: directory, remote: remote,
                            files: remoteFiles, allowRemoteFetch: approved
                        )
                        guard !Task.isCancelled, self.currentRequest == req else { return }
                        self.loadedImage = loaded.nsImage
                        self.originalImage = loaded.originalImage
                    } catch {
                        guard !Task.isCancelled, self.currentRequest == req else { return }
                        self.loadFailure = error.localizedDescription
                    }
                    self.syncState()
                }
            }
        }
        return layoutContents(width: width)
    }

    func approveRemoteImageLoad() {
        guard let src = sourceImage else { return }
        approvedSource = src
        reloadID &+= 1
        _ = configure(
            source: src, directory: directory, remote: remote,
            remoteFiles: remoteFiles, maxSize: maxSize, width: max(1, bounds.width)
        )
    }

    private func syncState() {
        let oldH = measuredHeight
        let newH = layoutContents(width: max(1, bounds.width))
        if abs(newH - oldH) > 0.5 {
            onHeightChanged?()
        } else {
            needsLayout = true
            needsDisplay = true
        }
    }

    private func layoutContents(width: CGFloat) -> CGFloat {
        guard let source = sourceImage else { return 56 }
        let availMax = NSSize(width: min(maxSize.width, max(1, width)), height: maxSize.height)
        if let image = loadedImage {
            placeholderView?.removeFromSuperview()
            let thumb = thumbnailButton ?? NativeImageThumbnailButton(frame: .zero)
            if thumb.superview !== self { addSubview(thumb) }
            thumbnailButton = thumb
            let fitted = thumb.configure(image: image, name: source.name, maxSize: availMax) { [weak self] in
                guard let self, let src = self.sourceImage, let current = self.loadedImage else { return }
                let win = self.window
                let dir = self.directory
                let rem = self.remote
                let orig = self.originalImage
                let filesSvc = self.imageFiles
                Task { @MainActor in
                    let url = try? src.resolvedURL(directory: dir, remote: nil)
                    let localFile = rem == nil && url?.isFileURL == true ? url : nil
                    var picture = orig ?? current
                    if let localFile, let full = await filesSvc.original(at: localFile) {
                        picture = full
                    }
                    guard !Task.isCancelled else { return }
                    NativeImagePreviewSheet.present(
                        AgentImagePreviewItem(image: picture, name: src.name, fileURL: localFile),
                        in: win
                    )
                }
            }
            thumb.frame = NSRect(origin: .zero, size: fitted)
            measuredHeight = max(1, fitted.height)
            return measuredHeight
        } else {
            thumbnailButton?.removeFromSuperview()
            let ph = placeholderView ?? NativeMarkdownImagePlaceholderView(frame: .zero)
            if ph.superview !== self { addSubview(ph) }
            placeholderView = ph
            let loc = resolvedLocation(for: source)
            let phWidth = min(availMax.width, max(1, width))
            let waitingHost = awaitingUserApproval ? source.remoteHostDisplay : nil
            let h = ph.configure(
                name: source.name,
                failure: loadFailure,
                awaitingRemoteHost: waitingHost,
                location: loc,
                width: phWidth
            ) { [weak self] in
                guard let self else { return }
                if self.awaitingUserApproval {
                    self.approveRemoteImageLoad()
                    return
                }
                self.reloadID &+= 1
                if let src = self.sourceImage {
                    _ = self.configure(source: src, directory: self.directory, remote: self.remote,
                                       remoteFiles: self.remoteFiles, maxSize: self.maxSize, width: max(1, self.bounds.width))
                }
            }
            ph.frame = NSRect(x: 0, y: 0, width: phWidth, height: h)
            measuredHeight = h
            return h
        }
    }

    override func layout() {
        super.layout()
        _ = layoutContents(width: max(1, bounds.width))
    }

    private func resolvedLocation(for source: AgentMarkdownImage) -> String {
        guard let url = try? source.resolvedURL(directory: directory, remote: nil) else {
            return source.destination.absoluteString
        }
        if url.isFileURL {
            return remote.map { "\($0)：\(url.path)" } ?? url.path
        }
        return url.absoluteString
    }
}

@MainActor
private final class NativeMarkdownImagePlaceholderView: NativeSurfaceView {
    private let iconBox = NativeSurfaceView(frame: .zero)
    private let spinner = NSProgressIndicator()
    private let iconView = NSImageView()
    private let statusLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary, weight: .medium), color: NativePanePalette.text)
    private let nameLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.mutedText, lines: 1, breakMode: .byTruncatingMiddle)
    private let retryButton = NSButton(title: L10n.tr("Retry"), target: nil, action: nil)
    private let infoButton = NativeCustomButton(frame: .zero)
    private var popover: NSPopover?
    private var currentName = ""
    private var currentFailure: String?
    private var currentAwaitingHost: String?
    private var currentLocation = ""
    private var onRetry: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cornerRadius = MacRadius.medium
        fillColor = NSColor(AppTheme.mutedText).withAlphaComponent(0.04)
        borderColor = NSColor(AppTheme.mutedText).withAlphaComponent(0.16)
        borderWidth = 1

        iconBox.cornerRadius = MacRadius.medium
        iconBox.fillColor = NSColor(AppTheme.mutedText).withAlphaComponent(0.08)
        addSubview(iconBox)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        iconBox.addSubview(spinner)

        iconView.image = NativePanePalette.symbol("photo", size: MacType.title, color: .secondaryLabelColor)
        iconBox.addSubview(iconView)

        addSubview(statusLabel)
        addSubview(nameLabel)

        retryButton.isBordered = false
        retryButton.font = .systemFont(ofSize: MacType.secondary)
        retryButton.contentTintColor = NativePanePalette.accent
        retryButton.target = self
        retryButton.action = #selector(retryTapped)
        retryButton.toolTip = L10n.tr("Reload Image")
        addSubview(retryButton)

        infoButton.shapeStyle = .rounded(MacRadius.small)
        infoButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.06)
        infoButton.iconImage = NativePanePalette.symbol("info.circle", size: MacType.list, color: .secondaryLabelColor)
        infoButton.toolTip = L10n.tr("View Image Loading Details")
        infoButton.onTap = { [weak self] in self?.showDetails() }
        addSubview(infoButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(
        name: String,
        failure: String?,
        awaitingRemoteHost: String?,
        location: String,
        width: CGFloat,
        retry: @escaping () -> Void
    ) -> CGFloat {
        currentName = name.isEmpty ? L10n.tr("Image") : name
        currentFailure = failure
        currentAwaitingHost = failure == nil ? awaitingRemoteHost : nil
        currentLocation = location
        onRetry = retry

        let failed = failure != nil
        let awaiting = currentAwaitingHost != nil
        if let host = currentAwaitingHost {
            statusLabel.stringValue = L10n.tr("Remote Image")
            nameLabel.stringValue = L10n.tr("Click to load from %@", host)
            nameLabel.toolTip = location
            retryButton.title = L10n.tr("Load Image")
            retryButton.toolTip = L10n.tr("Load Remote Image")
            retryButton.setAccessibilityLabel(L10n.tr("Load remote image from %@", host))
        } else {
            statusLabel.stringValue = failed ? L10n.tr("Image Unavailable") : L10n.tr("Loading image")
            nameLabel.stringValue = currentName
            nameLabel.toolTip = name
            retryButton.title = L10n.tr("Retry")
            retryButton.toolTip = L10n.tr("Reload Image")
            retryButton.setAccessibilityLabel(L10n.tr("Reload image: %@", name))
        }

        let showsControls = failed || awaiting
        iconView.isHidden = !showsControls
        if showsControls {
            spinner.stopAnimation(nil)
        } else if window != nil {
            spinner.startAnimation(nil)
        }

        retryButton.isHidden = !showsControls
        infoButton.isHidden = !showsControls
        infoButton.accessibilityCustomLabel = L10n.tr("View image loading details: %@", name)

        layoutSubviews(width: width)
        return 56
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, currentFailure == nil, currentAwaitingHost == nil {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        guard currentAwaitingHost != nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), !infoButton.frame.contains(point), !retryButton.frame.contains(point) else {
            return
        }
        onRetry?()
    }

    override func layout() {
        super.layout()
        layoutSubviews(width: bounds.width)
    }

    private func layoutSubviews(width: CGFloat) {
        let h: CGFloat = 56
        iconBox.frame = NSRect(x: 12, y: 12, width: 32, height: 32)
        spinner.frame = NSRect(x: 8, y: 8, width: 16, height: 16)
        iconView.frame = NSRect(x: 6, y: 6, width: 20, height: 20)

        var right = width - 12
        if currentFailure != nil || currentAwaitingHost != nil {
            infoButton.frame = NSRect(x: right - 26, y: (h - 26) * 0.5, width: 26, height: 26)
            right = infoButton.frame.minX - 6
            retryButton.sizeToFit()
            retryButton.frame = NSRect(x: right - retryButton.frame.width, y: floor((h - retryButton.frame.height) * 0.5),
                                       width: retryButton.frame.width, height: retryButton.frame.height)
            right = retryButton.frame.minX - 10
        }
        let textX: CGFloat = 54
        let textW = max(1, right - textX)
        statusLabel.frame = NSRect(x: textX, y: 11, width: textW, height: 16)
        nameLabel.frame = NSRect(x: textX, y: 29, width: textW, height: 16)
    }

    @objc private func retryTapped() { onRetry?() }

    private func showDetails() {
        if let existing = popover, existing.isShown {
            existing.performClose(nil)
            return
        }
        let vc = NSViewController()
        let root = FlippedStackContainer(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let pad: CGFloat = 16
        let cw: CGFloat = 320 - pad * 2
        var y = pad

        let title = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .semibold), color: NativePanePalette.text)
        title.stringValue = L10n.tr("Image Loading Details")
        title.sizeToFit()
        title.frame.origin = NSPoint(x: pad, y: y)
        root.addSubview(title)
        y += title.frame.height + 10

        let detailBody: String
        if let failure = currentFailure, !failure.isEmpty {
            detailBody = FeedbackText.diagnostics(failure)
        } else if let host = currentAwaitingHost {
            detailBody = L10n.tr("Click to load from %@", host)
        } else {
            detailBody = ""
        }
        let combined = "\(currentName)\n\n\(detailBody)\n\n\(FeedbackText.diagnostics(currentLocation))"
        let scroll = NSScrollView(frame: NSRect(x: pad, y: y, width: cw, height: 120))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let tv = NativeSelectableTextView()
        let sz = tv.configure(text: combined, size: 11, mono: true, color: NativePanePalette.mutedText, width: cw - 8)
        tv.frame = NSRect(x: 0, y: 0, width: cw - 8, height: sz.height)
        scroll.documentView = tv
        scroll.frame.size.height = min(160, max(48, sz.height + 4))
        root.addSubview(scroll)
        y += scroll.frame.height + pad

        root.frame.size.height = y
        vc.view = root
        vc.preferredContentSize = root.frame.size

        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        pop.contentSize = vc.preferredContentSize
        pop.show(relativeTo: infoButton.bounds, of: infoButton, preferredEdge: .minY)
        popover = pop
    }
}

/// Pure AppKit `<details>` disclosure block with recursive NativeMarkdownContainerView.
@MainActor
final class NativeMarkdownDetailsBlockView: NSView {
    private let headerButton = DetailsSummaryButton(frame: .zero)
    private var bodyContainer: NativeMarkdownContainerView?
    private var details: AgentMarkdownDetails?
    private var config: NativeMarkdownConfiguration?
    private weak var state: AgentMarkdownDetailsState?
    private var stateKey = ""
    private var isOpen = false
    private var observationGeneration: UInt64 = 0
    private weak var pool: NativeMarkdownComponentPool?
    private var remoteFiles: any RemoteFileReading = UnavailableRemoteFiles()
    private var openURLAction: (URL) -> Void = { _ in }
    var onPreserveReadingPosition: (() -> Void)?
    var onHeightChanged: (() -> Void)?
    private(set) var measuredHeight: CGFloat = 24
    private var headerFrame: NSRect = .zero
    private var bodyFrame: NSRect = .zero

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        headerButton.setAccessibilityIdentifier("markdown-details-summary")
        headerButton.onTap = { [weak self] in self?.toggleOpen() }
        addSubview(headerButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func toggleOpen() {
        guard let state, let details else { return }
        let cur = state.value(stateKey, default: details.defaultExpanded)
        onPreserveReadingPosition?()
        state.set(!cur, for: stateKey)
    }

    func configure(
        details: AgentMarkdownDetails,
        key: String,
        state: AgentMarkdownDetailsState,
        config: NativeMarkdownConfiguration,
        pool: NativeMarkdownComponentPool?,
        remoteFiles: any RemoteFileReading,
        openURL: @escaping (URL) -> Void,
        preserveReadingPosition: (() -> Void)?,
        width: CGFloat
    ) -> CGFloat {
        self.details = details
        self.config = config
        self.pool = pool
        self.remoteFiles = remoteFiles
        self.openURLAction = openURL
        self.onPreserveReadingPosition = preserveReadingPosition

        if self.state !== state || self.stateKey != key {
            self.state = state
            self.stateKey = key
            startObservingState()
        }
        isOpen = state.value(key, default: details.defaultExpanded)
        return layoutContents(width: width)
    }

    private func startObservingState() {
        observationGeneration &+= 1
        let gen = observationGeneration
        guard let state, let details else { return }
        let key = stateKey
        let fallback = details.defaultExpanded
        withObservationTracking {
            _ = state.value(key, default: fallback)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationGeneration == gen else { return }
                self.refreshFromState()
                self.startObservingState()
            }
        }
    }

    private func refreshFromState() {
        guard let state, let details else { return }
        let next = state.value(stateKey, default: details.defaultExpanded)
        guard next != isOpen else { return }
        isOpen = next
        let oldH = measuredHeight
        let newH = layoutContents(width: max(1, bounds.width))
        if abs(newH - oldH) > 0.5 {
            onHeightChanged?()
        } else {
            needsLayout = true
            needsDisplay = true
        }
    }

    private func layoutContents(width: CGFloat) -> CGFloat {
        guard let details, let config else { return 24 }
        let hHeight = headerButton.configure(
            summary: details.summary,
            open: isOpen,
            style: config.proseStyle,
            width: width
        )
        headerFrame = NSRect(x: 0, y: 0, width: width, height: hHeight)
        if headerButton.frame != headerFrame { headerButton.frame = headerFrame }

        if isOpen, let state {
            let child = bodyContainer ?? NativeMarkdownContainerView(frame: .zero)
            if child.superview !== self { addSubview(child) }
            bodyContainer = child
            var childConfig = config
            childConfig.detailsPrefix = stateKey
            child.onIntrinsicHeightChanged = { [weak self] in
                guard let self else { return }
                let prev = self.measuredHeight
                let updated = self.layoutContents(width: max(1, self.bounds.width))
                if abs(updated - prev) > 0.5 { self.onHeightChanged?() }
            }
            let bodyWidth = max(1, width - 16)
            let bodyH = child.configure(
                text: details.body,
                config: childConfig,
                detailsState: state,
                pool: pool,
                remoteFiles: remoteFiles,
                openURL: openURLAction,
                preserveReadingPosition: onPreserveReadingPosition,
                width: bodyWidth,
                resetSelection: false
            )
            bodyFrame = NSRect(x: 16, y: hHeight + 10, width: bodyWidth, height: bodyH)
            if child.frame != bodyFrame { child.frame = bodyFrame }
            measuredHeight = hHeight + 10 + bodyH
        } else {
            bodyContainer?.reset()
            bodyContainer?.removeFromSuperview()
            bodyFrame = .zero
            measuredHeight = hHeight
        }
        return measuredHeight
    }

    override func layout() {
        super.layout()
        if headerButton.frame != headerFrame { headerButton.frame = headerFrame }
        if isOpen, let bodyContainer, bodyContainer.superview === self, bodyContainer.frame != bodyFrame {
            bodyContainer.frame = bodyFrame
        }
    }

    func reset() {
        observationGeneration &+= 1
        state = nil
        stateKey = ""
        bodyContainer?.reset()
        bodyContainer?.removeFromSuperview()
        bodyContainer = nil
    }

    static func estimateHeight(
        details: AgentMarkdownDetails,
        key: String,
        state: AgentMarkdownDetailsState,
        config: NativeMarkdownConfiguration,
        width: CGFloat
    ) -> CGFloat {
        let headerH = DetailsSummaryButton.measureHeight(summary: details.summary, style: config.proseStyle, width: width)
        let open = state.value(key, default: details.defaultExpanded)
        guard open else { return headerH }
        var childConfig = config
        childConfig.detailsPrefix = key
        let bodyH = NativeMarkdownContainerView.measureHeight(
            text: details.body,
            config: childConfig,
            detailsState: state,
            width: max(1, width - 16)
        )
        return headerH + 10 + bodyH
    }
}

@MainActor
private final class DetailsSummaryButton: NSControl {
    var onTap: (() -> Void)?
    private var chevron: NSImage?
    private var attrSummary = NSAttributedString()
    private var textRect: NSRect = .zero

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func buildSummaryAttributed(_ summary: String, style: AgentProseStyle) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let inline = AgentMarkdown.inline(summary)
        return AgentProse.inline(
            inline,
            size: style.bodySize,
            weight: .regular,
            strongWeight: style.strongWeight,
            color: NSColor(style.foreground),
            paragraph: paragraph,
            typeface: style.typeface,
            strongColor: style.strongForeground.map { NSColor($0) }
        )
    }

    static func measureHeight(summary: String, style: AgentProseStyle, width: CGFloat) -> CGFloat {
        let attr = buildSummaryAttributed(summary, style: style)
        let textWidth = max(1, width - 18)
        let sz = AgentTextMeasure.size(attr, width: textWidth)
        return max(20, ceil(sz.height))
    }

    func configure(summary: String, open: Bool, style: AgentProseStyle, width: CGFloat) -> CGFloat {
        let fg = NSColor(style.foreground)
        chevron = NativePanePalette.symbol(open ? "chevron.down" : "chevron.right", size: MacType.footnote, weight: .semibold, color: fg)
        attrSummary = Self.buildSummaryAttributed(summary, style: style)
        let textW = max(1, width - 18)
        let sz = AgentTextMeasure.size(attrSummary, width: textW)
        let h = max(20, ceil(sz.height))
        textRect = NSRect(x: 18, y: max(0, floor((h - sz.height) * 0.5)), width: textW, height: ceil(sz.height))
        setAccessibilityLabel(attrSummary.string)
        setAccessibilityValue(open ? "Expanded" : "Collapsed")
        needsDisplay = true
        return h
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    private var trackingMouseDown = false

    override func mouseDown(with event: NSEvent) {
        trackingMouseDown = true
    }

    override func mouseUp(with event: NSEvent) {
        guard trackingMouseDown else { return }
        trackingMouseDown = false
        if bounds.insetBy(dx: -4, dy: -4).contains(convert(event.locationInWindow, from: nil)) {
            onTap?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onTap?()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        if let chevron {
            let sz = chevron.size
            let cy = max(2, floor((min(20, bounds.height) - sz.height) * 0.5))
            chevron.draw(in: NSRect(x: 1, y: cy, width: sz.width, height: sz.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        if attrSummary.length > 0 {
            AgentTextDrawing.withoutFontSmoothing {
                attrSummary.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
            }
        }
    }
}

/// Pure AppKit HTML Visualization block (`CTXChromiumView` + header + expand sheet).
@MainActor
final class NativeVisualizationBlockView: NativeSurfaceView, CTXChromiumViewDelegate {
    private let loader: any AgentVisualizationLoading = AgentVisualizationFileLoader()
    private var loadedHTML: String?
    private var loadFailure: String?
    private var revision = 0
    private var loadedRevision = -1
    private var requestToken = UUID()
    private let headerIcon = NSImageView()
    private let titleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.text, lines: 1, breakMode: .byTruncatingMiddle)
    private let refreshButton = NativeCustomButton(frame: .zero)
    private let expandButton = NativeCustomButton(frame: .zero)
    private let divider = NativeSurfaceView(frame: .zero)
    private let spinner = NSProgressIndicator()
    private let loadingLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.mutedText)
    private var failureView: NativeSelectableTextView?
    private var webView: CTXChromiumView?
    private var loadedKey: (html: String, revision: Int)?
    private var currentSource: AgentVisualization?
    private var remote: String?
    private var remoteFiles: any RemoteFileReading = UnavailableRemoteFiles()
    private var loadTask: Task<Void, Never>?
    private var lastRevision = -1
    var onHeightChanged: (() -> Void)?
    private(set) var measuredHeight: CGFloat = 100

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cornerRadius = MacRadius.medium
        fillColor = NSColor(AppTheme.surface)
        borderColor = NSColor(AppTheme.hairline)
        borderWidth = 1
        layer?.masksToBounds = true

        headerIcon.image = NativePanePalette.symbol("rectangle.and.hand.point.up.left", size: MacType.secondary, color: NativePanePalette.mutedText)
        addSubview(headerIcon)
        addSubview(titleLabel)

        refreshButton.shapeStyle = .rounded(MacRadius.small)
        refreshButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.06)
        refreshButton.iconImage = NativePanePalette.symbol("arrow.clockwise", size: MacType.secondary, color: NativePanePalette.mutedText)
        refreshButton.toolTip = "Reload Preview File"
        refreshButton.accessibilityCustomLabel = "Refresh Preview"
        refreshButton.onTap = { [weak self] in self?.refreshTapped() }
        addSubview(refreshButton)

        expandButton.shapeStyle = .rounded(MacRadius.small)
        expandButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.06)
        expandButton.iconImage = NativePanePalette.symbol("arrow.up.left.and.arrow.down.right", size: MacType.secondary, color: NativePanePalette.mutedText)
        expandButton.toolTip = "Zoom Preview"
        expandButton.accessibilityCustomLabel = "Zoom Preview"
        expandButton.onTap = { [weak self] in self?.presentExpandedSheet() }
        addSubview(expandButton)

        divider.fillColor = NSColor(AppTheme.hairline)
        addSubview(divider)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)

        loadingLabel.stringValue = L10n.tr("Loading preview…")
        addSubview(loadingLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func refreshTapped() {
        revision &+= 1
        startLoadIfNeeded(force: true)
    }

    private func startLoadIfNeeded(force: Bool = false) {
        guard let source = currentSource else { return }
        if !force, lastRevision == revision { return }
        lastRevision = revision
        let reqRev = revision
        let token = UUID()
        requestToken = token
        loadFailure = nil
        loadTask?.cancel()
        let rem = remote
        let files = remoteFiles
        let fileLoader = loader
        loadTask = Task { @MainActor [weak self] in
            do {
                let value: String
                if let rem {
                    let data = try await files.data(remote: rem, path: source.path, limit: AgentVisualization.byteLimit)
                    value = try await Task.detached(priority: .userInitiated) {
                        try AgentVisualization.decodeHTML(data)
                    }.value
                } else {
                    value = try await fileLoader.load(source)
                }
                guard let self, !Task.isCancelled, self.requestToken == token else { return }
                self.loadedHTML = value
                self.loadedRevision = reqRev
            } catch {
                guard let self, !Task.isCancelled, self.requestToken == token else { return }
                self.loadedHTML = nil
                self.loadFailure = error.localizedDescription
            }
            self?.syncState()
        }
    }

    func configure(
        visualization: AgentVisualization,
        remote: String?,
        remoteFiles: any RemoteFileReading,
        width: CGFloat
    ) -> CGFloat {
        let changed = currentSource != visualization || self.remote != remote
        currentSource = visualization
        self.remote = remote
        self.remoteFiles = remoteFiles
        titleLabel.stringValue = visualization.name
        if changed {
            loadedHTML = nil
            loadFailure = nil
            lastRevision = -1
            startLoadIfNeeded(force: true)
        }
        return layoutContents(width: width)
    }

    private func syncState() {
        let oldH = measuredHeight
        let newH = layoutContents(width: max(1, bounds.width))
        if abs(newH - oldH) > 0.5 {
            onHeightChanged?()
        } else {
            needsLayout = true
        }
    }

    private func layoutContents(width: CGFloat) -> CGFloat {
        guard let viz = currentSource else { return 100 }
        let headerH: CGFloat = 38
        headerIcon.frame = NSRect(x: 10, y: 11, width: 16, height: 16)
        expandButton.frame = NSRect(x: width - 10 - 26, y: 6, width: 26, height: 26)
        expandButton.isEnabled = loadedHTML != nil
        refreshButton.frame = NSRect(x: expandButton.frame.minX - 6 - 26, y: 6, width: 26, height: 26)
        let titleW = max(1, refreshButton.frame.minX - 8 - 32)
        titleLabel.frame = NSRect(x: 32, y: 11, width: titleW, height: 16)
        divider.frame = NSRect(x: 0, y: headerH, width: width, height: 1)

        let contentTop = headerH + 1
        if let failure = loadFailure {
            spinner.stopAnimation(nil)
            loadingLabel.isHidden = true
            webView?.removeFromSuperview()
            let fv = failureView ?? NativeSelectableTextView()
            if fv.superview !== self { addSubview(fv) }
            failureView = fv
            let msg = L10n.tr("Could not load preview\n%@\n%@", failure, viz.path)
            let sz = fv.configure(text: msg, size: 12, lineSpacing: 3, color: NativePanePalette.mutedText, width: max(1, width - 28))
            fv.frame = NSRect(x: 14, y: contentTop + 14, width: max(1, width - 28), height: sz.height)
            measuredHeight = contentTop + 28 + sz.height
        } else if let html = loadedHTML {
            spinner.stopAnimation(nil)
            loadingLabel.isHidden = true
            failureView?.removeFromSuperview()
            let web: CTXChromiumView
            if let existing = webView {
                web = existing
            } else {
                let created = makeVisualizationChromiumView(frame: .zero)
                created.delegate = self
                webView = created
                web = created
            }
            if web.superview !== self { addSubview(web) }
            if loadedKey?.html != html || loadedKey?.revision != loadedRevision {
                loadedKey = (html, loadedRevision)
                web.loadHTML(AgentVisualization.document(html: html))
            }
            let webH: CGFloat = viz.wide ? 560 : 420
            web.frame = NSRect(x: 0, y: contentTop, width: width, height: webH)
            measuredHeight = contentTop + webH
        } else {
            failureView?.removeFromSuperview()
            webView?.removeFromSuperview()
            loadingLabel.isHidden = false
            loadingLabel.sizeToFit()
            let totalW = 16 + 8 + loadingLabel.frame.width
            let startX = max(12, floor((width - totalW) * 0.5))
            spinner.frame = NSRect(x: startX, y: contentTop + 22, width: 16, height: 16)
            if window != nil { spinner.startAnimation(nil) }
            loadingLabel.frame.origin = NSPoint(x: startX + 24, y: contentTop + 22)
            measuredHeight = contentTop + 60
        }
        return measuredHeight
    }

    override func layout() {
        super.layout()
        _ = layoutContents(width: max(1, bounds.width))
    }

    func reset() {
        loadTask?.cancel()
        loadTask = nil
        webView?.stopLoading()
        webView?.delegate = nil
        webView?.closeBrowser()
        webView?.removeFromSuperview()
        webView = nil
        loadedKey = nil
    }

    func chromiumView(_ view: CTXChromiumView, shouldStartNavigationTo url: String, isRedirect _: Bool) -> Bool {
        url.hasPrefix("about:") || url.hasPrefix("data:")
    }

    private func presentExpandedSheet() {
        guard let viz = currentSource, let html = loadedHTML else { return }
        let host = window ?? NSApp.keyWindow ?? NSApp.mainWindow
        let screen = host?.screen?.visibleFrame.size ?? NSScreen.main?.visibleFrame.size ?? NSSize(width: 1200, height: 900)
        let size = NSSize(width: min(viz.wide ? 1100 : 820, floor(screen.width * 0.9)),
                          height: min(800, floor(screen.height * 0.85)))
        let panel = VisualizationSheetPanel(contentRect: NSRect(origin: .zero, size: size),
                                            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let root = FlippedStackContainer(frame: NSRect(origin: .zero, size: size))
        let title = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .medium), color: NativePanePalette.text)
        title.stringValue = viz.name
        title.frame = NSRect(x: 14, y: 12, width: size.width - 100, height: 20)
        title.autoresizingMask = [.width]
        root.addSubview(title)

        let close = NSButton(title: L10n.tr("Close"), target: nil, action: nil)
        close.bezelStyle = .rounded
        close.keyEquivalent = "\u{1b}"
        close.sizeToFit()
        close.frame.origin = NSPoint(x: size.width - 14 - close.frame.width, y: 10)
        close.autoresizingMask = [.minXMargin]
        let expandedWeb = makeVisualizationChromiumView(frame: NSRect(x: 0, y: 45, width: size.width, height: size.height - 45))
        expandedWeb.autoresizingMask = [.width, .height]
        expandedWeb.delegate = self
        expandedWeb.loadHTML(AgentVisualization.document(html: html))
        root.addSubview(expandedWeb)

        let closeTarget = SheetDismissTarget { [weak host, weak panel, weak expandedWeb] in
            expandedWeb?.stopLoading()
            expandedWeb?.delegate = nil
            expandedWeb?.closeBrowser()
            guard let panel else { return }
            if let host, host.sheets.contains(panel) { host.endSheet(panel) }
            else { panel.orderOut(nil) }
        }
        panel.dismissTarget = closeTarget
        close.target = closeTarget
        close.action = #selector(SheetDismissTarget.close)
        root.addSubview(close)

        let div = NativeSurfaceView(frame: NSRect(x: 0, y: 44, width: size.width, height: 1))
        div.fillColor = NativePanePalette.hairline
        div.autoresizingMask = [.width]
        root.addSubview(div)

        panel.contentView = root
        if let host { host.beginSheet(panel) }
        else { panel.center(); panel.makeKeyAndOrderFront(nil) }
    }
}

@MainActor
private final class VisualizationSheetPanel: NSPanel {
    var dismissTarget: SheetDismissTarget?
}

@MainActor
private final class SheetDismissTarget: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func close() { handler() }
}

/// Unified 100% Pure AppKit Markdown container handling all block kinds synchronously.
@MainActor
final class NativeMarkdownContainerView: NSView {
    private var activeEntries: [(view: NSView, frame: NSRect)] = []
    private var activeFlowcharts: [NativeFlowchartView] = []
    private var activeProseViews: [AgentProseTextView] = []
    private var activeTableViews: [AgentNativeTableView] = []
    private var activeRuleViews: [NativeMarkdownRuleView] = []
    private var activeFileCards: [AgentFileCardButton] = []
    private var imageBlocks: [AgentMarkdownImage: NativeMarkdownImageBlockView] = [:]
    private var detailsBlocks: [String: NativeMarkdownDetailsBlockView] = [:]
    private var vizBlocks: [AgentVisualization: NativeVisualizationBlockView] = [:]
    private weak var sharedPool: NativeMarkdownComponentPool?
    private lazy var localPool = NativeMarkdownComponentPool()
    private var pool: NativeMarkdownComponentPool { sharedPool ?? localPool }

    private var cachedParse: (source: String, style: AgentProseStyle, segments: [NativeMarkdownSegment])?
    private var lastApplied: (source: String, config: NativeMarkdownConfiguration, width: CGFloat)?
    private var openURLAction: (URL) -> Void = { _ in }
    private(set) var measuredHeight: CGFloat = 1
    var onIntrinsicHeightChanged: (() -> Void)?

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        for item in activeEntries where item.view.frame != item.frame {
            item.view.frame = item.frame
        }
    }

    func firstProseSelection() -> NSRange? {
        guard let first = activeProseViews.first else { return nil }
        let range = first.selectedRange()
        return range.length > 0 ? range : nil
    }

    func restoreFirstProseSelection(_ range: NSRange) {
        guard let first = activeProseViews.first, range.length > 0 else { return }
        let len = first.textStorage?.length ?? 0
        guard range.location < len else { return }
        let clamped = NSRange(location: range.location, length: min(range.length, len - range.location))
        if clamped.length > 0 {
            first.setSelectedRange(clamped)
        }
    }

    func reset() {
        let p = pool
        for tv in activeProseViews {
            tv.removeFromSuperview()
            p.giveProse(tv)
        }
        activeProseViews.removeAll()
        activeFlowcharts.forEach { $0.removeFromSuperview() }
        activeFlowcharts.removeAll()
        for tb in activeTableViews {
            tb.removeFromSuperview()
            p.giveTable(tb)
        }
        activeTableViews.removeAll()
        for rl in activeRuleViews {
            rl.removeFromSuperview()
            p.giveRule(rl)
        }
        activeRuleViews.removeAll()
        for fc in activeFileCards {
            fc.removeFromSuperview()
            p.giveFileCard(fc)
        }
        activeFileCards.removeAll()
        activeEntries.removeAll()
        imageBlocks.values.forEach { $0.cancelTasks(); $0.removeFromSuperview() }
        imageBlocks.removeAll()
        detailsBlocks.values.forEach { $0.reset(); $0.removeFromSuperview() }
        detailsBlocks.removeAll()
        vizBlocks.values.forEach { $0.reset(); $0.removeFromSuperview() }
        vizBlocks.removeAll()
        cachedParse = nil
        lastApplied = nil
    }

    @discardableResult
    func configure(
        text: String,
        config: NativeMarkdownConfiguration,
        detailsState: AgentMarkdownDetailsState,
        pool: NativeMarkdownComponentPool? = nil,
        remoteFiles: any RemoteFileReading = UnavailableRemoteFiles(),
        openURL: @escaping (URL) -> Void,
        preserveReadingPosition: (() -> Void)? = nil,
        width: CGFloat,
        resetSelection: Bool = false
    ) -> CGFloat {
        if let pool { self.sharedPool = pool }
        let clampedWidth = max(1, width)
        let segments: [NativeMarkdownSegment]
        if let cached = cachedParse, cached.source == text, cached.style == config.proseStyle {
            segments = cached.segments
        } else {
            let blocks = AgentMarkdown.parse(text)
            segments = NativeMarkdownSegment.buildSegments(from: blocks, style: config.proseStyle)
            cachedParse = (text, config.proseStyle, segments)
        }
        return configureSegments(
            segments: segments,
            sourceText: text,
            config: config,
            detailsState: detailsState,
            pool: pool,
            remoteFiles: remoteFiles,
            openURL: openURL,
            preserveReadingPosition: preserveReadingPosition,
            width: clampedWidth,
            resetSelection: resetSelection
        )
    }

    @discardableResult
    func configureSegments(
        segments: [NativeMarkdownSegment],
        sourceText: String = "",
        config: NativeMarkdownConfiguration,
        detailsState: AgentMarkdownDetailsState,
        pool: NativeMarkdownComponentPool? = nil,
        remoteFiles: any RemoteFileReading = UnavailableRemoteFiles(),
        openURL: @escaping (URL) -> Void,
        preserveReadingPosition: (() -> Void)? = nil,
        width: CGFloat,
        resetSelection: Bool = false
    ) -> CGFloat {
        if let pool { self.sharedPool = pool }
        self.openURLAction = openURL
        let clampedWidth = max(1, width)

        activeEntries.removeAll(keepingCapacity: true)
        var proseCursor = 0
        var chartCursor = 0
        var tableCursor = 0
        var ruleCursor = 0
        var fileCardCursor = 0

        var usedImages: Set<AgentMarkdownImage> = []
        var usedDetails: Set<String> = []
        var usedViz: Set<AgentVisualization> = []

        let gap = config.proseStyle.componentSpacing ?? AgentContentSpacing.component
        var y: CGFloat = 0
        let p = self.pool

        for (index, segment) in segments.enumerated() {
            if index > 0 { y += gap }
            switch segment {
            case .prose(let built):
                let tv: AgentProseTextView
                if proseCursor < activeProseViews.count {
                    tv = activeProseViews[proseCursor]
                } else {
                    tv = p.takeProse()
                    activeProseViews.append(tv)
                }
                proseCursor += 1
                tv.isVerticallyResizable = false
                if let container = tv.textContainer {
                    container.widthTracksTextView = false
                    let targetSize = NSSize(width: clampedWidth, height: .greatestFiniteMagnitude)
                    if container.size != targetSize { container.size = targetSize }
                }
                tv.onOpen = openURL
                tv.apply(built)
                if resetSelection, tv.selectedRange() != NSRange(location: 0, length: 0) {
                    tv.setSelectedRange(NSRange(location: 0, length: 0))
                }
                let sz = tv.measure(width: clampedWidth)
                let h = max(1, sz.height)
                let frame = NSRect(x: 0, y: y, width: clampedWidth, height: h)
                if tv.frame != frame { tv.frame = frame }
                if tv.superview !== self { addSubview(tv) }
                activeEntries.append((tv, frame))
                y += h

            case .flowchart(let source, let chart):
                if chartCursor == activeFlowcharts.count {
                    let view = NativeFlowchartView(frame: .zero)
                    activeFlowcharts.append(view)
                    addSubview(view)
                }
                let view = activeFlowcharts[chartCursor]
                chartCursor += 1
                let layout = FlowchartLayout(chart, width: clampedWidth)
                let frame = NSRect(x: 0, y: y, width: clampedWidth, height: layout.height)
                view.frame = frame
                view.configure(source: source, layout: layout)
                activeEntries.append((view, frame))
                y += layout.height

            case .rule:
                let rule: NativeMarkdownRuleView
                if ruleCursor < activeRuleViews.count {
                    rule = activeRuleViews[ruleCursor]
                } else {
                    rule = p.takeRule()
                    activeRuleViews.append(rule)
                }
                ruleCursor += 1
                let frame = NSRect(x: 0, y: y + 3, width: clampedWidth, height: 1)
                if rule.frame != frame { rule.frame = frame }
                rule.needsDisplay = true
                if rule.superview !== self { addSubview(rule) }
                activeEntries.append((rule, frame))
                y += 7

            case .table(let head, let rows):
                let table: AgentNativeTableView
                if tableCursor < activeTableViews.count {
                    table = activeTableViews[tableCursor]
                } else {
                    table = p.takeTable()
                    activeTableViews.append(table)
                }
                tableCursor += 1
                table.configure(
                    head: head, rows: rows,
                    typeface: config.proseStyle.typeface,
                    scheme: config.isDark ? .dark : .light,
                    strongWeight: config.proseStyle.strongWeight,
                    strongForeground: config.proseStyle.strongForeground
                )
                table.onOpen = openURL
                let h = max(1, table.metrics(width: clampedWidth).height)
                let frame = NSRect(x: 0, y: y, width: clampedWidth, height: h)
                if table.frame != frame { table.frame = frame }
                if table.superview !== self { addSubview(table) }
                activeEntries.append((table, frame))
                y += h

            case .fileCitation(let citation):
                let card: AgentFileCardButton
                if fileCardCursor < activeFileCards.count {
                    card = activeFileCards[fileCardCursor]
                    card.citation = citation
                } else {
                    card = p.takeFileCard(citation: citation)
                    activeFileCards.append(card)
                }
                fileCardCursor += 1
                card.onOpen = { [weak self] url in self?.openURLAction(url) }
                let sz = AgentFileCardButton.size(width: clampedWidth)
                let frame = NSRect(x: 0, y: y, width: sz.width, height: sz.height)
                if card.frame != frame { card.frame = frame }
                if card.superview !== self { addSubview(card) }
                activeEntries.append((card, frame))
                y += sz.height

            case .image(let imgSource):
                usedImages.insert(imgSource)
                let imgView = imageBlocks[imgSource] ?? NativeMarkdownImageBlockView(frame: .zero)
                imageBlocks[imgSource] = imgView
                imgView.onHeightChanged = { [weak self] in
                    guard let self else { return }
                    self.recalculatePositionsAndNotify()
                }
                if imgView.superview !== self { addSubview(imgView) }
                let h = max(1, imgView.configure(
                    source: imgSource,
                    directory: config.imageDirectory,
                    remote: config.visualizationRemote,
                    remoteFiles: remoteFiles,
                    maxSize: config.maxImageSize,
                    width: clampedWidth
                ))
                let frame = NSRect(x: 0, y: y, width: clampedWidth, height: h)
                if imgView.frame != frame { imgView.frame = frame }
                activeEntries.append((imgView, frame))
                y += h

            case .details(let det, let blockIndex):
                let key = "\(config.detailsPrefix).\(blockIndex)"
                usedDetails.insert(key)
                let detView = detailsBlocks[key] ?? NativeMarkdownDetailsBlockView(frame: .zero)
                detailsBlocks[key] = detView
                detView.onHeightChanged = { [weak self] in
                    guard let self else { return }
                    self.recalculatePositionsAndNotify()
                }
                if detView.superview !== self { addSubview(detView) }
                let h = max(1, detView.configure(
                    details: det,
                    key: key,
                    state: detailsState,
                    config: config,
                    pool: p,
                    remoteFiles: remoteFiles,
                    openURL: openURL,
                    preserveReadingPosition: preserveReadingPosition,
                    width: clampedWidth
                ))
                let frame = NSRect(x: 0, y: y, width: clampedWidth, height: h)
                if detView.frame != frame { detView.frame = frame }
                activeEntries.append((detView, frame))
                y += h

            case .visualization(let vizSource):
                usedViz.insert(vizSource)
                let vizView = vizBlocks[vizSource] ?? NativeVisualizationBlockView(frame: .zero)
                vizBlocks[vizSource] = vizView
                vizView.onHeightChanged = { [weak self] in
                    guard let self else { return }
                    self.recalculatePositionsAndNotify()
                }
                if vizView.superview !== self { addSubview(vizView) }
                let h = max(1, vizView.configure(
                    visualization: vizSource,
                    remote: config.visualizationRemote,
                    remoteFiles: remoteFiles,
                    width: clampedWidth
                ))
                let frame = NSRect(x: 0, y: y, width: clampedWidth, height: h)
                if vizView.frame != frame { vizView.frame = frame }
                activeEntries.append((vizView, frame))
                y += h
            }
        }

        while activeFlowcharts.count > chartCursor {
            activeFlowcharts.removeLast().removeFromSuperview()
        }
        while activeProseViews.count > proseCursor, let tv = activeProseViews.popLast() {
            tv.removeFromSuperview()
            p.giveProse(tv)
        }
        while activeTableViews.count > tableCursor, let tb = activeTableViews.popLast() {
            tb.removeFromSuperview()
            p.giveTable(tb)
        }
        while activeRuleViews.count > ruleCursor, let rl = activeRuleViews.popLast() {
            rl.removeFromSuperview()
            p.giveRule(rl)
        }
        while activeFileCards.count > fileCardCursor, let fc = activeFileCards.popLast() {
            fc.removeFromSuperview()
            p.giveFileCard(fc)
        }

        for (k, v) in imageBlocks where !usedImages.contains(k) {
            v.cancelTasks()
            v.removeFromSuperview()
            imageBlocks.removeValue(forKey: k)
        }
        for (k, v) in detailsBlocks where !usedDetails.contains(k) {
            v.reset()
            v.removeFromSuperview()
            detailsBlocks.removeValue(forKey: k)
        }
        for (k, v) in vizBlocks where !usedViz.contains(k) {
            v.reset()
            v.removeFromSuperview()
            vizBlocks.removeValue(forKey: k)
        }

        lastApplied = (sourceText, config, clampedWidth)
        measuredHeight = max(1, ceil(y))
        invalidateIntrinsicContentSize()
        return measuredHeight
    }

    private func recalculatePositionsAndNotify() {
        let gap = lastApplied?.config.proseStyle.componentSpacing ?? AgentContentSpacing.component
        var y: CGFloat = 0
        for i in activeEntries.indices {
            if i > 0 { y += gap }
            let v = activeEntries[i].view
            let h: CGFloat
            if let img = v as? NativeMarkdownImageBlockView {
                h = img.measuredHeight
            } else if let det = v as? NativeMarkdownDetailsBlockView {
                h = det.measuredHeight
            } else if let viz = v as? NativeVisualizationBlockView {
                h = viz.measuredHeight
            } else if v is NativeMarkdownRuleView {
                let frame = NSRect(x: 0, y: y + 3, width: activeEntries[i].frame.width, height: 1)
                activeEntries[i].frame = frame
                if v.frame != frame { v.frame = frame }
                y += 7
                continue
            } else {
                h = activeEntries[i].frame.height
            }
            let frame = NSRect(x: activeEntries[i].frame.minX, y: y, width: activeEntries[i].frame.width, height: h)
            activeEntries[i].frame = frame
            if v.frame != frame { v.frame = frame }
            y += h
        }
        let nextH = max(1, ceil(y))
        if abs(nextH - measuredHeight) > 0.5 {
            measuredHeight = nextH
            invalidateIntrinsicContentSize()
            onIntrinsicHeightChanged?()
        } else {
            needsLayout = true
        }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: measuredHeight)
    }

    private static let measureTable = AgentNativeTableView()

    static func measureHeight(
        text: String,
        config: NativeMarkdownConfiguration,
        detailsState: AgentMarkdownDetailsState,
        width: CGFloat
    ) -> CGFloat {
        let blocks = AgentMarkdown.parse(text)
        let segments = NativeMarkdownSegment.buildSegments(from: blocks, style: config.proseStyle)
        return measureSegmentsHeight(segments: segments, config: config, detailsState: detailsState, width: width)
    }

    static func measureSegmentsHeight(
        segments: [NativeMarkdownSegment],
        config: NativeMarkdownConfiguration,
        detailsState: AgentMarkdownDetailsState,
        width: CGFloat
    ) -> CGFloat {
        guard !segments.isEmpty else { return 1 }
        let clampedWidth = max(1, width)
        let gap = config.proseStyle.componentSpacing ?? AgentContentSpacing.component
        var y: CGFloat = 0
        for (index, segment) in segments.enumerated() {
            if index > 0 { y += gap }
            switch segment {
            case .prose(let built):
                let h: CGFloat
                if built.text.length == 0 {
                    h = 0
                } else {
                    let raw = AgentTextMeasure.size(built.text, width: clampedWidth)
                    h = max(0, raw.height - built.trailing + built.leading + built.bottomInset)
                }
                y += max(1, h)
            case .flowchart(_, let chart):
                y += FlowchartLayout(chart, width: clampedWidth).height
            case .rule:
                y += 7
            case .table(let head, let rows):
                measureTable.configure(
                    head: head, rows: rows,
                    typeface: config.proseStyle.typeface,
                    scheme: config.isDark ? .dark : .light,
                    strongWeight: config.proseStyle.strongWeight,
                    strongForeground: config.proseStyle.strongForeground
                )
                y += max(1, measureTable.metrics(width: clampedWidth).height)
            case .fileCitation:
                y += AgentFileCardButton.height
            case .image:
                y += 56
            case .details(let det, let blockIndex):
                let key = "\(config.detailsPrefix).\(blockIndex)"
                y += NativeMarkdownDetailsBlockView.estimateHeight(
                    details: det, key: key, state: detailsState, config: config, width: clampedWidth
                )
            case .visualization(let viz):
                y += 39 + (viz.wide ? 560 : 420)
            }
        }
        return max(1, ceil(y))
    }
}
