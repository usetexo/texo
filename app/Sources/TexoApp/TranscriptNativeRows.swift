import SwiftUI
import AppKit
import TexoCore

@MainActor
struct TranscriptRowCallbacks {
    var toggleGroup: (UInt64) -> Void = { _ in }
    var toggleTool: (UInt64) -> Void = { _ in }
    var toggleReasoning: (UInt64) -> Void = { _ in }
    var togglePlan: (UInt64) -> Void = { _ in }
    var toggleSubtasks: (UInt64) -> Void = { _ in }
    var toggleSubtask: (UInt64, Int, Bool) -> Void = { _, _, _ in }
    var loadEarlier: () -> Void = {}
    var lookupImage: (String) -> NSImage? = { _ in nil }
    var requestLoadImage: (String, String) -> Void = { _, _ in }
    var openUserImage: (String, String, NSImage) -> Void = { _, _, _ in }
    var openURL: (URL) -> Void = { _ in }
    var preserveReadingPosition: () -> Void = {}
    var detailsState: AgentMarkdownDetailsState = AgentMarkdownDetailsState()
    var remoteFiles: any RemoteFileReading = UnavailableRemoteFiles()
    var cwd: String? = nil
    var agentRemote: String? = nil
}

// MARK: - History & Empty Rows

@MainActor
final class TranscriptHistoryRowView: NSView {
    private let button = TranscriptHistoryButton.Control()
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func cellHeight(style: TranscriptProseStyle) -> CGFloat {
        max(1, ceil(24 + style.gap))
    }

    func configure(loading: Bool, error: String?, enabled: Bool, style: TranscriptProseStyle, width: CGFloat, activate: @escaping () -> Void) -> CGFloat {
        let palette = NativePanePalette.resolve(AgentPaneStyle.current)
        button.title = loading ? "Loading…" : error == nil ? "Load Earlier Messages" : "Failed to load; click to retry"
        button.isEnabled = !loading && enabled
        button.contentTintColor = error == nil ? palette.muted : palette.attention
        button.toolTip = error ?? "Scroll up to load earlier messages, or click to load"
        button.activate = activate
        button.sizeToFit()
        let bw = min(width, ceil(button.frame.width) + 16)
        let bh: CGFloat = 24
        button.frame = NSRect(x: floor((width - bw) * 0.5), y: 0, width: bw, height: bh)
        return bh
    }
}

@MainActor
final class TranscriptEmptyRowView: NSView {
    private let label = NativeLabel.make(font: .systemFont(ofSize: MacType.body), color: NativePanePalette.mutedText, lines: 1)
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.stringValue = L10n.tr("Say something to start the conversation.")
        label.alignment = .center
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func cellHeight(style: TranscriptProseStyle) -> CGFloat {
        let font = style.prose.typeface.nsFont(size: style.prose.bodySize)
        let h = ceil(font.ascender - font.descender + font.leading)
        return max(1, ceil(80 + max(18, h) + style.gap))
    }

    func configure(style: TranscriptProseStyle, width: CGFloat) -> CGFloat {
        let palette = NativePanePalette.resolve(AgentPaneStyle.current)
        let font = style.prose.typeface.nsFont(size: style.prose.bodySize)
        label.font = font
        label.textColor = palette.muted
        label.sizeToFit()
        let lh = max(18, ceil(label.frame.height))
        label.frame = NSRect(x: 0, y: 80, width: width, height: lh)
        return 80 + lh
    }
}

// MARK: - Rich User Row (Attachments / Delivery Status / Fallback)

