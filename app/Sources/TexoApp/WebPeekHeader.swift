import AppKit
import SwiftUI
import TexoCore

///
///
///
///
@MainActor
final class WebPeekCardView: NSView {
    let header: WebPeekHeaderView?
    let content: NSView

    init(header: WebPeekHeaderView?, content: NSView) {
        self.header = header
        self.content = content
        super.init(frame: .zero)
        content.autoresizingMask = [.width, .height]
        header?.autoresizingMask = [.width, .maxYMargin]
        addSubview(content)
        if let header { addSubview(header) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let top = header == nil ? 0 : WebPeek.headerHeight
        header?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: top)
        content.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }
}

///
///
///
@MainActor
final class WebPeekHeaderView: NSView {
    enum Icon { case web, file, folder }

    var onClose: (() -> Void)?
    var onPromote: (() -> Void)?
    var onCopy: (() -> Void)?

    private(set) var address = ""
    private(set) var pageTitle: String?

    let copyButton = NativeCustomButton(frame: .zero)
    let promoteButton = NativeCustomButton(frame: .zero)
    let closeButton = NativeCustomButton(frame: .zero)
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let addressLabel = NSTextField(labelWithString: "")
    private var icon: Icon = .web
    private var copiedToken = 0

    var addressArea: NSRect { titleLabel.frame.union(addressLabel.frame) }
    var displayedAddress: String { addressLabel.stringValue }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.imageScaling = .scaleNone
        iconView.contentTintColor = NativePanePalette.mutedText
        addSubview(iconView)

        titleLabel.font = .systemFont(ofSize: MacType.list, weight: .medium)
        titleLabel.textColor = NativePanePalette.text
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.cell?.truncatesLastVisibleLine = true
        addSubview(titleLabel)

        addressLabel.font = .systemFont(ofSize: MacType.secondary)
        addressLabel.textColor = NativePanePalette.mutedText
        addressLabel.lineBreakMode = .byTruncatingMiddle
        addSubview(addressLabel)

        iconKey(copyButton, symbol: "link", id: "peek-copy")
        iconKey(closeButton, symbol: "xmark", id: "peek-close", weight: .semibold)
        closeButton.toolTip = "Close (Esc)"
        closeButton.onTap = { [weak self] in self?.onClose?() }
        copyButton.onTap = { [weak self] in self?.onCopy?() }

        promoteButton.titleText = L10n.tr("Open in Tab")
        promoteButton.titleFont = .systemFont(ofSize: MacType.secondary)
        promoteButton.titleColor = NativePanePalette.text
        promoteButton.iconImage = NativePanePalette.symbol("sidebar.left", size: MacType.caption)
        promoteButton.iconTint = NativePanePalette.mutedText
        promoteButton.horizontalPadding = 10
        promoteButton.spacing = 6
        promoteButton.shapeStyle = .rounded(MacRadius.medium)
        promoteButton.borderStroke = SidebarInk.hairline
        promoteButton.borderWidth = 1
        promoteButton.hoverFill = NativePanePalette.surfaceHover
        promoteButton.setAccessibilityIdentifier("peek-promote")
        promoteButton.onTap = { [weak self] in self?.onPromote?() }
        addSubview(promoteButton)
        set(address: "", title: nil, icon: .web)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    private func iconKey(_ button: NativeCustomButton, symbol: String, id: String, weight: NSFont.Weight = .medium) {
        button.iconImage = NativePanePalette.symbol(symbol, size: MacType.secondary, weight: weight)
        button.iconTint = NativePanePalette.mutedText
        button.hoverTitleColor = NativePanePalette.text
        button.shapeStyle = .rounded(MacRadius.medium)
        button.hoverFill = NativePanePalette.surfaceHover
        button.setAccessibilityIdentifier(id)
        addSubview(button)
    }


    func set(address: String, title: String?, icon: Icon) {
        self.icon = icon
        let symbol = switch icon {
        case .web: "globe"
        case .file: "doc.text"
        case .folder: "folder"
        }
        iconView.image = NativePanePalette.symbol(symbol, size: MacType.secondary)
        let web = icon == .web
        copyButton.toolTip = web ? "Copy Link (⌘L)" : "Copy Path (⌘L)"
        copyButton.accessibilityCustomLabel = web ? "Copy Link" : L10n.tr("Copy path")
        promoteButton.toolTip = web ? "Open as Tab in Sidebar (reloads once)" : "Open as File Session in Sidebar"
        setAddress(address)
        setTitle(title)
    }

