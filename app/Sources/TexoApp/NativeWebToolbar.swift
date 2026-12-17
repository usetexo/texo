import AppKit
import TexoCore

@MainActor
final class WebDownloadAnchor {
    weak var toolbar: NativeWebToolbar?
    var frame: NSRect { toolbar?.downloadFrame ?? .zero }
}

@MainActor
private final class AddressField: NSTextField {
    var focusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        ASCIIKeyboard.engage()
        focusChanged?(true)
        return true
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        focusChanged?(false)
    }
}

@MainActor
final class NativeWebToolbar: NSView, NSTextFieldDelegate {
    override var isFlipped: Bool { true }
    private let navigation = MacToolbarPlate(frame: .zero)
    private let location = MacToolbarPlate(frame: .zero)
    private let actions = MacToolbarPlate(frame: .zero)
    private let identity = MacToolbarPlate(frame: .zero)
    private let sessionPlate = MacToolbarPlate(frame: .zero)
    private let field = AddressField(frame: .zero)
    private let back = icon("chevron.left", "Back")
    private let forward = icon("chevron.right", "Forward")
    private let reload = icon("arrow.clockwise", "Refresh")
    private let download = icon("arrow.down", "Downloads")
    private let debug = icon("wrench.and.screwdriver", "Web developer tools")
    private let external = icon(nil, "Open in default browser")
    private let more = icon("slider.horizontal.3", "Browser tools")
    private var combinedMenu = false
    private let collapse = icon("arrow.right.to.line", "Collapse Right Pane")
    private let profileButton = NativeCustomButton(frame: .zero)
    private let engineLabel = NSTextField(labelWithString: "")
    private var environment: NativeBrowserEnvironmentButton?
    private var sessionMenu: NativeSessionMenuButtonView?
    private var pane: WebPane?
    private var focusRequest: Int?
    private var addressRequest: Int?
    private var active = false
    private var wantsFocus = false
    private var profileMenu: (() -> NSMenu)?
    private var profileName: String?
    private var loading = false
    private var progress: CAShapeLayer?
    var downloadFrame: NSRect { download.isHidden ? more.frame : download.frame }