@MainActor
final class NativeMessageFileCardView: NativeSurfaceView {
    private var file: TranscriptRowSnapshot.FileSlot?
    private let openService: any AgentAttachmentOpening = AgentAttachmentOpenService()
    private var opening = false
    private var openError: String?
    private let iconBg = NativeSurfaceView(frame: .zero)
    private let iconView = NSImageView()
    private let nameLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.list), color: NativePanePalette.text, lines: 2, breakMode: .byTruncatingMiddle)
    private let kindLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 1)
    private let openGlyph = NSImageView()
    private lazy var feedbackButton = NativeLocalFeedbackButton(frame: .zero)
    private var remoteFiles: any RemoteFileReading = UnavailableRemoteFiles()
    private var onOpenURL: (URL) -> Void = { _ in }
    private var trackingMouseDown = false
    private var hovered = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        borderWidth = 1
        iconBg.cornerRadius = MacRadius.medium
        addSubview(iconBg)
        addSubview(iconView)
        addSubview(nameLabel)
        addSubview(kindLabel)
        addSubview(openGlyph)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var openable: Bool { file?.url != nil || file?.remote != nil }

    static func fileKind(for name: String) -> (icon: String, label: String) {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "zip", "7z", "rar", "tar", "gz", "bz2", "xz":
            return ("doc.zipper", L10n.tr("%@ archive", ext.uppercased()))
        case "pdf":
            return ("doc.richtext", "PDF Document")
        case "md", "txt", "rtf", "doc", "docx":
            return ("doc.text", ext.isEmpty ? "Text Document" : L10n.tr("%@ document", ext.uppercased()))
        case "csv", "tsv", "xls", "xlsx":
            return ("tablecells", L10n.tr("%@ spreadsheet", ext.uppercased()))
        case "json", "yaml", "yml", "toml", "xml", "py", "rs", "swift", "js", "ts", "tsx", "jsx", "sh":
            return ("chevron.left.forwardslash.chevron.right", L10n.tr("%@ file", ext.uppercased()))
        default:
            return ("doc", ext.isEmpty ? "File Attachment" : L10n.tr("%@ file", ext.uppercased()))
        }
    }

    static func estimateHeight(file: TranscriptRowSnapshot.FileSlot, pane: AgentPaneStyle, width: CGFloat) -> CGFloat {
        let clampedW = min(340, max(120, width))
        let textW = max(40, clampedW - 10 - 36 - 10 - 34)
        let nameFont = pane.typeface.nsFont(size: pane.bodySize - 1)
        let singleLineH = ceil(nameFont.ascender - nameFont.descender + nameFont.leading)
        let measured = NativePlainTextMeasure.size(text: file.name, font: nameFont, width: textW)
        let clampedNameH = min(singleLineH * 2 + 2, measured.height)
        let kindFont = pane.typeface.nsFont(size: pane.tinySize)
        let kindH = ceil(kindFont.ascender - kindFont.descender + kindFont.leading)
        let textStackH = clampedNameH + 4 + kindH
        return max(60, ceil(max(40, textStackH) + 20))
    }

    func configure(
        file: TranscriptRowSnapshot.FileSlot,
        pane: AgentPaneStyle,
        remoteFiles: any RemoteFileReading,
        openURL: @escaping (URL) -> Void,
        width: CGFloat
    ) -> NSSize {
        self.file = file
        self.remoteFiles = remoteFiles
        self.onOpenURL = openURL

        let palette = NativePanePalette.resolve(pane)
        cornerRadius = pane.radius
        fillColor = hovered && openable ? palette.hover : palette.card
        borderColor = palette.border

        iconBg.fillColor = palette.messageSurface
        let kind = Self.fileKind(for: file.name)
        iconView.image = NativePanePalette.symbol(kind.icon, size: 18, color: palette.muted)

        nameLabel.font = pane.typeface.nsFont(size: pane.bodySize - 1)
        nameLabel.textColor = palette.foreground
        nameLabel.stringValue = file.name

        kindLabel.font = pane.typeface.nsFont(size: pane.tinySize)
        kindLabel.textColor = palette.muted
        kindLabel.stringValue = kind.label

        openGlyph.image = NativePanePalette.symbol("arrow.up.forward", size: MacType.footnote, color: palette.muted)

        toolTip = file.name + "\n" + (file.unavailableReason
            ?? (file.remote == nil ? "Click to open; right-click to copy the path or link"
                : L10n.tr("Attachment on %@. Click to retrieve and open it on this Mac.", file.remote?.remote ?? L10n.tr("Remote"))))
        setAccessibilityLabel(L10n.tr("Open attachment: %@", file.name))

        let cardW = min(340, max(120, width))
        let cardH = Self.estimateHeight(file: file, pane: pane, width: cardW)
        layoutInternal(size: NSSize(width: cardW, height: cardH))
        syncState()
        return NSSize(width: cardW, height: cardH)
    }

    private func syncState() {
        if let err = openError {
            openGlyph.isHidden = true
            if feedbackButton.superview !== self { addSubview(feedbackButton) }
            feedbackButton.configure(
                title: "Couldn't open the attachment",
                error: err,
                recoveryTitle: "Retry Opening",
                recover: { [weak self] in self?.triggerOpen() }
            )
            feedbackButton.isHidden = false
        } else {
            feedbackButton.isHidden = true
            openGlyph.isHidden = !openable
        }
        needsLayout = true
    }

    private func layoutInternal(size: NSSize) {
        let iconY = floor((size.height - 40) * 0.5)
        iconBg.frame = NSRect(x: 10, y: iconY, width: 36, height: 40)
        iconView.frame = NSRect(x: 10 + 7, y: iconY + 9, width: 22, height: 22)

        let textX: CGFloat = 56
        let textW = max(20, size.width - textX - 34)
        let nameSz = nameLabel.sizeThatFits(NSSize(width: textW, height: 44))
        let kindSz = kindLabel.sizeThatFits(NSSize(width: textW, height: 20))
        let totalTextH = ceil(nameSz.height) + 4 + ceil(kindSz.height)
        let textTop = max(8, floor((size.height - totalTextH) * 0.5))
        nameLabel.frame = NSRect(x: textX, y: textTop, width: textW, height: ceil(nameSz.height))
        kindLabel.frame = NSRect(x: textX, y: textTop + ceil(nameSz.height) + 4, width: textW, height: ceil(kindSz.height))

        let trailingRect = NSRect(x: size.width - 30, y: floor((size.height - 24) * 0.5), width: 24, height: 24)
        openGlyph.frame = trailingRect.insetBy(dx: 6, dy: 6)
        if feedbackButton.superview === self {
            feedbackButton.frame = trailingRect
        }
    }

    override func layout() {
        super.layout()
        layoutInternal(size: bounds.size)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        if openable {
            fillColor = NativePanePalette.resolve(AgentPaneStyle.current).hover
        }
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        fillColor = NativePanePalette.resolve(AgentPaneStyle.current).card
    }

    override func resetCursorRects() {
        if openable { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseDown(with event: NSEvent) {
        guard openable, !opening else { return }
        trackingMouseDown = true
    }

    override func mouseUp(with event: NSEvent) {
        guard trackingMouseDown else { return }
        trackingMouseDown = false
        if openable, !opening, bounds.insetBy(dx: -4, dy: -4).contains(convert(event.locationInWindow, from: nil)) {
            triggerOpen()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard openable, !opening else { return false }
        triggerOpen()
        return true
    }

    private func triggerOpen() {
        guard let file, openable, !opening else { return }
        opening = true
        let files = remoteFiles
        let open = onOpenURL
        let svc = openService
        Task { @MainActor [weak self] in
            defer {
                self?.opening = false
                self?.syncState()
            }
            do {
                let url: URL
                if let source = file.url {
                    url = try await svc.openingURL(for: source, name: file.name)
                } else if let remote = file.remote {
                    url = try await svc.openingURL(for: remote, name: file.name, files: files)
                } else {
                    return
                }
                self?.openError = nil
                open(url)
            } catch {
                if !FeedbackText.isCancellation(error) {
                    let hint = file.remote == nil ? "Make sure the file is still in the session directory, then retry." : "That machine may be offline; reconnect and try again."
                    self?.openError = L10n.tr("Could not open attachment. %@\n%@", hint, error.localizedDescription)
                }
            }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let file else { return nil }
        let menu = TexoMenu.make("Attachment")
        menu.addSection("Open")
        let openItem = NSMenuItem(title: L10n.tr("Open Attachment"), action: #selector(ctxOpenAttachment), keyEquivalent: "")
        openItem.target = self
        openItem.isEnabled = openable && !opening
        menu.addItem(openItem)

        menu.addSection("Copy")
        let pathItem = NSMenuItem(title: L10n.tr("Copy File Path"), action: #selector(ctxCopyFilePath), keyEquivalent: "")
        pathItem.target = self
        pathItem.isEnabled = file.url != nil
        menu.addItem(pathItem)

        let linkItem = NSMenuItem(title: L10n.tr("Copy File Link"), action: #selector(ctxCopyFileLink), keyEquivalent: "")
        linkItem.target = self
        linkItem.isEnabled = file.url != nil
        menu.addItem(linkItem)

        let nameItem = NSMenuItem(title: L10n.tr("Copy File Name"), action: #selector(ctxCopyFileName), keyEquivalent: "")
        nameItem.target = self
        nameItem.isEnabled = true
        menu.addItem(nameItem)

        if let reason = file.unavailableReason {
            menu.addSection("Details")
            let reasonItem = NSMenuItem(title: reason, action: nil, keyEquivalent: "")
            reasonItem.isEnabled = false
            menu.addItem(reasonItem)
        }
        return menu
    }

    @objc private func ctxOpenAttachment() { triggerOpen() }
    @objc private func ctxCopyFilePath() {
        guard let path = file?.url?.path else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
    @objc private func ctxCopyFileLink() {
        guard let str = file?.url?.absoluteString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(str, forType: .string)
    }
    @objc private func ctxCopyFileName() {
        guard let name = file?.name else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(name, forType: .string)
    }
}

@MainActor
private final class UserImageChipPlaceholder: NativeSurfaceView {
    private let icon = NSImageView()
    private let label = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 1, breakMode: .byTruncatingMiddle)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = NativePanePalette.text.withAlphaComponent(0.05)
        addSubview(icon)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(name: String, pane: AgentPaneStyle, maxWidth: CGFloat) -> NSSize {
        let palette = NativePanePalette.resolve(pane)
        icon.image = NativePanePalette.symbol("photo", size: MacType.caption, color: palette.muted)
        label.font = pane.typeface.nsFont(size: pane.tinySize)
        label.textColor = palette.muted
        label.stringValue = name
        label.sizeToFit()
        let textW = min(max(24, maxWidth - 34), ceil(label.frame.width))
        let h: CGFloat = 24
        let w = textW + 32
        cornerRadius = h * 0.5
        icon.frame = NSRect(x: 8, y: 5, width: 14, height: 14)
        label.frame = NSRect(x: 24, y: floor((h - ceil(label.frame.height)) * 0.5), width: textW, height: ceil(label.frame.height))
        return NSSize(width: w, height: h)
    }
}

@MainActor
final class TranscriptUserRichRowView: NSView {
    private var thumbnails: [String: NativeImageThumbnailButton] = [:]
    private var placeholders: [String: UserImageChipPlaceholder] = [:]
    private var requestedLoads: Set<String> = []
    private var fileCards: [String: NativeMessageFileCardView] = [:]
    private var bubbleSurface: NativeSurfaceView?
    private var bubbleTextView: NativeSelectableTextView?
    private var deliveryLabel: NSTextField?

    override var isFlipped: Bool { true }

    func reset() {
        thumbnails.values.forEach { $0.removeFromSuperview() }
        thumbnails.removeAll()
        placeholders.values.forEach { $0.removeFromSuperview() }
        placeholders.removeAll()
        requestedLoads.removeAll()
        fileCards.values.forEach { $0.removeFromSuperview() }
        fileCards.removeAll()
        bubbleTextView?.removeFromSuperview()
        bubbleSurface?.removeFromSuperview()
        deliveryLabel?.removeFromSuperview()
    }

    static func cellHeight(
        message: TranscriptRowSnapshot.Message,
        style: TranscriptProseStyle,
        lookupImage: (String) -> NSImage?,
        columnWidth: CGFloat
    ) -> CGFloat {
        let pane = AgentPaneStyle.current
        let turnGap = style.userBubble?.turnGap ?? pane.turnGap
        let maxStackW = max(80, min(columnWidth - 24, floor(style.columnWidth * 0.8)))
        var y: CGFloat = turnGap
        var items = 0

        if !message.images.isEmpty {
            var sizes: [NSSize] = []
            for slot in message.images {
                if slot.ready, let img = lookupImage(slot.id) {
                    sizes.append(NativeImageThumbnailButton.fittedSize(for: img, maxSize: NSSize(width: 200, height: 160)))
                } else {
                    let font = pane.typeface.nsFont(size: pane.tinySize)
                    let tw = min(max(24, maxStackW - 34), ceil((slot.name as NSString).size(withAttributes: [.font: font]).width))
                    sizes.append(NSSize(width: tw + 32, height: 24))
                }
            }
            let totalRowW = sizes.reduce(0) { $0 + $1.width } + CGFloat(max(0, sizes.count - 1)) * 6
            if totalRowW <= maxStackW {
                y += sizes.map(\.height).max() ?? 24
            } else {
                y += sizes.reduce(0) { $0 + $1.height } + CGFloat(max(0, sizes.count - 1)) * 6
            }
            items += 1
        }

        if !message.files.isEmpty {
            if items > 0 { y += 8 }
            let cardMaxW = min(340, maxStackW)
            for (idx, f) in message.files.enumerated() {
                if idx > 0 { y += 6 }
                y += NativeMessageFileCardView.estimateHeight(file: f, pane: pane, width: cardMaxW)
            }
            items += 1
        }

        if !message.text.isEmpty {
            if items > 0 { y += 8 }
            let font = pane.typeface.nsFont(size: style.prose.bodySize)
            let innerMaxW = max(1, maxStackW - 24)
            let sz = NativePlainTextMeasure.size(
                text: message.text,
                font: font,
                lineSpacing: style.prose.lineSpacing,
                typeface: style.prose.typeface,
                width: innerMaxW
            )
            y += ceil(sz.height) + 24
            items += 1
        }

        if message.deliveryStatus != nil {
            if items > 0 { y += 8 }
            let font = NSFont.systemFont(ofSize: MacType.caption)
            y += ceil(font.ascender - font.descender + font.leading)
        }

        return max(1, ceil(y + style.gap))
    }

    func configure(
        message: TranscriptRowSnapshot.Message,
        style: TranscriptProseStyle,
        callbacks: TranscriptRowCallbacks,
        width: CGFloat
    ) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        let turnGap = style.userBubble?.turnGap ?? pane.turnGap
        let maxStackW = max(80, min(width - 24, floor(style.columnWidth * 0.8)))

        var y: CGFloat = turnGap
        var blockCount = 0

        // 1. Images
        var usedThumbs: Set<String> = []
        var usedChips: Set<String> = []
        if !message.images.isEmpty {
            var imgViews: [(view: NSView, size: NSSize)] = []
            for slot in message.images {
                if slot.ready, let img = callbacks.lookupImage(slot.id) {
                    usedThumbs.insert(slot.id)
                    let btn = thumbnails[slot.id] ?? NativeImageThumbnailButton(frame: .zero)
                    thumbnails[slot.id] = btn
                    let openImg = callbacks.openUserImage
                    let sz = btn.configure(image: img, name: slot.name, maxSize: NSSize(width: 200, height: 160)) {
                        openImg(slot.id, slot.name, img)
                    }
                    if btn.superview !== self { addSubview(btn) }
                    imgViews.append((btn, sz))
                } else {
                    usedChips.insert(slot.id)
                    let chip = placeholders[slot.id] ?? UserImageChipPlaceholder(frame: .zero)
                    placeholders[slot.id] = chip
                    let sz = chip.configure(name: slot.name, pane: pane, maxWidth: maxStackW)
                    if chip.superview !== self { addSubview(chip) }
                    imgViews.append((chip, sz))
                    if !requestedLoads.contains(slot.id) {
                        requestedLoads.insert(slot.id)
                        callbacks.requestLoadImage(slot.id, slot.name)
                    }
                }
            }
            let totalRowW = imgViews.reduce(0) { $0 + $1.size.width } + CGFloat(max(0, imgViews.count - 1)) * 6
            if totalRowW <= maxStackW {
                let rowH = imgViews.map(\.size.height).max() ?? 24
                var x = width - totalRowW
                for item in imgViews {
                    item.view.frame = NSRect(x: x, y: y + (rowH - item.size.height), width: item.size.width, height: item.size.height)
                    x += item.size.width + 6
                }
                y += rowH
            } else {
                for (idx, item) in imgViews.enumerated() {
                    if idx > 0 { y += 6 }
                    item.view.frame = NSRect(x: width - item.size.width, y: y, width: item.size.width, height: item.size.height)
                    y += item.size.height
                }
            }
            blockCount += 1
        }

        for (k, v) in thumbnails where !usedThumbs.contains(k) {
            v.removeFromSuperview()
            thumbnails.removeValue(forKey: k)
        }
        for (k, v) in placeholders where !usedChips.contains(k) {
            v.removeFromSuperview()
            placeholders.removeValue(forKey: k)
        }

        // 2. Files
        var usedFiles: Set<String> = []
        if !message.files.isEmpty {
            if blockCount > 0 { y += 8 }
            let cardMaxW = min(340, maxStackW)
            for (idx, file) in message.files.enumerated() {
                if idx > 0 { y += 6 }
                usedFiles.insert(file.id)
                let card = fileCards[file.id] ?? NativeMessageFileCardView(frame: .zero)
                fileCards[file.id] = card
                let sz = card.configure(file: file, pane: pane, remoteFiles: callbacks.remoteFiles, openURL: callbacks.openURL, width: cardMaxW)
                if card.superview !== self { addSubview(card) }
                card.frame = NSRect(x: width - sz.width, y: y, width: sz.width, height: sz.height)
                y += sz.height
            }
            blockCount += 1
        }
        for (k, v) in fileCards where !usedFiles.contains(k) {
            v.removeFromSuperview()
            fileCards.removeValue(forKey: k)
        }

        // 3. Text Bubble
        if !message.text.isEmpty {
            if blockCount > 0 { y += 8 }
            let surface = bubbleSurface ?? NativeSurfaceView(frame: .zero)
            bubbleSurface = surface
            surface.cornerRadius = style.userBubble?.radius ?? pane.bubbleRadius
            surface.fillColor = style.userBubble?.surface ?? palette.messageSurface
            if surface.superview !== self { addSubview(surface) }

            let tv = bubbleTextView ?? NativeSelectableTextView()
            bubbleTextView = tv
            if tv.superview !== surface { surface.addSubview(tv) }

            let innerMaxW = max(1, maxStackW - 24)
            let sz = tv.configure(
                text: message.text,
                typeface: style.prose.typeface,
                size: style.prose.bodySize,
                lineSpacing: style.prose.lineSpacing,
                color: style.userBubble?.foreground ?? palette.foreground,
                width: innerMaxW
            )
            let bubbleW = min(maxStackW, max(36, ceil(sz.width) + 24))
            let bubbleH = ceil(sz.height) + 24
            surface.frame = NSRect(x: width - bubbleW, y: y, width: bubbleW, height: bubbleH)
            tv.frame = NSRect(x: 12, y: 12, width: max(1, bubbleW - 24), height: ceil(sz.height))
            y += bubbleH
            blockCount += 1
        } else {
            bubbleSurface?.removeFromSuperview()
        }

        // 4. Delivery status
        if let status = message.deliveryStatus {
            if blockCount > 0 { y += 8 }
            let label = deliveryLabel ?? {
                let f = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: palette.muted, lines: 1)
                f.identifier = NSUserInterfaceItemIdentifier("agent-message-delivery")
                f.setAccessibilityIdentifier("agent-message-delivery")
                return f
            }()
            deliveryLabel = label
            label.textColor = palette.muted
            label.stringValue = status.label
            label.sizeToFit()
            if label.superview !== self { addSubview(label) }
            let lw = ceil(label.frame.width)
            let lh = ceil(label.frame.height)
            label.frame = NSRect(x: width - lw, y: y, width: lw, height: lh)
            y += lh
        } else {
            deliveryLabel?.removeFromSuperview()
        }

        return ceil(y)
    }
}

// MARK: - Expanded Reasoning Row

@MainActor
final class TranscriptExpandedReasoningView: NSView {
    private let headerButton = NativeCustomButton(frame: .zero)
    private let bodyView = NativeSelectableTextView()
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        headerButton.horizontalPadding = 0
        headerButton.spacing = 4
        addSubview(headerButton)
        addSubview(bodyView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func cellHeight(text: String, style: TranscriptProseStyle, columnWidth: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize)
        let headerH = max(16, ceil(smallFont.ascender - smallFont.descender + smallFont.leading))
        let bodyW = max(1, columnWidth - 8 - 18)
        let bodySz = NativePlainTextMeasure.size(
            text: text,
            font: smallFont,
            lineSpacing: style.prose.lineSpacing,
            typeface: style.prose.typeface,
            width: bodyW
        )
        return max(1, ceil(headerH + 4 + bodySz.height + style.gap))
    }

    func configure(text: String, style: TranscriptProseStyle, width: CGFloat, onToggle: @escaping () -> Void) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize)
        let headerH = max(16, ceil(smallFont.ascender - smallFont.descender + smallFont.leading))

        headerButton.iconImage = NativePanePalette.symbol("brain", size: MacType.caption, color: palette.muted)
        headerButton.titleText = L10n.tr("Reasoning")
        headerButton.titleFont = smallFont
        headerButton.titleColor = palette.muted
        headerButton.trailingIconImage = NativePanePalette.symbol("chevron.up", size: MacIcon.small, weight: .semibold, color: palette.muted.withAlphaComponent(0.7))
        headerButton.onTap = onToggle
        headerButton.frame = NSRect(x: 4, y: 0, width: max(1, width - 8), height: headerH)

        let bodyW = max(1, width - 8 - 18)
        let bodySz = bodyView.configure(
            text: text,
            typeface: style.prose.typeface,
            size: pane.smallSize,
            lineSpacing: style.prose.lineSpacing,
            color: palette.muted,
            width: bodyW
        )
        bodyView.frame = NSRect(x: 22, y: headerH + 4, width: bodyW, height: ceil(bodySz.height))
        return headerH + 4 + ceil(bodySz.height)
    }
}

// MARK: - Tool Group Row (Active / Expanded / Overflow / Tool Images)

@MainActor
private final class ToolGroupHeaderBar: NSControl {
    var onTap: (() -> Void)?
    private let ring = BusyRingLayerView()
    private let headlineField = NativeLabel.make(font: .systemFont(ofSize: MacType.body), color: NativePanePalette.mutedText, lines: 1, breakMode: .byTruncatingTail)
    private let failedField = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.mutedText, lines: 1)
    private let chevronView = NSImageView()
    private let currentField = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.mutedText, lines: 1, breakMode: .byTruncatingMiddle)
    private let iconView = NSImageView()
    private var trackingMouseDown = false

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.button)
        addSubview(headlineField)
        addSubview(failedField)
        addSubview(chevronView)
        addSubview(ring)
        addSubview(currentField)
        addSubview(iconView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func height(style: TranscriptProseStyle) -> CGFloat {
        let font = MetricTypography.font(size: AgentPaneStyle.current.smallSize)
        let lineH = ceil(font.ascender - font.descender + font.leading)
        return lineH + 12
    }

    func configure(group: TranscriptRowSnapshot.ToolGroup, style: TranscriptProseStyle, width: CGFloat, onTap: @escaping () -> Void) -> CGFloat {
        self.onTap = onTap
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        let headFont = MetricTypography.font(size: pane.smallSize)
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize)
        let lineH = ceil(headFont.ascender - headFont.descender + headFont.leading)
        let barH = lineH + 12

        headlineField.font = headFont
        headlineField.textColor = palette.muted
        headlineField.stringValue = group.headline
        headlineField.sizeToFit()

        let summary = group.expanded ? nil : group.attention.label
        let showFailed = summary != nil
        failedField.isHidden = !showFailed
        if showFailed {
            failedField.font = .monospacedDigitSystemFont(ofSize: pane.smallSize, weight: .regular)
            failedField.textColor = group.attention.kind == .failed ? palette.destructive : palette.attention
            failedField.stringValue = "· " + (summary ?? "")
            failedField.sizeToFit()
        }

        chevronView.image = NativePanePalette.symbol(group.expanded ? "chevron.down" : "chevron.right", size: MacIcon.micro, weight: .semibold, color: palette.muted.withAlphaComponent(0.7))
        let showsIcon = group.hasCommand
        iconView.isHidden = !showsIcon
        if showsIcon {
            let muted = palette.muted
            iconView.image = NSImage(size: NSSize(width: 13, height: 13), flipped: true) { rect in
                if let ctx = NSGraphicsContext.current?.cgContext {
                    SidebarGlyphs.drawKind(.terminal, in: rect, color: muted, context: ctx)
                }
                return true
            }
        }

        let currentInk = group.waitingApproval ? palette.attention : NSColor(AppTheme.stateBusy)
        let showActive = group.active && !group.expanded
        ring.isHidden = !showActive
        if showActive {
            ring.configure(color: currentInk,
                           spinning: !group.waitingApproval && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        } else {
            ring.configure(color: .clear, spinning: false)
        }

        let showCurrent = showActive && !(group.current ?? "").isEmpty
        currentField.isHidden = !showCurrent
        if showCurrent {
            currentField.font = smallFont
            currentField.textColor = currentInk
            currentField.stringValue = group.current ?? ""
            currentField.sizeToFit()
        }

        var x: CGFloat = 4
        if showsIcon {
            iconView.frame = NSRect(x: x, y: 4 + floor((lineH - 13) * 0.5), width: 13, height: 13)
            x += 13 + 8
        }
        let rightLimit = max(24, width - 4)
        let chevW: CGFloat = 11
        let failedW = showFailed ? ceil(failedField.frame.width) + 4 : 0
        let ringW: CGFloat = showActive ? 16 : 0
        let reservedMin = chevW + 4 + failedW + ringW
        let maxHeadlineW = max(20, rightLimit - x - reservedMin)
        let headlineW = min(ceil(headlineField.frame.width), maxHeadlineW)
        headlineField.frame = NSRect(x: x, y: 4, width: headlineW, height: lineH)
        x += headlineW + 4

        if showFailed {
            let fw = ceil(failedField.frame.width)
            let fh = ceil(failedField.frame.height)
            failedField.frame = NSRect(x: x, y: 4 + floor((lineH - fh) * 0.5), width: fw, height: fh)
            x += fw + 4
        }

        chevronView.frame = NSRect(x: x, y: 4 + floor((lineH - 10) * 0.5), width: 10, height: 10)
        x += 14

        if showActive {
            ring.frame = NSRect(x: x, y: 4 + floor((lineH - 12) * 0.5), width: 12, height: 12)
            x += 16
            if showCurrent, x < rightLimit - 12 {
                let cw = min(ceil(currentField.frame.width), rightLimit - x)
                let ch = ceil(currentField.frame.height)
                currentField.frame = NSRect(x: x, y: 4 + floor((lineH - ch) * 0.5), width: cw, height: ch)
            } else {
                currentField.isHidden = true
            }
        }

        setAccessibilityLabel([group.headline, summary].compactMap { $0 }.joined(separator: "，"))
        setAccessibilityValue(group.expanded ? "Expanded" : "Collapsed")
        return barH
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) { trackingMouseDown = true }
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
}

@MainActor
private final class ToolCallEntryView: NSView {
    private let rowButton = NativeCustomButton(frame: .zero)
    private let ring = BusyRingLayerView()
    private let iconView = NSImageView()
    private let summaryLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.body), color: NativePanePalette.mutedText, lines: 1, breakMode: .byTruncatingMiddle)
    private let statusLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.mutedText, lines: 1)
    private let chevronView = NSImageView()
    private var outerBox: NativeSurfaceView?
    private var innerBox: NativeSurfaceView?
    private var detailTextView: NativeSelectableTextView?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        rowButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.03)
        rowButton.shapeStyle = .rounded(MacRadius.small)
        addSubview(rowButton)
        addSubview(ring)
        addSubview(iconView)
        addSubview(summaryLabel)
        addSubview(statusLabel)
        addSubview(chevronView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func statusWord(for phase: AgentStreamMessage.ToolCall.Phase, name: String) -> String? {
        switch phase {
        case .waitingApproval:
            return ["AskUserQuestion", "request_user_input", "Run ask_question", "ask_question"].contains(name) ? "Waiting for Answer" : "Waiting for Approval"
        case .denied: return "Declined"
        case .reused: return "Reuse Existing Result"
        case .interrupted: return "Interrupted"
        case .done(false): return L10n.tr("Failed")
        default: return nil
        }
    }

    static func phaseColor(for phase: AgentStreamMessage.ToolCall.Phase, palette: NativePanePalette.Resolved) -> NSColor {
        switch phase {
        case .waitingApproval: return NativePanePalette.stateWaiting
        case .denied: return palette.destructive
        case .done(let success): return success ? palette.muted : palette.destructive
        default: return palette.muted
        }
    }

    static func toolSymbol(for name: String, color: NSColor) -> NSImage? {
        switch name {
        case "shell", "Bash", "bash", "execute":
            return NativePanePalette.symbol("terminal", size: MacType.list, color: color)
        case "edit_file", "write_file", "apply_refactor", "apply_patch", "Edit", "Write", "MultiEdit", "NotebookEdit", "edit", "write", "delete", "move":
            return NativePanePalette.symbol("pencil.line", size: MacType.list, color: color)
        case "web_search", "web_fetch", "WebSearch", "WebFetch", "fetch":
            let img = WebIcon.nsImage(size: 13)
            let tinted = NSImage(size: img.size, flipped: false) { rect in
                img.draw(in: rect)
                color.setFill()
                rect.fill(using: .sourceAtop)
                return true
            }
            return tinted
        case "read_file", "Read", "read":
            return NativePanePalette.symbol("doc.text", size: MacType.list, color: color)
        case "search_text", "Grep", "Glob", "list_files", "ToolSearch", "search", "grep", "glob":
            return NativePanePalette.symbol("magnifyingglass", size: MacType.list, color: color)
        case "subagent", "Task", "Agent":
            return NativePanePalette.symbol("person.2", size: MacType.list, color: color)
        case "request_user_input", "AskUserQuestion":
            return NativePanePalette.symbol("questionmark.circle", size: MacType.list, color: color)
        case "ExitPlanMode", "EnterPlanMode":
            return NativePanePalette.symbol("list.bullet.clipboard", size: MacType.list, color: color)
        case "TodoWrite", "TaskCreate", "TaskUpdate":
            return NativePanePalette.symbol("checklist", size: MacType.list, color: color)
        case "Skill":
            return NativePanePalette.symbol("sparkles", size: MacType.list, color: color)
        default:
            return NativePanePalette.symbol("wrench.and.screwdriver", size: MacType.list, color: color)
        }
    }

    static func estimateHeight(call: TranscriptRowSnapshot.ToolCall, style: TranscriptProseStyle, width: CGFloat) -> CGFloat {
        let rowH: CGFloat = 28
        guard call.expanded, call.hasDetail else { return rowH }
        let pane = AgentPaneStyle.current
        let monoFont = style.prose.typeface.monoBlock(size: pane.monoSize)
        let textW = max(1, width - 30 - 12 - 16)
        let sz = NativePlainTextMeasure.size(
            text: call.detail,
            font: monoFont,
            typeface: style.prose.typeface,
            mono: true,
            width: textW
        )
        let boxH = ceil(sz.height) + 16 + 12
        return rowH + 4 + boxH + 6
    }

    func configure(call: TranscriptRowSnapshot.ToolCall, style: TranscriptProseStyle, width: CGFloat, onToggle: @escaping () -> Void) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        let failed = AgentStreamModel.isFailed(call.phase)
        let rowH: CGFloat = 28

        rowButton.isEnabled = call.hasDetail
        rowButton.accessibilityCustomLabel = call.summaryPreview
        rowButton.accessibilityCustomValue = call.hasDetail ? (call.expanded ? "Expanded" : "Collapsed") : nil
        rowButton.onTap = call.hasDetail ? onToggle : nil
        rowButton.frame = NSRect(x: 0, y: 0, width: width, height: rowH)

        switch call.phase {
        case .running, .approvedSession:
            iconView.isHidden = true
            ring.isHidden = false
            ring.configure(color: NSColor(AppTheme.stateBusy),
                           spinning: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            ring.frame = NSRect(x: 2 + 6, y: 8, width: 12, height: 12)
        case .waitingApproval:
            ring.isHidden = true
            ring.configure(color: .clear, spinning: false)
            iconView.isHidden = false
            iconView.image = NativePanePalette.symbol(DesignTokens.State.waiting.symbol, size: MacType.list, color: NativePanePalette.stateWaiting)
        case .interrupted:
            ring.isHidden = true
            ring.configure(color: .clear, spinning: false)
            iconView.isHidden = false
            iconView.image = NativePanePalette.symbol(DesignTokens.State.paused.symbol, size: MacType.list, color: palette.muted)
        case .denied, .done(false):
            ring.isHidden = true
            ring.configure(color: .clear, spinning: false)
            iconView.isHidden = false
            iconView.image = NativePanePalette.symbol(DesignTokens.State.blocked.symbol, size: MacType.list, color: palette.destructive)
        default:
            ring.isHidden = true
            ring.configure(color: .clear, spinning: false)
            iconView.isHidden = false
            iconView.image = Self.toolSymbol(for: call.name, color: palette.muted)
        }
        iconView.frame = NSRect(x: 2, y: 2, width: 24, height: 24)

        let bodyFont = style.prose.typeface.nsFont(size: style.prose.bodySize)
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize)
        summaryLabel.font = bodyFont
        summaryLabel.textColor = failed ? palette.destructive : palette.muted
        summaryLabel.stringValue = call.summaryPreview
        summaryLabel.sizeToFit()

        let word = Self.statusWord(for: call.phase, name: call.name)
        statusLabel.isHidden = word == nil
        var statusW: CGFloat = 0
        if let word {
            statusLabel.font = smallFont
            statusLabel.textColor = Self.phaseColor(for: call.phase, palette: palette)
            statusLabel.stringValue = word
            statusLabel.sizeToFit()
            statusW = ceil(statusLabel.frame.width) + 6
        }

        chevronView.isHidden = !call.hasDetail
        if call.hasDetail {
            chevronView.image = NativePanePalette.symbol(call.expanded ? "chevron.up" : "chevron.down", size: MacIcon.small, weight: .semibold, color: palette.muted.withAlphaComponent(0.6))
            chevronView.frame = NSRect(x: max(32, width - 18), y: 9, width: 10, height: 10)
        }

        let rightEdge = call.hasDetail ? max(36, width - 24) : max(36, width - 4)
        let textX: CGFloat = 32
        let maxSummaryW = max(20, rightEdge - textX - statusW)
        let sumW = min(ceil(summaryLabel.frame.width), maxSummaryW)
        let sumH = ceil(summaryLabel.frame.height)
        summaryLabel.frame = NSRect(x: textX, y: floor((rowH - sumH) * 0.5), width: sumW, height: sumH)

        if word != nil {
            let sh = ceil(statusLabel.frame.height)
            statusLabel.frame = NSRect(x: textX + sumW + 6, y: floor((rowH - sh) * 0.5), width: statusW - 6, height: sh)
        }

        if call.expanded, call.hasDetail {
            let outer = outerBox ?? NativeSurfaceView(frame: .zero)
            outerBox = outer
            outer.cornerRadius = pane.radius
            outer.fillColor = palette.inset.withAlphaComponent(0.5)
            outer.borderColor = failed ? palette.destructive.withAlphaComponent(0.35) : palette.border
            outer.borderWidth = 1
            if outer.superview !== self { addSubview(outer) }

            let inner = innerBox ?? NativeSurfaceView(frame: .zero)
            innerBox = inner
            inner.cornerRadius = MacRadius.medium
            inner.fillColor = NativePanePalette.text.withAlphaComponent(0.03)
            if inner.superview !== outer { outer.addSubview(inner) }

            let tv = detailTextView ?? NativeSelectableTextView()
            detailTextView = tv
            if tv.superview !== inner { inner.addSubview(tv) }

            let outerW = max(28, width - 30)
            let innerW = max(16, outerW - 12)
            let textW = max(1, innerW - 16)
            let sz = tv.configure(
                text: call.detail,
                typeface: style.prose.typeface,
                size: pane.monoSize,
                mono: true,
                color: palette.foreground.withAlphaComponent(0.85),
                width: textW,
                diff: NativeSelectableTextView.looksLikeDiff(call.detail)
            )
            let textH = ceil(sz.height)
            let innerH = textH + 16
            let outerH = innerH + 12
            outer.frame = NSRect(x: 30, y: rowH + 4, width: outerW, height: outerH)
            inner.frame = NSRect(x: 6, y: 6, width: innerW, height: innerH)
            tv.frame = NSRect(x: 8, y: 8, width: textW, height: textH)
            return rowH + 4 + outerH + 6
        } else {
            outerBox?.removeFromSuperview()
            return rowH
        }
    }
}