    func setAddress(_ url: String) {
        address = url
        refreshAddressLabel()
        let tip = url.isEmpty ? nil : (icon == .web ? L10n.tr("Click to copy link: %@", url) : L10n.tr("Click to copy path: %@", url))
        addressLabel.toolTip = tip
        titleLabel.toolTip = tip
        needsLayout = true
    }

    func setTitle(_ title: String?) {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        pageTitle = (trimmed?.isEmpty ?? true) || trimmed == address ? nil : trimmed
        titleLabel.stringValue = pageTitle ?? ""
        titleLabel.isHidden = pageTitle == nil
        refreshAddressLabel()
        needsLayout = true
    }

    private func refreshAddressLabel() {
        if icon == .web {
            addressLabel.stringValue = address.hasPrefix("https://") ? String(address.dropFirst("https://".count)) : address
        } else if let pageTitle, (address as NSString).lastPathComponent == pageTitle {
            addressLabel.stringValue = (address as NSString).deletingLastPathComponent
        } else {
            addressLabel.stringValue = address
        }
    }

    func flashCopied() {
        copiedToken += 1
        let token = copiedToken
        copyButton.iconImage = NativePanePalette.symbol("checkmark", size: MacType.secondary, weight: .semibold)
        copyButton.iconTint = SidebarInk.statePassed
        copyButton.hoverTitleColor = SidebarInk.statePassed
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, copiedToken == token else { return }
            copyButton.iconImage = NativePanePalette.symbol("link", size: MacType.secondary, weight: .medium)
            copyButton.iconTint = NativePanePalette.mutedText
            copyButton.hoverTitleColor = NativePanePalette.text
        }
    }


    override func layout() {
        super.layout()
        let barHeight = bounds.height - 1
        let mid = barHeight / 2
        let key: CGFloat = 28
        var right = bounds.width - 8
        closeButton.frame = NSRect(x: right - key, y: (mid - key / 2).rounded(), width: key, height: key)
        right = closeButton.frame.minX - 6
        let promoteHeight: CGFloat = 26
        let promoteWidth = promoteButton.fittingWidth()
        promoteButton.frame = NSRect(x: right - promoteWidth, y: (mid - promoteHeight / 2).rounded(),
                                     width: promoteWidth, height: promoteHeight)
        right = promoteButton.frame.minX - 4
        copyButton.frame = NSRect(x: right - key, y: (mid - key / 2).rounded(), width: key, height: key)
        right = copyButton.frame.minX - 12

        iconView.frame = NSRect(x: 14, y: (mid - 8).rounded(), width: 16, height: 16)
        let textX: CGFloat = 38
        let available = max(0, right - textX)
        let titleFont = titleLabel.font ?? .systemFont(ofSize: MacType.list)
        let addressFont = addressLabel.font ?? .systemFont(ofSize: MacType.secondary)
        let titleHeight = ceil(titleLabel.cell?.cellSize.height ?? 17)
        let addressHeight = ceil(addressLabel.cell?.cellSize.height ?? 16)
        let titleY = (mid - titleHeight / 2).rounded()
        let addressY = titleY + (titleFont.ascender - addressFont.ascender).rounded()
        var addressX = textX
        if pageTitle != nil {
            let natural = ceil(titleLabel.cell?.cellSize.width ?? 0)
            let width = min(natural, (available * 0.5).rounded())
            titleLabel.frame = NSRect(x: textX, y: titleY, width: width, height: titleHeight)
            addressX = textX + width + 10
        } else {
            titleLabel.frame = NSRect(x: textX, y: titleY, width: 0, height: titleHeight)
        }
        addressLabel.frame = NSRect(x: addressX, y: addressY, width: max(0, right - addressX), height: addressHeight)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        SidebarInk.sidebar.setFill()
        bounds.fill()
        SidebarInk.hairline.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }


    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let hit, hit is NativeCustomButton || hit.superview is NativeCustomButton { return hit }
        return hit == nil ? nil : self
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !address.isEmpty, addressArea.insetBy(dx: -4, dy: -6).contains(point) { onCopy?() }
    }
}