    private static func icon(_ name: String?, _ title: String) -> NativeCustomButton {
        let button = NativeCustomButton(frame: .zero)
        button.shapeStyle = .circle
        button.hoverFill = NSColor(AppTheme.surfaceHover)
        button.titleColor = NativePanePalette.mutedText
        button.hoverTitleColor = NativePanePalette.text
        button.toolTip = L10n.tr(title)
        button.accessibilityCustomLabel = button.toolTip
        button.iconImage = name.flatMap { NativePanePalette.symbol($0, size: MacType.list, weight: .medium) }
        return button
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("web-toolbar")
        more.identifier = NSUserInterfaceItemIdentifier("web-tools")
        download.identifier = NSUserInterfaceItemIdentifier("web-downloads")
        collapse.identifier = NSUserInterfaceItemIdentifier("web-collapse")
        for view in [navigation, location, identity, actions, sessionPlate] { addSubview(view) }
        for view in [back, forward, reload, download, debug, external, more, collapse, profileButton] { addSubview(view) }
        addSubview(engineLabel)
        addSubview(field)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.font = .systemFont(ofSize: MacType.list)
        field.textColor = NativePanePalette.text
        field.placeholderString = L10n.tr("Enter URL")
        field.setAccessibilityIdentifier("web-address-field")
        field.setAccessibilityLabel(L10n.tr("Browser address bar"))
        field.target = self
        field.action = #selector(submit)
        field.delegate = self
        field.focusChanged = { [weak self] focused in
            guard let self else { return }
            location.borderColor = focused ? NativePanePalette.accent : NSColor(AppTheme.shellEdge)
            location.borderWidth = focused || !MacShell.glass ? MacLine.hairline : 0
        }

        external.iconImage = WebIcon.nsImage(size: MacType.list)
        debug.toolTip = L10n.tr("Web developer tools. Use the menu to switch between embedded and separate windows.")
        collapse.toolTip = L10n.tr("Collapse the right pane (⌘W). The session keeps running and stays in the sidebar.")
        back.onTap = { [weak self] in self?.pane?.goBack() }
        forward.onTap = { [weak self] in self?.pane?.goForward() }
        reload.onTap = { [weak self] in self?.pane?.reloadOrStop() }
        debug.onTap = { [weak self] in _ = self?.pane?.showDeveloperTools() }
        external.onTap = { [weak self] in self?.pane?.openInDefaultBrowser() }
        more.onTap = { [weak self] in self?.showTools() }
        profileButton.shapeStyle = .capsule
        profileButton.titleFont = .systemFont(ofSize: MacType.secondary, weight: .medium)
        profileButton.titleColor = NativePanePalette.text
        profileButton.horizontalPadding = MacSpace.x6
        profileButton.spacing = MacSpace.x4
        profileButton.lineBreakMode = .byTruncatingTail
        profileButton.iconImage = NativePanePalette.symbol("circle.fill", size: MacIcon.micro)
        profileButton.onTap = { [weak self] in
            guard let self, let menu = profileMenu?() else { return }
            MenuAnchor.present(menu, profileButton)
        }
        engineLabel.font = .systemFont(ofSize: MacType.caption, weight: .medium)
        engineLabel.textColor = NativePanePalette.mutedText
        engineLabel.lineBreakMode = .byTruncatingTail
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(pane: WebPane, active: Bool, focus: Int, addressFocus: Int,
                profile: String?, engine: String?, profileMenu: (() -> NSMenu)?,
                toggleDownloads: @escaping () -> Void,
                session: WebSessionMenu?, windowState: WindowState?, close: (() -> Void)?) {
        let replaced = self.pane !== pane
        self.pane = pane
        self.active = active
        if !active { wantsFocus = false }
        if active && ((addressFocus > 0 && addressRequest != addressFocus)
                      || (focusRequest != focus && pane.currentURL == WebAddress.blank)) {
            wantsFocus = true
            DispatchQueue.main.async { [weak self] in self?.applyFocus() }
        }
        focusRequest = focus
        addressRequest = addressFocus
        if field.stringValue != pane.address {
            field.stringValue = pane.address
            if let editor = field.currentEditor(), editor.string != pane.address { editor.string = pane.address }
        }
        if back.isEnabled != pane.canGoBack { back.isEnabled = pane.canGoBack }
        if forward.isEnabled != pane.canGoForward { forward.isEnabled = pane.canGoForward }
        if loading != pane.isLoading {
            loading = pane.isLoading
            reload.iconImage = NativePanePalette.symbol(loading ? "xmark" : "arrow.clockwise", size: MacType.list, weight: .medium)
            reload.toolTip = loading ? L10n.tr("Stop") : L10n.tr("Refresh")
            reload.accessibilityCustomLabel = reload.toolTip
        }
        if replaced { debug.menu = Self.developerMenu(for: pane) }
        download.onTap = toggleDownloads
        updateDownload(pane.downloads)
        self.profileMenu = profileMenu
        if replaced || profileName != profile || (profileButton.trailingIconImage != nil) != (profileMenu != nil) {
            profileName = profile
            configureProfile(pane: pane, name: profile, selectable: profileMenu != nil)
        }
        if engineLabel.stringValue != (engine ?? "") {
            engineLabel.stringValue = engine ?? ""
            engineLabel.toolTip = engine.map {
                L10n.tr("This tab uses the %@ engine selected in Web Engine settings. Each engine keeps its own cookies and sign-in state.", $0)
            }
            needsLayout = true
        }
        if (collapse.onTap == nil) != (close == nil) { needsLayout = true }
        collapse.onTap = close
        if let session {
            if sessionMenu?.sessionID != session.sessionID || sessionMenu?.model !== session.model {
                sessionMenu?.removeFromSuperview()
                environment?.removeFromSuperview()
                let menu = NativeSessionMenuButtonView(sessionID: session.sessionID, fallback: session.fallback, model: session.model)
                let env = NativeBrowserEnvironmentButton(sessionID: session.sessionID, model: session.model)
                menu.browserEnvironment = { [weak self] in self?.showBrowserEnvironment() }
                addSubview(menu)
                addSubview(env)
                sessionMenu = menu
                environment = env
                needsLayout = true
            }
            sessionMenu?.windowState = windowState
            sessionMenu?.fallbackSession = session.fallback
            environment?.windowState = windowState
        } else if sessionMenu != nil {
            sessionMenu?.removeFromSuperview()
            environment?.removeFromSuperview()
            sessionMenu = nil
            environment = nil
            needsLayout = true
        }
    }

    private func configureProfile(pane: WebPane, name: String?, selectable: Bool) {
        profileButton.titleText = name ?? ""
        profileButton.iconTint = NSColor(AppTheme.profileColor(pane.paletteIndex))
        profileButton.trailingIconImage = selectable ? NativePanePalette.symbol("chevron.down", size: MacIcon.small) : nil
        profileButton.hoverFill = selectable ? NSColor(AppTheme.surfaceHover) : .clear
        profileButton.setAccessibilityIdentifier(selectable ? "web-profile-picker" : nil)
        profileButton.setAccessibilityRole(selectable ? .button : .staticText)
        if let name {
            profileButton.accessibilityCustomLabel = L10n.tr("Current browser profile: %@", name)
            profileButton.toolTip = selectable ? L10n.tr("Switch this tab’s browser profile and reload the page") :
                L10n.tr("This tab uses the “%@” profile. Its cookies and sign-in state are separate from other profiles.", name)
        }
        needsLayout = true
    }

    private func updateDownload(_ downloads: WebDownloads) {
        let count = downloads.runningCount
        if count == 0 && progress == nil { return }
        download.titleColor = count > 0 ? NativePanePalette.accent : NativePanePalette.mutedText
        download.toolTip = count > 0 ? L10n.tr("Active downloads: %lld", count) : L10n.tr("Downloads")
        download.accessibilityCustomLabel = download.toolTip
        guard count > 0 else {
            progress?.removeFromSuperlayer()
            progress = nil
            return
        }
        let ring = progress ?? CAShapeLayer()
        if progress == nil {
            progress = ring
            ring.lineWidth = MacLine.rail
            ring.fillColor = nil
            ring.lineCap = .round
            download.layer?.addSublayer(ring)
            needsLayout = true
        }
        let fraction = downloads.overallFraction
        ring.strokeColor = NativePanePalette.accent.cgColor
        ring.opacity = fraction == nil ? 0.3 : 1
        ring.strokeEnd = fraction ?? 1
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if wantsFocus { DispatchQueue.main.async { [weak self] in self?.applyFocus() } }
    }

    private func applyFocus() {
        guard wantsFocus, active, let window else { return }
        wantsFocus = false
        window.makeFirstResponder(field)
        (field.currentEditor() as? NSTextView)?.selectAll(nil)
    }

    override func mouseDown(with event: NSEvent) {
        if location.frame.contains(convert(event.locationInWindow, from: nil)) {
            window?.makeFirstResponder(field)
        } else {
            super.mouseDown(with: event)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        if pane?.address != field.stringValue { pane?.address = field.stringValue }
    }

    @objc private func submit() {
        guard let pane else { return }
        pane.address = field.stringValue
        window?.makeFirstResponder(nil)
        pane.commitAddress()
    }

    private static func developerMenu(for pane: WebPane) -> NSMenu {
        let menu = TexoMenu.make()
        menu.addActionItem(title: L10n.tr("Embed in page")) { _ = pane.showDeveloperTools(placement: .embedded) }
        menu.addActionItem(title: L10n.tr("Separate window")) { _ = pane.showDeveloperTools(placement: .detached) }
        menu.addActionItem(title: L10n.tr("Close developer tools")) { pane.closeDeveloperTools() }
        return menu
    }

    func showBrowserEnvironment() {
        guard let sessionMenu else { return }
        environment?.togglePopover(from: sessionMenu.isHidden ? more : sessionMenu)
    }

    private func showTools() {
        guard let pane else { return }
        let menu = TexoMenu.make()
        func include(_ button: NativeCustomButton) {
            let title = button.accessibilityCustomLabel ?? ""
            menu.addActionItem(title: title, enabled: button.isEnabled) { button.performClick(nil) }
        }
        if navigation.isHidden {
            include(back)
            include(forward)
            include(reload)
        }
        if download.isHidden { include(download) }
        if sessionMenu?.isHidden == true {
            menu.addActionItem(title: L10n.tr("Browser Environment")) { [weak self] in self?.showBrowserEnvironment() }
        }
        if let sessionMenu, sessionMenu.isHidden, let submenu = sessionMenu.makeSessionMenu() {
            menu.addActionItem(title: L10n.tr("Session Menu")) {}.submenu = submenu
        }
        if profileButton.isHidden, let profileName {
            let item = menu.addActionItem(title: profileName, enabled: profileMenu != nil) {}
            item.submenu = profileMenu?()
        }
        if engineLabel.isHidden, !engineLabel.stringValue.isEmpty { menu.addDisabledLabel(engineLabel.stringValue) }
        include(debug)
        let placement = Self.developerMenu(for: pane)
        menu.addActionItem(title: L10n.tr("Placement")) {}.submenu = placement
        include(external)
        MenuAnchor.present(menu, more)
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let compact = width < 560
        let overflow = width < 440 || (!engineLabel.stringValue.isEmpty && width < 520)
        let minimal = width < 300
        let takeover = environment?.canTakeOver == true
        let tight = takeover && width < 140
        let gap = tight ? MacSpace.x2 : (compact ? MacSpace.x4 : MacSpace.x8)
        let edge = tight ? MacSpace.x2 : (compact ? MacSpace.x4 : MacSpace.x10)
        let pad = tight ? 0 : (compact ? MacSpace.x2 : MacSpace.x4)
        let slot = compact ? MacSpace.x24 : MacSpace.x32
        let height = MacShell.toolGroupHeight
        func rect(_ x: CGFloat, _ w: CGFloat, _ h: CGFloat = MacControl.compact) -> NSRect {
            NSRect(x: x, y: floor(bounds.midY - h / 2), width: max(0, w), height: h)
        }
        func group(_ plate: NSView, _ x: CGFloat, _ controls: [NSView]) -> CGFloat {
            let w = 2 * pad + slot * CGFloat(controls.count)
            plate.frame = rect(x, w, height)
            for (index, control) in controls.enumerated() {
                let size = min(MacControl.compact, slot)
                control.frame = rect(x + pad + CGFloat(index) * slot + (slot - size) / 2, size, size)
            }
            return x + w
        }

        var left = edge
        var right = width - edge
        for view in [navigation, back, forward, reload] { view.isHidden = minimal }
        if !minimal { left = group(navigation, left, [back, forward, reload]) + gap }

        collapse.isHidden = collapse.onTap == nil
        if !collapse.isHidden {
            right -= MacControl.minimumTarget
            collapse.frame = rect(right, MacControl.minimumTarget, MacControl.minimumTarget)
            right -= gap
        }
        sessionPlate.isHidden = sessionMenu == nil || width < 180
        sessionMenu?.isHidden = sessionPlate.isHidden
        let combined = sessionMenu != nil && sessionPlate.isHidden
        if combined != combinedMenu {
            combinedMenu = combined
            more.iconImage = NativePanePalette.symbol(combined ? "ellipsis" : "slider.horizontal.3", size: MacType.list, weight: .medium)
        }
        environment?.isHidden = !takeover
        if !sessionPlate.isHidden, let sessionMenu {
            var controls: [NSView] = [sessionMenu]
            if takeover, let environment { controls.insert(environment, at: 0) }
            right -= slot * CGFloat(controls.count) + 2 * pad
            _ = group(sessionPlate, right, controls)
            right -= gap
        }

        more.isHidden = !overflow
        external.isHidden = overflow
        debug.isHidden = overflow
        download.isHidden = width < 240
        var tools: [NSView] = overflow ? (download.isHidden ? [more] : [download, more]) : [download, debug, external]
        if sessionPlate.isHidden, takeover, let environment { tools.insert(environment, at: 0) }
        right -= CGFloat(tools.count) * slot + 2 * pad
        _ = group(actions, right, tools)
        right -= gap
        if let ring = progress {
            let center = CGPoint(x: download.bounds.midX, y: download.bounds.midY)
            let path = CGMutablePath()
            path.addArc(center: center, radius: MacSpace.x10, startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: false)
            ring.path = path
        }

        let room = right - left
        let showEngine = !engineLabel.stringValue.isEmpty && (!overflow || room >= 280)
        let showProfile = profileName != nil && (!overflow || room >= 160)
        engineLabel.isHidden = !showEngine
        profileButton.isHidden = !showProfile
        identity.isHidden = !showEngine && !showProfile
        if !identity.isHidden {
            let measured = (engineLabel.stringValue as NSString).size(withAttributes: [.font: engineLabel.font ?? NSFont.systemFont(ofSize: MacType.caption)])
            let engineWidth = showEngine ? min(96, ceil(measured.width) + MacSpace.x20) : 0
            let profileWidth = showProfile ? min(profileButton.fittingWidth(maxWidth: 132), max(64, room - engineWidth - 144)) : 0
            let w = 2 * pad + engineWidth + profileWidth
            right -= w
            identity.frame = rect(right, w, height)
            profileButton.frame = rect(right + pad, profileWidth)
            engineLabel.frame = rect(right + pad + profileWidth + MacSpace.x6, engineWidth - MacSpace.x12, engineLabel.intrinsicContentSize.height)
            right -= gap
        }
        let addressWidth = max(0, right - left)
        let inset = tight ? MacSpace.x4 : (addressWidth < 100 ? MacSpace.x6 : MacSpace.x12)
        location.frame = rect(left, addressWidth, height)
        field.frame = rect(left + inset, addressWidth - 2 * inset, field.intrinsicContentSize.height)
    }
}