@MainActor
private final class ToolThoughtEntryView: NSView {
    private let rowButton = NativeCustomButton(frame: .zero)
    private let iconView = NSImageView()
    private let summaryLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.body), color: NativePanePalette.mutedText, lines: 1, breakMode: .byTruncatingTail)
    private let chevronView = NSImageView()
    private var bodyTextView: NativeSelectableTextView?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        rowButton.hoverFill = NativePanePalette.text.withAlphaComponent(0.03)
        rowButton.shapeStyle = .rounded(MacRadius.small)
        addSubview(rowButton)
        addSubview(iconView)
        addSubview(summaryLabel)
        addSubview(chevronView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func firstLine(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.components(separatedBy: "\n").first ?? ""
    }

    static func estimateHeight(thought: TranscriptRowSnapshot.Thought, style: TranscriptProseStyle, width: CGFloat) -> CGFloat {
        let rowH: CGFloat = 28
        guard thought.expanded else { return rowH }
        let pane = AgentPaneStyle.current
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize)
        let textW = max(1, width - 30)
        let sz = NativePlainTextMeasure.size(
            text: thought.text,
            font: smallFont,
            lineSpacing: style.prose.lineSpacing,
            typeface: style.prose.typeface,
            width: textW
        )
        return rowH + 4 + ceil(sz.height) + 6
    }

    func configure(thought: TranscriptRowSnapshot.Thought, style: TranscriptProseStyle, width: CGFloat, onToggle: @escaping () -> Void) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        let rowH: CGFloat = 28

        rowButton.onTap = onToggle
        rowButton.accessibilityCustomLabel = "Thinking"
        rowButton.accessibilityCustomValue = thought.expanded ? "Expanded" : "Collapsed"
        rowButton.frame = NSRect(x: 0, y: 0, width: width, height: rowH)

        iconView.image = NativePanePalette.symbol("brain", size: MacType.secondary, color: palette.muted)
        iconView.frame = NSRect(x: 2, y: 2, width: 24, height: 24)

        summaryLabel.font = style.prose.typeface.nsFont(size: style.prose.bodySize)
        summaryLabel.textColor = palette.muted.withAlphaComponent(0.8)
        summaryLabel.stringValue = thought.expanded ? "Thinking" : Self.firstLine(thought.text)
        let sumH = ceil(summaryLabel.sizeThatFits(NSSize(width: 200, height: 28)).height)
        summaryLabel.frame = NSRect(x: 32, y: floor((rowH - sumH) * 0.5), width: max(20, width - 58), height: sumH)

        chevronView.image = NativePanePalette.symbol(thought.expanded ? "chevron.up" : "chevron.down", size: MacIcon.small, weight: .semibold, color: palette.muted.withAlphaComponent(0.6))
        chevronView.frame = NSRect(x: max(32, width - 18), y: 9, width: 10, height: 10)

        if thought.expanded {
            let tv = bodyTextView ?? NativeSelectableTextView()
            bodyTextView = tv
            if tv.superview !== self { addSubview(tv) }
            let textW = max(1, width - 30)
            let sz = tv.configure(
                text: thought.text,
                typeface: style.prose.typeface,
                size: pane.smallSize,
                lineSpacing: style.prose.lineSpacing,
                color: palette.muted,
                width: textW
            )
            tv.frame = NSRect(x: 30, y: rowH + 4, width: textW, height: ceil(sz.height))
            return rowH + 4 + ceil(sz.height) + 6
        } else {
            bodyTextView?.removeFromSuperview()
            return rowH
        }
    }
}

@MainActor
final class TranscriptToolGroupView: NSView {
    private let headerBar = ToolGroupHeaderBar(frame: .zero)
    private var callViews: [UInt64: ToolCallEntryView] = [:]
    private var thoughtViews: [UInt64: ToolThoughtEntryView] = [:]
    private var imageViews: [String: NativeMarkdownImageBlockView] = [:]
    var onIntrinsicHeightChanged: (() -> Void)?
    private(set) var measuredHeight: CGFloat = 28

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(headerBar)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func reset() {
        callViews.values.forEach { $0.removeFromSuperview() }
        callViews.removeAll()
        thoughtViews.values.forEach { $0.removeFromSuperview() }
        thoughtViews.removeAll()
        imageViews.values.forEach { $0.cancelTasks(); $0.removeFromSuperview() }
        imageViews.removeAll()
    }

    static func cellHeight(group: TranscriptRowSnapshot.ToolGroup, style: TranscriptProseStyle, columnWidth: CGFloat) -> CGFloat {
        var y = ToolGroupHeaderBar.height(style: style)
        if group.expanded, !group.entries.isEmpty {
            y += 6
            for (idx, entry) in group.entries.enumerated() {
                if idx > 0 { y += 1 }
                switch entry {
                case .call(let call):
                    y += ToolCallEntryView.estimateHeight(call: call, style: style, width: columnWidth)
                case .thought(let thought):
                    y += ToolThoughtEntryView.estimateHeight(thought: thought, style: style, width: columnWidth)
                }
            }
        }
        for entry in group.entries {
            if case .call(let call) = entry {
                for ref in call.images ?? [] where ref.markdownImage != nil {
                    y += 2 + 56
                }
            }
        }
        return max(1, ceil(y + style.gap))
    }

    func configure(
        group: TranscriptRowSnapshot.ToolGroup,
        style: TranscriptProseStyle,
        callbacks: TranscriptRowCallbacks,
        width: CGFloat
    ) -> CGFloat {
        let headerH = headerBar.configure(group: group, style: style, width: width) {
            callbacks.toggleGroup(group.key)
        }
        headerBar.frame = NSRect(x: 0, y: 0, width: width, height: headerH)
        var y = headerH

        var usedCalls: Set<UInt64> = []
        var usedThoughts: Set<UInt64> = []
        if group.expanded, !group.entries.isEmpty {
            y += 6
            for (idx, entry) in group.entries.enumerated() {
                if idx > 0 { y += 1 }
                switch entry {
                case .call(let call):
                    usedCalls.insert(call.id)
                    let view = callViews[call.id] ?? ToolCallEntryView(frame: .zero)
                    callViews[call.id] = view
                    if view.superview !== self { addSubview(view) }
                    let h = view.configure(call: call, style: style, width: width) {
                        callbacks.toggleTool(call.id)
                    }
                    view.frame = NSRect(x: 0, y: y, width: width, height: h)
                    y += h
                case .thought(let thought):
                    usedThoughts.insert(thought.id)
                    let view = thoughtViews[thought.id] ?? ToolThoughtEntryView(frame: .zero)
                    thoughtViews[thought.id] = view
                    if view.superview !== self { addSubview(view) }
                    let h = view.configure(thought: thought, style: style, width: width) {
                        callbacks.toggleReasoning(thought.id)
                    }
                    view.frame = NSRect(x: 0, y: y, width: width, height: h)
                    y += h
                }
            }
        }

        for (k, v) in callViews where !usedCalls.contains(k) {
            v.removeFromSuperview()
            callViews.removeValue(forKey: k)
        }
        for (k, v) in thoughtViews where !usedThoughts.contains(k) {
            v.removeFromSuperview()
            thoughtViews.removeValue(forKey: k)
        }

        var usedImages: Set<String> = []
        for entry in group.entries {
            if case .call(let call) = entry {
                for ref in call.images ?? [] {
                    guard let source = ref.markdownImage else { continue }
                    let imgKey = "\(call.id):\(ref.id)"
                    usedImages.insert(imgKey)
                    let imgView = imageViews[imgKey] ?? NativeMarkdownImageBlockView(frame: .zero)
                    imageViews[imgKey] = imgView
                    imgView.onHeightChanged = { [weak self] in
                        self?.onIntrinsicHeightChanged?()
                    }
                    if imgView.superview !== self { addSubview(imgView) }
                    y += 2
                    let h = imgView.configure(
                        source: source,
                        directory: callbacks.cwd,
                        remote: callbacks.agentRemote,
                        remoteFiles: callbacks.remoteFiles,
                        maxSize: NSSize(width: 200, height: 160),
                        width: width
                    )
                    imgView.frame = NSRect(x: 0, y: y, width: width, height: h)
                    y += h
                }
            }
        }
        for (k, v) in imageViews where !usedImages.contains(k) {
            v.cancelTasks()
            v.removeFromSuperview()
            imageViews.removeValue(forKey: k)
        }

        measuredHeight = ceil(y)
        return measuredHeight
    }
}

// MARK: - Notice, Error, Notification, TeamMessage, Plan, Subtasks

@MainActor
final class TranscriptNoticeRowView: NSView {
    private let textView = NativeSelectableTextView()
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func cellHeight(text: String, style: TranscriptProseStyle, columnWidth: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let font = style.prose.typeface.nsFont(size: pane.smallSize)
        let sz = NativePlainTextMeasure.size(text: text, font: font, typeface: style.prose.typeface, width: max(1, columnWidth))
        return max(1, ceil(sz.height + style.gap))
    }

    func configure(text: String, style: TranscriptProseStyle, width: CGFloat, tabularDigits: Bool = false) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        let sz = textView.configure(
            text: text,
            typeface: style.prose.typeface,
            size: pane.smallSize,
            tabularDigits: tabularDigits,
            color: palette.muted,
            alignment: .center,
            width: max(1, width)
        )
        let tw = min(width, ceil(sz.width) + 2)
        textView.frame = NSRect(x: floor((width - tw) * 0.5), y: 0, width: tw, height: ceil(sz.height))
        return ceil(sz.height)
    }
}

final class TranscriptBrowserActivityRowView: NSView {
    private static let iconSize: CGFloat = 13
    private static let textX: CGFloat = 4 + iconSize + 8
    private let icon = NSImageView()
    private let textView = NativeSelectableTextView()
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.imageScaling = .scaleProportionallyDown
        addSubview(icon)
        addSubview(textView)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func cellHeight(title: String, style: TranscriptProseStyle, columnWidth: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let font = style.prose.typeface.nsFont(size: pane.smallSize)
        let sz = NativePlainTextMeasure.size(text: title, font: font, typeface: style.prose.typeface,
                                             width: max(1, columnWidth - textX))
        return max(1, ceil(max(iconSize, sz.height) + style.gap))
    }

    func configure(title: String, style: TranscriptProseStyle, width: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        let sz = textView.configure(
            text: title,
            typeface: style.prose.typeface,
            size: pane.smallSize,
            color: palette.muted,
            width: max(1, width - Self.textX)
        )
        let h = ceil(max(Self.iconSize, sz.height))
        let font = style.prose.typeface.nsFont(size: pane.smallSize)
        let firstLine = min(ceil(sz.height), ceil(font.ascender - font.descender + font.leading))
        icon.image = NativePanePalette.symbol("globe", size: Self.iconSize - 1, color: palette.muted)
        icon.frame = NSRect(x: 4, y: max(0, floor((firstLine - Self.iconSize) * 0.5)), width: Self.iconSize, height: Self.iconSize)
        textView.frame = NSRect(x: Self.textX, y: 0, width: max(1, width - Self.textX), height: ceil(sz.height))
        setAccessibilityLabel("Browser:" + title)
        return h
    }
}

@MainActor
final class TranscriptErrorBannerView: NativeSurfaceView {
    private let icon = NSImageView()
    private let textView = NativeSelectableTextView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        borderWidth = 1
        addSubview(icon)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func cellHeight(text: String, style: TranscriptProseStyle, columnWidth: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let font = style.prose.typeface.nsFont(size: pane.smallSize)
        let textW = max(1, columnWidth - 24 - 22)
        let sz = NativePlainTextMeasure.size(text: text, font: font, typeface: style.prose.typeface, width: textW)
        return max(1, ceil(max(16, sz.height) + 24 + style.gap))
    }

    func configure(text: String, style: TranscriptProseStyle, width: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        cornerRadius = pane.radius
        fillColor = palette.attention.withAlphaComponent(0.08)
        borderColor = palette.attention.withAlphaComponent(0.3)

        icon.image = NativePanePalette.symbol("exclamationmark.circle", size: MacType.list, color: palette.attention)
        icon.frame = NSRect(x: 12, y: 13, width: 14, height: 14)

        let textW = max(1, width - 24 - 22)
        let sz = textView.configure(
            text: text,
            typeface: style.prose.typeface,
            size: pane.smallSize,
            color: palette.foreground,
            width: textW
        )
        let th = ceil(sz.height)
        textView.frame = NSRect(x: 34, y: 12, width: textW, height: th)
        return max(16, th) + 24
    }
}

@MainActor
final class TranscriptNotificationCardView: NativeSurfaceView {
    private let card = NativeSurfaceView(frame: .zero)
    private let bellIcon = NSImageView()
    private let titleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption, weight: .medium), color: NativePanePalette.mutedText, lines: 1)
    private let summaryView = NativeSelectableTextView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        card.cornerRadius = MacRadius.medium
        addSubview(card)
        card.addSubview(bellIcon)
        card.addSubview(titleLabel)
        card.addSubview(summaryView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func cellHeight(notification: TranscriptRowSnapshot.Notification, style: TranscriptProseStyle, columnWidth: CGFloat) -> CGFloat {
        let cardW = min(AgentTaskNotificationView.maximumWidth, max(80, columnWidth))
        let innerW = max(1, cardW - 24)
        let titleFont = style.prose.typeface.nsFont(size: 11, weight: .medium)
        let titleH = ceil(titleFont.ascender - titleFont.descender + titleFont.leading)
        let sumFont = style.prose.typeface.nsFont(size: 12)
        let sumSz = NativePlainTextMeasure.size(text: notification.summary, font: sumFont, lineSpacing: 3, typeface: style.prose.typeface, width: innerW)
        let cardH = 20 + max(14, titleH) + 6 + ceil(sumSz.height)
        return max(1, ceil(cardH + style.gap))
    }

    func configure(notification: TranscriptRowSnapshot.Notification, style: TranscriptProseStyle, width: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        card.fillColor = palette.messageSurface
        card.setAccessibilityLabel(notification.accessibilityLabel)

        bellIcon.image = NativePanePalette.symbol("bell", size: MacType.caption, weight: .medium, color: palette.muted)
        titleLabel.font = style.prose.typeface.nsFont(size: 11, weight: .medium)
        titleLabel.textColor = palette.muted
        titleLabel.stringValue = notification.title
        titleLabel.sizeToFit()

        let cardW = min(AgentTaskNotificationView.maximumWidth, max(80, width))
        let innerW = max(1, cardW - 24)
        let headerH = max(14, ceil(titleLabel.frame.height))
        bellIcon.frame = NSRect(x: 12, y: 10 + floor((headerH - 12) * 0.5), width: 12, height: 12)
        titleLabel.frame = NSRect(x: 30, y: 10, width: max(1, innerW - 18), height: headerH)

        let sumSz = summaryView.configure(
            text: notification.summary,
            typeface: style.prose.typeface,
            size: 12,
            lineSpacing: 3,
            color: palette.foreground.withAlphaComponent(0.85),
            width: innerW
        )
        let sumH = ceil(sumSz.height)
        summaryView.frame = NSRect(x: 12, y: 10 + headerH + 6, width: innerW, height: sumH)
        let cardH = 20 + headerH + 6 + sumH
        card.frame = NSRect(x: 0, y: 0, width: cardW, height: cardH)
        return cardH
    }
}

@MainActor
final class TranscriptTeamMessageCardView: NativeSurfaceView {
    private let icon = NSImageView()
    private let titleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary, weight: .medium), color: NativePanePalette.mutedText, lines: 1)
    private let kindLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary), color: NativePanePalette.mutedText, lines: 1)
    private let statusCapsule = NativeSurfaceView(frame: .zero)
    private let statusLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption, weight: .medium), color: NativePanePalette.text, lines: 1)
    private let sourceView = NativeSelectableTextView()
    private let bodyMarkdown = NativeMarkdownContainerView(frame: .zero)
    private let provenanceLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.mutedText, lines: 2, breakMode: .byWordWrapping)
    private let detailsMarkdown = NativeMarkdownContainerView(frame: .zero)
    var onIntrinsicHeightChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        borderWidth = 1
        addSubview(icon)
        addSubview(titleLabel)
        addSubview(kindLabel)
        addSubview(statusCapsule)
        statusCapsule.addSubview(statusLabel)
        addSubview(sourceView)
        addSubview(bodyMarkdown)
        addSubview(provenanceLabel)
        addSubview(detailsMarkdown)

        bodyMarkdown.onIntrinsicHeightChanged = { [weak self] in self?.onIntrinsicHeightChanged?() }
        detailsMarkdown.onIntrinsicHeightChanged = { [weak self] in self?.onIntrinsicHeightChanged?() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func reset() {
        bodyMarkdown.reset()
        detailsMarkdown.reset()
    }

    private static func markdownConfig(rowID: UInt64, suffix: String, style: TranscriptProseStyle, isDark: Bool, callbacks: TranscriptRowCallbacks) -> NativeMarkdownConfiguration {
        let pane = AgentPaneStyle.current
        let pStyle = AgentProseStyle(
            bodySize: pane.smallSize,
            lineSpacing: 4,
            blockSpacing: 8,
            itemSpacing: 3,
            foreground: pane.foreground,
            strongWeight: pane.strongWeight,
            typeface: style.prose.typeface,
            componentSpacing: AgentContentSpacing.component,
            strongForeground: pane.strongForeground
        )
        return NativeMarkdownConfiguration(
            proseStyle: pStyle,
            isDark: isDark,
            visualizationRemote: callbacks.agentRemote,
            imageDirectory: callbacks.cwd,
            detailsPrefix: "\(rowID)/team\(suffix)"
        )
    }

    static func cellHeight(
        rowID: UInt64,
        message: AgentTeamMessage,
        style: TranscriptProseStyle,
        isDark: Bool,
        callbacks: TranscriptRowCallbacks,
        columnWidth: CGFloat
    ) -> CGFloat {
        let pane = AgentPaneStyle.current
        let innerW = max(1, columnWidth - 24)
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize, weight: .medium)
        let tinyFont = style.prose.typeface.nsFont(size: pane.tinySize)
        let headerH = max(18, ceil(smallFont.ascender - smallFont.descender + smallFont.leading))
        let srcSz = NativePlainTextMeasure.size(text: message.source, font: tinyFont, typeface: style.prose.typeface, width: innerW)
        let bodyCfg = markdownConfig(rowID: rowID, suffix: "/body", style: style, isDark: isDark, callbacks: callbacks)
        let bodyH = NativeMarkdownContainerView.measureHeight(text: message.body, config: bodyCfg, detailsState: callbacks.detailsState, width: innerW)
        let provText = AgentTeamMessage.provenance + (message.needsReview ? L10n.tr(" · Result unverified") : "")
        let provSz = NativePlainTextMeasure.size(text: provText, font: tinyFont, typeface: style.prose.typeface, width: innerW)
        let detCfg = markdownConfig(rowID: rowID, suffix: "/record", style: style, isDark: isDark, callbacks: callbacks)
        let detH = NativeMarkdownContainerView.measureHeight(text: message.details, config: detCfg, detailsState: callbacks.detailsState, width: innerW)
        let total = 24 + headerH + 8 + ceil(srcSz.height) + 8 + bodyH + 8 + ceil(provSz.height) + 8 + detH
        return max(1, ceil(total + style.gap))
    }

    func configure(
        rowID: UInt64,
        message: AgentTeamMessage,
        style: TranscriptProseStyle,
        isDark: Bool,
        pool: NativeMarkdownComponentPool,
        callbacks: TranscriptRowCallbacks,
        width: CGFloat
    ) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        cornerRadius = pane.radius
        fillColor = palette.card
        borderColor = palette.border

        let innerW = max(1, width - 24)
        var y: CGFloat = 12

        icon.image = NativePanePalette.symbol("person.2", size: MacType.secondary, color: palette.muted)
        titleLabel.font = style.prose.typeface.nsFont(size: pane.smallSize, weight: .medium)
        titleLabel.textColor = palette.muted
        titleLabel.stringValue = L10n.tr("Team Message")
        titleLabel.sizeToFit()

        kindLabel.font = style.prose.typeface.nsFont(size: pane.smallSize)
        kindLabel.textColor = palette.muted
        kindLabel.stringValue = "· " + message.kind
        kindLabel.sizeToFit()

        let headerH = max(18, ceil(titleLabel.frame.height))
        icon.frame = NSRect(x: 12, y: y + floor((headerH - 13) * 0.5), width: 15, height: 13)
        titleLabel.frame = NSRect(x: 33, y: y, width: ceil(titleLabel.frame.width), height: headerH)

        var statusW: CGFloat = 0
        if let status = message.status {
            statusCapsule.isHidden = false
            statusCapsule.fillColor = palette.messageSurface
            statusLabel.font = style.prose.typeface.nsFont(size: pane.tinySize, weight: .medium)
            statusLabel.textColor = message.isFailure ? palette.attention : palette.foreground
            statusLabel.stringValue = status
            statusLabel.sizeToFit()
            let sw = ceil(statusLabel.frame.width) + 12
            let sh = ceil(statusLabel.frame.height) + 4
            statusCapsule.cornerRadius = sh * 0.5
            statusCapsule.frame = NSRect(x: width - 12 - sw, y: y + floor((headerH - sh) * 0.5), width: sw, height: sh)
            statusLabel.frame = NSRect(x: 6, y: 2, width: ceil(statusLabel.frame.width), height: ceil(statusLabel.frame.height))
            statusW = sw + 8
        } else {
            statusCapsule.isHidden = true
        }

        let kindX = titleLabel.frame.maxX + 6
        let maxKindW = max(10, width - 12 - statusW - kindX)
        kindLabel.frame = NSRect(x: kindX, y: y, width: min(ceil(kindLabel.frame.width), maxKindW), height: headerH)
        y += headerH + 8

        let srcSz = sourceView.configure(text: message.source, typeface: style.prose.typeface, size: pane.tinySize, color: palette.muted, width: innerW)
        sourceView.frame = NSRect(x: 12, y: y, width: innerW, height: ceil(srcSz.height))
        y += ceil(srcSz.height) + 8

        let bodyCfg = Self.markdownConfig(rowID: rowID, suffix: "/body", style: style, isDark: isDark, callbacks: callbacks)
        let bodyH = bodyMarkdown.configure(
            text: message.body,
            config: bodyCfg,
            detailsState: callbacks.detailsState,
            pool: pool,
            remoteFiles: callbacks.remoteFiles,
            openURL: callbacks.openURL,
            preserveReadingPosition: callbacks.preserveReadingPosition,
            width: innerW
        )
        bodyMarkdown.frame = NSRect(x: 12, y: y, width: innerW, height: bodyH)
        y += bodyH + 8

        let provText = AgentTeamMessage.provenance + (message.needsReview ? L10n.tr(" · Result unverified") : "")
        provenanceLabel.font = style.prose.typeface.nsFont(size: pane.tinySize)
        provenanceLabel.textColor = palette.muted
        provenanceLabel.stringValue = provText
        let provH = ceil(provenanceLabel.sizeThatFits(NSSize(width: innerW, height: .greatestFiniteMagnitude)).height)
        provenanceLabel.frame = NSRect(x: 12, y: y, width: innerW, height: provH)
        y += provH + 8

        let detCfg = Self.markdownConfig(rowID: rowID, suffix: "/record", style: style, isDark: isDark, callbacks: callbacks)
        let detH = detailsMarkdown.configure(
            text: message.details,
            config: detCfg,
            detailsState: callbacks.detailsState,
            pool: pool,
            remoteFiles: callbacks.remoteFiles,
            openURL: callbacks.openURL,
            preserveReadingPosition: callbacks.preserveReadingPosition,
            width: innerW
        )
        detailsMarkdown.frame = NSRect(x: 12, y: y, width: innerW, height: detH)
        y += detH + 12
        return ceil(y)
    }
}

@MainActor
private final class PlanStepRowView: NSView {
    private let icon = NSImageView()
    private let textView = NativeSelectableTextView()
    private let badge = NativeLabel.make(font: .systemFont(ofSize: MacType.caption), color: NativePanePalette.accent, lines: 1)
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(icon)
        addSubview(textView)
        addSubview(badge)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func estimateHeight(step: AgentTaskPlan.Step, style: TranscriptProseStyle, width: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let font = style.prose.typeface.nsFont(size: pane.smallSize)
        let badgeReserve: CGFloat = step.status == .inProgress ? 46 : 0
        let textW = max(1, width - 24 - badgeReserve)
        let sz = NativePlainTextMeasure.size(text: step.step, font: font, typeface: style.prose.typeface, width: textW)
        return max(18, ceil(sz.height))
    }

    func configure(step: AgentTaskPlan.Step, style: TranscriptProseStyle, width: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        let symbolName = step.status == .completed ? "checkmark.circle.fill"
            : step.status == .inProgress ? "circle.inset.filled" : "circle"
        let iconColor = step.status == .inProgress ? NSColor(AppTheme.stateBusy) : palette.muted
        icon.image = NativePanePalette.symbol(symbolName, size: pane.smallSize, color: iconColor)
        icon.setAccessibilityLabel(step.status == .completed ? "Completed" : step.status == .inProgress ? "In Progress" : "To-dos")
        icon.frame = NSRect(x: 0, y: 2, width: 15, height: 15)

        var badgeW: CGFloat = 0
        if step.status == .inProgress {
            badge.isHidden = false
            badge.font = .systemFont(ofSize: max(10, pane.smallSize - 1))
            badge.textColor = NSColor(AppTheme.stateBusy)
            badge.stringValue = L10n.tr("In Progress")
            badge.sizeToFit()
            badgeW = ceil(badge.frame.width) + 9
            badge.frame = NSRect(x: width - ceil(badge.frame.width), y: 1, width: ceil(badge.frame.width), height: ceil(badge.frame.height))
        } else {
            badge.isHidden = true
        }

        let textW = max(1, width - 24 - badgeW)
        let sz = textView.configure(
            text: step.step,
            typeface: style.prose.typeface,
            size: pane.smallSize,
            color: step.status == .completed ? palette.muted : palette.foreground,
            width: textW
        )
        let h = max(18, ceil(sz.height))
        textView.frame = NSRect(x: 24, y: 0, width: textW, height: ceil(sz.height))
        return h
    }
}

@MainActor
final class TranscriptTaskPlanCardView: NativeSurfaceView {
    private let headerButton = NativeCustomButton(frame: .zero)
    private let chevronView = NSImageView()
    private var explanationView: NativeSelectableTextView?
    private var stepViews: [PlanStepRowView] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        borderWidth = 1
        headerButton.horizontalPadding = 0
        headerButton.spacing = 8
        addSubview(headerButton)
        addSubview(chevronView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func visibleSteps(for plan: TranscriptRowSnapshot.Plan) -> [AgentTaskPlan.Step] {
        if plan.expanded { return plan.value.steps }
        if let cur = plan.value.current { return [cur] }
        if !plan.value.isComplete, let next = plan.value.steps.first(where: { $0.status == .pending }) { return [next] }
        return []
    }

    static func cellHeight(plan: TranscriptRowSnapshot.Plan, style: TranscriptProseStyle, columnWidth: CGFloat) -> CGFloat {
        let pane = AgentPaneStyle.current
        let innerW = max(1, columnWidth - 24)
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize, weight: .medium)
        var y: CGFloat = 12 + max(18, ceil(smallFont.ascender - smallFont.descender + smallFont.leading))

        if plan.expanded, let exp = plan.value.explanation, !exp.isEmpty {
            y += 10
            let sz = NativePlainTextMeasure.size(text: exp, font: style.prose.typeface.nsFont(size: pane.smallSize), typeface: style.prose.typeface, width: innerW)
            y += ceil(sz.height)
        }

        for step in visibleSteps(for: plan) {
            y += 10
            y += PlanStepRowView.estimateHeight(step: step, style: style, width: innerW)
        }
        y += 12
        return max(1, ceil(y + style.gap))
    }

    func configure(plan: TranscriptRowSnapshot.Plan, style: TranscriptProseStyle, width: CGFloat, onToggle: @escaping () -> Void) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        cornerRadius = pane.radius
        fillColor = palette.messageSurface
        borderColor = palette.muted.withAlphaComponent(0.15)

        let innerW = max(1, width - 24)
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize, weight: .medium)
        let headerH = max(18, ceil(smallFont.ascender - smallFont.descender + smallFont.leading))

        headerButton.iconImage = NativePanePalette.symbol(plan.value.isComplete ? "checkmark.circle" : "checklist", size: pane.smallSize, color: palette.foreground)
        headerButton.titleText = plan.value.isComplete ? "Task Completed" : "Task Progress"
        headerButton.titleFont = smallFont
        headerButton.titleColor = palette.foreground
        headerButton.badgeText = "\(plan.value.completedCount)/\(plan.value.steps.count)"
        headerButton.badgeColor = palette.muted
        headerButton.accessibilityCustomLabel = L10n.tr("%@ · %lld of %lld complete", plan.value.isComplete ? L10n.tr("Task completed") : L10n.tr("Task progress"), plan.value.completedCount, plan.value.steps.count)
        headerButton.accessibilityCustomValue = plan.expanded ? "Expanded" : "Collapsed"
        headerButton.toolTip = plan.expanded ? "Collapse Task List" : "Expand Task List"
        headerButton.onTap = onToggle
        headerButton.frame = NSRect(x: 12, y: 12, width: innerW, height: headerH)

        chevronView.image = NativePanePalette.symbol(plan.expanded ? "chevron.up" : "chevron.down", size: MacType.footnote, weight: .medium, color: palette.muted)
        chevronView.frame = NSRect(x: width - 22, y: 12 + floor((headerH - 10) * 0.5), width: 10, height: 10)

        var y: CGFloat = 12 + headerH

        if plan.expanded, let exp = plan.value.explanation, !exp.isEmpty {
            y += 10
            let ev = explanationView ?? NativeSelectableTextView()
            explanationView = ev
            if ev.superview !== self { addSubview(ev) }
            let sz = ev.configure(text: exp, typeface: style.prose.typeface, size: pane.smallSize, color: palette.muted, width: innerW)
            ev.frame = NSRect(x: 12, y: y, width: innerW, height: ceil(sz.height))
            y += ceil(sz.height)
        } else {
            explanationView?.removeFromSuperview()
        }

        let steps = Self.visibleSteps(for: plan)
        while stepViews.count < steps.count {
            stepViews.append(PlanStepRowView(frame: .zero))
        }
        for (idx, step) in steps.enumerated() {
            y += 10
            let sv = stepViews[idx]
            if sv.superview !== self { addSubview(sv) }
            let sh = sv.configure(step: step, style: style, width: innerW)
            sv.frame = NSRect(x: 12, y: y, width: innerW, height: sh)
            y += sh
        }
        if stepViews.count > steps.count {
            for idx in steps.count ..< stepViews.count {
                stepViews[idx].removeFromSuperview()
            }
        }

        y += 12
        return ceil(y)
    }
}

@MainActor
private final class SubtaskItemView: NSView {
    private var toggleButton: NativeCustomButton?
    private var titleLabel: NSTextField?
    private var statusLabel: NSTextField?
    private var chevronView: NSImageView?
    private var markdownView: NativeMarkdownContainerView?
    private var emptyStatusLabel: NSTextField?
    private var instructionsButton: NativeCustomButton?
    private var instructionsTextView: NativeSelectableTextView?
    private var collapsedFailureLabel: NSTextField?
    var onIntrinsicHeightChanged: (() -> Void)?

    override var isFlipped: Bool { true }

    func reset() {
        markdownView?.reset()
    }

    private static func markdownConfig(rowID: UInt64, taskID: Int, style: TranscriptProseStyle, isDark: Bool, callbacks: TranscriptRowCallbacks) -> NativeMarkdownConfiguration {
        let pane = AgentPaneStyle.current
        let pStyle = AgentProseStyle(
            bodySize: pane.smallSize,
            lineSpacing: 4,
            blockSpacing: 8,
            itemSpacing: 3,
            foreground: pane.foreground,
            strongWeight: pane.strongWeight,
            typeface: style.prose.typeface,
            componentSpacing: AgentContentSpacing.component,
            strongForeground: pane.strongForeground
        )
        return NativeMarkdownConfiguration(
            proseStyle: pStyle,
            isDark: isDark,
            visualizationRemote: callbacks.agentRemote,
            imageDirectory: callbacks.cwd,
            detailsPrefix: "\(rowID)/subtask-\(taskID)"
        )
    }

    static func estimateHeight(
        rowID: UInt64,
        task: AgentSubtasks.Task,
        showHeader: Bool,
        bodyOpen: Bool,
        instructionsOpen: Bool,
        style: TranscriptProseStyle,
        isDark: Bool,
        callbacks: TranscriptRowCallbacks,
        width: CGFloat
    ) -> CGFloat {
        let pane = AgentPaneStyle.current
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize)
        let lineH = ceil(smallFont.ascender - smallFont.descender + smallFont.leading)
        var y: CGFloat = 0

        if showHeader {
            let statusW = ceil((task.status.label as NSString).size(withAttributes: [.font: smallFont]).width) + 8
            let titleW = max(20, width - 18 - statusW)
            let measured = NativePlainTextMeasure.size(text: task.title, font: smallFont, typeface: style.prose.typeface, width: titleW)
            y += max(18, min(lineH * 2 + 2, ceil(measured.height)))
        }

        let bodyIndent: CGFloat = showHeader ? 18 : 0
        let bodyW = max(1, width - bodyIndent)
        if bodyOpen {
            if showHeader { y += 10 }
            if !task.result.isEmpty {
                let cfg = markdownConfig(rowID: rowID, taskID: task.id, style: style, isDark: isDark, callbacks: callbacks)
                y += NativeMarkdownContainerView.measureHeight(text: task.result, config: cfg, detailsState: callbacks.detailsState, width: bodyW)
            } else {
                y += max(16, lineH)
            }
            if !task.prompt.isEmpty {
                y += 8 + max(18, lineH)
                if instructionsOpen {
                    let psz = NativePlainTextMeasure.size(text: task.prompt, font: smallFont, lineSpacing: 4, typeface: style.prose.typeface, width: bodyW)
                    y += 8 + ceil(psz.height)
                }
            }
        } else if task.failureSummary != nil {
            if showHeader { y += 10 }
            y += max(16, lineH)
        }
        return ceil(y)
    }

    func configure(
        rowID: UInt64,
        task: AgentSubtasks.Task,
        showHeader: Bool,
        bodyOpen: Bool,
        instructionsOpen: Bool,
        style: TranscriptProseStyle,
        isDark: Bool,
        pool: NativeMarkdownComponentPool,
        callbacks: TranscriptRowCallbacks,
        width: CGFloat
    ) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        let smallFont = style.prose.typeface.nsFont(size: pane.smallSize)
        let lineH = ceil(smallFont.ascender - smallFont.descender + smallFont.leading)
        var y: CGFloat = 0

        if showHeader {
            let btn = toggleButton ?? NativeCustomButton(frame: .zero)
            toggleButton = btn
            if btn.superview !== self { addSubview(btn) }
            btn.accessibilityCustomLabel = task.title
            btn.accessibilityCustomValue = bodyOpen ? "Expanded" : "Collapsed"
            btn.onTap = { callbacks.toggleSubtask(rowID, task.id, false) }

            let chev = chevronView ?? NSImageView()
            chevronView = chev
            if chev.superview !== self { addSubview(chev) }
            chev.image = NativePanePalette.symbol(bodyOpen ? "chevron.down" : "chevron.right", size: MacIcon.small, weight: .medium, color: palette.foreground)

            let sl = statusLabel ?? NativeLabel.make(font: smallFont, color: palette.muted, lines: 1)
            statusLabel = sl
            if sl.superview !== self { addSubview(sl) }
            sl.font = smallFont
            sl.textColor = palette.muted
            sl.stringValue = task.status.label
            sl.sizeToFit()

            let tl = titleLabel ?? NativeLabel.make(font: smallFont, color: palette.foreground, lines: 2, breakMode: .byTruncatingTail)
            titleLabel = tl
            if tl.superview !== self { addSubview(tl) }
            tl.font = smallFont
            tl.textColor = palette.foreground
            tl.stringValue = task.title

            let statusW = ceil(sl.frame.width)
            let titleW = max(20, width - 18 - statusW - 8)
            let titleH = max(18, min(lineH * 2 + 2, ceil(tl.sizeThatFits(NSSize(width: titleW, height: lineH * 2 + 4)).height)))
            btn.frame = NSRect(x: 0, y: 0, width: width, height: titleH)
            chev.frame = NSRect(x: 0, y: 3, width: 10, height: 10)
            tl.frame = NSRect(x: 18, y: 0, width: titleW, height: titleH)
            sl.frame = NSRect(x: width - statusW, y: 0, width: statusW, height: ceil(sl.frame.height))
            y += titleH
        } else {
            toggleButton?.removeFromSuperview()
            chevronView?.removeFromSuperview()
            titleLabel?.removeFromSuperview()
            statusLabel?.removeFromSuperview()
        }

        let bodyIndent: CGFloat = showHeader ? 18 : 0
        let bodyW = max(1, width - bodyIndent)

        if bodyOpen {
            collapsedFailureLabel?.removeFromSuperview()
            if showHeader { y += 10 }
            if !task.result.isEmpty {
                emptyStatusLabel?.removeFromSuperview()
                let md = markdownView ?? NativeMarkdownContainerView(frame: .zero)
                markdownView = md
                md.onIntrinsicHeightChanged = { [weak self] in self?.onIntrinsicHeightChanged?() }
                if md.superview !== self { addSubview(md) }
                let cfg = Self.markdownConfig(rowID: rowID, taskID: task.id, style: style, isDark: isDark, callbacks: callbacks)
                let mh = md.configure(
                    text: task.result,
                    config: cfg,
                    detailsState: callbacks.detailsState,
                    pool: pool,
                    remoteFiles: callbacks.remoteFiles,
                    openURL: callbacks.openURL,
                    preserveReadingPosition: callbacks.preserveReadingPosition,
                    width: bodyW
                )
                md.frame = NSRect(x: bodyIndent, y: y, width: bodyW, height: mh)
                y += mh
            } else {
                markdownView?.removeFromSuperview()
                let el = emptyStatusLabel ?? NativeLabel.make(font: smallFont, color: palette.muted, lines: 1)
                emptyStatusLabel = el
                if el.superview !== self { addSubview(el) }
                el.font = smallFont
                el.textColor = palette.muted
                el.stringValue = task.status == .running ? "Running subsession…"
                    : task.status == .completed ? "Subsession finished without returning a message."
                    : task.status == .interrupted ? "Subsession stopped without returning a result." : "No result yet."
                el.sizeToFit()
                let eh = max(16, ceil(el.frame.height))
                el.frame = NSRect(x: bodyIndent, y: y, width: bodyW, height: eh)
                y += eh
            }

            if !task.prompt.isEmpty {
                y += 8
                let ib = instructionsButton ?? NativeCustomButton(frame: .zero)
                instructionsButton = ib
                ib.horizontalPadding = 0
                ib.spacing = 5
                ib.iconImage = NativePanePalette.symbol(instructionsOpen ? "chevron.down" : "chevron.right", size: MacIcon.small, weight: .medium, color: palette.muted)
                ib.titleText = L10n.tr("Task Description")
                ib.titleFont = smallFont
                ib.titleColor = palette.muted
                ib.accessibilityCustomValue = instructionsOpen ? "Expanded" : "Collapsed"
                ib.onTap = { callbacks.toggleSubtask(rowID, task.id, true) }
                if ib.superview !== self { addSubview(ib) }
                let ibH = max(18, lineH)
                ib.frame = NSRect(x: bodyIndent, y: y, width: min(bodyW, ib.fittingWidth() + 8), height: ibH)
                y += ibH

                if instructionsOpen {
                    y += 8
                    let tv = instructionsTextView ?? NativeSelectableTextView()
                    instructionsTextView = tv
                    if tv.superview !== self { addSubview(tv) }
                    let psz = tv.configure(text: task.prompt, typeface: style.prose.typeface, size: pane.smallSize, lineSpacing: 4, color: palette.muted, width: bodyW)
                    tv.frame = NSRect(x: bodyIndent, y: y, width: bodyW, height: ceil(psz.height))
                    y += ceil(psz.height)
                } else {
                    instructionsTextView?.removeFromSuperview()
                }
            } else {
                instructionsButton?.removeFromSuperview()
                instructionsTextView?.removeFromSuperview()
            }
        } else {
            markdownView?.removeFromSuperview()
            emptyStatusLabel?.removeFromSuperview()
            instructionsButton?.removeFromSuperview()
            instructionsTextView?.removeFromSuperview()
            if let failure = task.failureSummary {
                if showHeader { y += 10 }
                let fl = collapsedFailureLabel ?? NativeLabel.make(font: smallFont, color: palette.muted, lines: 1, breakMode: .byTruncatingTail)
                collapsedFailureLabel = fl
                if fl.superview !== self { addSubview(fl) }
                fl.font = smallFont
                fl.textColor = palette.muted
                fl.stringValue = failure
                let fh = max(16, lineH)
                fl.frame = NSRect(x: bodyIndent, y: y, width: bodyW, height: fh)
                y += fh
            } else {
                collapsedFailureLabel?.removeFromSuperview()
            }
        }
        return ceil(y)
    }
}

@MainActor
final class TranscriptSubtasksCardView: NativeSurfaceView {
    private let headerButton = NativeCustomButton(frame: .zero)
    private let headerIcon = NSImageView()
    private let headerTitle = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary, weight: .medium), color: NativePanePalette.text, lines: 2, breakMode: .byTruncatingTail)
    private let headerSummary = NativeLabel.make(font: .systemFont(ofSize: MacType.secondary, weight: .medium), color: NativePanePalette.mutedText, lines: 2, breakMode: .byWordWrapping)
    private let headerChevron = NSImageView()
    private var collapsedFailureLabel: NSTextField?
    private var itemViews: [Int: SubtaskItemView] = [:]
    var onIntrinsicHeightChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        borderWidth = 1
        addSubview(headerButton)
        addSubview(headerIcon)
        addSubview(headerTitle)
        addSubview(headerSummary)
        addSubview(headerChevron)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func reset() {
        itemViews.values.forEach { $0.reset(); $0.removeFromSuperview() }
        itemViews.removeAll()
    }

    static func cellHeight(
        rowID: UInt64,
        subtasks: TranscriptRowSnapshot.Subtasks,
        style: TranscriptProseStyle,
        isDark: Bool,
        callbacks: TranscriptRowCallbacks,
        columnWidth: CGFloat
    ) -> CGFloat {
        let pane = AgentPaneStyle.current
        let innerW = max(1, columnWidth - 20)
        let headerFont = style.prose.typeface.nsFont(size: pane.smallSize, weight: .medium)
        let lineH = ceil(headerFont.ascender - headerFont.descender + headerFont.leading)
        let batch = subtasks.value
        let summaryStr = batch.tasks.count == 1 ? batch.tasks[0].status.label : batch.summary
        let sumW = min(floor(innerW * 0.45), ceil((summaryStr as NSString).size(withAttributes: [.font: MetricTypography.font(size: pane.smallSize, weight: .medium)]).width) + 4)
        let titleStr = batch.tasks.count == 1 ? L10n.tr("Subsession · %@", batch.tasks[0].title) : "Subsession"
        let titleW = max(30, innerW - 22 - sumW - 18 - 8)
        let titleMeasured = NativePlainTextMeasure.size(text: titleStr, font: headerFont, typeface: style.prose.typeface, width: titleW)
        let headerH = max(18, min(lineH * 2 + 2, ceil(titleMeasured.height)))

        var y: CGFloat = 10 + headerH
        if subtasks.expanded {
            for task in batch.tasks {
                y += 10
                y += SubtaskItemView.estimateHeight(
                    rowID: rowID,
                    task: task,
                    showHeader: batch.tasks.count > 1,
                    bodyOpen: batch.tasks.count == 1 || subtasks.expandedTasks.contains(task.id),
                    instructionsOpen: subtasks.expandedInstructions.contains(task.id),
                    style: style,
                    isDark: isDark,
                    callbacks: callbacks,
                    width: innerW
                )
            }
        } else if batch.tasks.contains(where: { $0.status == .failed && $0.failureSummary != nil }) {
            y += 10 + max(16, lineH)
        }
        y += 10
        return max(1, ceil(y + style.gap))
    }

    func configure(
        rowID: UInt64,
        subtasks: TranscriptRowSnapshot.Subtasks,
        style: TranscriptProseStyle,
        isDark: Bool,
        pool: NativeMarkdownComponentPool,
        callbacks: TranscriptRowCallbacks,
        width: CGFloat
    ) -> CGFloat {
        let pane = AgentPaneStyle.current
        let palette = NativePanePalette.resolve(pane)
        cornerRadius = pane.radius
        fillColor = palette.card
        borderColor = palette.border

        let batch = subtasks.value
        let innerW = max(1, width - 20)
        let headerFont = style.prose.typeface.nsFont(size: pane.smallSize, weight: .medium)
        let lineH = ceil(headerFont.ascender - headerFont.descender + headerFont.leading)

        headerIcon.image = NativePanePalette.symbol("person.2", size: pane.smallSize, color: palette.muted)
        let titleStr = batch.tasks.count == 1 ? L10n.tr("Subsession · %@", batch.tasks[0].title) : "Subsession"
        headerTitle.font = headerFont
        headerTitle.textColor = palette.foreground
        headerTitle.stringValue = titleStr

        let summaryStr = batch.tasks.count == 1 ? batch.tasks[0].status.label : batch.summary
        headerSummary.font = MetricTypography.font(size: pane.smallSize, weight: .medium)
        headerSummary.textColor = palette.muted
        headerSummary.alignment = .right
        headerSummary.stringValue = summaryStr
        headerSummary.sizeToFit()

        headerChevron.image = NativePanePalette.symbol(subtasks.expanded ? "chevron.up" : "chevron.down", size: MacType.footnote, weight: .medium, color: palette.muted)

        let sumW = min(floor(innerW * 0.45), ceil(headerSummary.frame.width) + 2)
        let titleW = max(30, innerW - 22 - sumW - 18 - 8)
        let titleH = max(18, min(lineH * 2 + 2, ceil(headerTitle.sizeThatFits(NSSize(width: titleW, height: lineH * 2 + 4)).height)))
        let headerH = max(titleH, ceil(headerSummary.frame.height))

        headerButton.accessibilityCustomLabel = titleStr
        headerButton.accessibilityCustomValue = subtasks.expanded ? "Expanded" : "Collapsed"
        headerButton.toolTip = subtasks.expanded ? "Collapse Subsession" : "Expand Subsession Result"
        headerButton.onTap = { callbacks.toggleSubtasks(rowID) }
        headerButton.frame = NSRect(x: 10, y: 10, width: innerW, height: headerH)

        headerIcon.frame = NSRect(x: 10, y: 12, width: 15, height: 14)
        headerTitle.frame = NSRect(x: 32, y: 10, width: titleW, height: titleH)
        headerChevron.frame = NSRect(x: width - 20, y: 13, width: 10, height: 10)
        headerSummary.frame = NSRect(x: width - 28 - sumW, y: 10, width: sumW, height: ceil(headerSummary.frame.height))

        var y: CGFloat = 10 + headerH
        var usedTasks: Set<Int> = []

        if subtasks.expanded {
            collapsedFailureLabel?.removeFromSuperview()
            for task in batch.tasks {
                y += 10
                usedTasks.insert(task.id)
                let iv = itemViews[task.id] ?? SubtaskItemView(frame: .zero)
                itemViews[task.id] = iv
                iv.onIntrinsicHeightChanged = { [weak self] in self?.onIntrinsicHeightChanged?() }
                if iv.superview !== self { addSubview(iv) }
                let ih = iv.configure(
                    rowID: rowID,
                    task: task,
                    showHeader: batch.tasks.count > 1,
                    bodyOpen: batch.tasks.count == 1 || subtasks.expandedTasks.contains(task.id),
                    instructionsOpen: subtasks.expandedInstructions.contains(task.id),
                    style: style,
                    isDark: isDark,
                    pool: pool,
                    callbacks: callbacks,
                    width: innerW
                )
                iv.frame = NSRect(x: 10, y: y, width: innerW, height: ih)
                y += ih
            }
        } else {
            if let failure = batch.tasks.first(where: { $0.status == .failed })?.failureSummary {
                y += 10
                let fl = collapsedFailureLabel ?? NativeLabel.make(font: style.prose.typeface.nsFont(size: pane.smallSize), color: palette.muted, lines: 1, breakMode: .byTruncatingTail)
                collapsedFailureLabel = fl
                if fl.superview !== self { addSubview(fl) }
                fl.font = style.prose.typeface.nsFont(size: pane.smallSize)
                fl.textColor = palette.muted
                fl.stringValue = failure
                let fh = max(16, lineH)
                fl.frame = NSRect(x: 10, y: y, width: innerW, height: fh)
                y += fh
            } else {
                collapsedFailureLabel?.removeFromSuperview()
            }
        }

        for (k, v) in itemViews where !usedTasks.contains(k) {
            v.reset()
            v.removeFromSuperview()
            itemViews.removeValue(forKey: k)
        }

        y += 10
        return ceil(y)
    }
}
