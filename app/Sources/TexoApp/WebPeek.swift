import AppKit
import TexoCore
import OSLog
import SwiftUI

///
///
///
///
///
///
///
///
///
///
///
@MainActor
final class WebPeek: NSObject, ObservableObject {
    /// Business-only hosts borrow the same transient Peek owner with an
    /// external Chromium/file presentation. They never construct NSPanel/WK.
    private(set) var externalPresentation: WebPeekExternalPresentation?
    func useExternalPresentation() -> WebPeekExternalPresentation {
        precondition(panel == nil && pane == nil && browser == nil && agentBrowser == nil)
        if let externalPresentation { return externalPresentation }
        let value = WebPeekExternalPresentation(); externalPresentation = value; return value
    }
    private static let logger = Logger(
        subsystem: "com.usetexo.app", category: "WebPeek"
    )

    @Published private(set) var pane: WebPane?
    @Published private(set) var agentBrowser: AgentBrowser?
    private var placingAgentWindow = false

    @Published private(set) var origin = Origin()

    @Published private(set) var browser: FileBrowser?

    private var peekedPath: String?

    ///
    var onPromote: ((String, Origin) -> Void)?

    var onPromoteFile: ((String, Origin) -> Void)?

    var onNewTerminal: ((String) -> Void)?
    var onEditFile: ((String) -> Void)?

    ///
    var onKeyChanged: ((Bool) -> Void)?

    struct Origin: Equatable {
        var folder: String?
        var parent: String?
        ///
        var profile: String?
        var profileName: String?
        var engine: WebEngine = .chromium
        ///
        var owner: String?
    }

    ///
    static let sessionID = "peek"

    ///
    var pasteboard: NSPasteboard = .general

    private var panel: WebPeekPanel?

    private var backdrop: WebPeekBackdrop?

    private var header: WebPeekHeaderView?

    var window: NSWindow? { panel }
    var backdropWindow: NSWindow? { backdrop }
    var headerView: WebPeekHeaderView? { header }
    ///
    var isVisible: Bool { externalPresentation?.page?.shown ?? (!closing && (panel?.isVisible ?? false)) }


    ///
    ///
    ///
    private var area: NSRect?

    ///
    func noteArea(_ rect: NSRect?) {
        area = rect
        guard let panel, panel.isVisible else { return }
        place(panel, backdrop: backdrop)
    }


    private static let defaultSize = NSSize(width: 1000, height: 720)

    ///
    ///
    ///
    private static let sideFraction: CGFloat = 0.10
    private static let sideRange: ClosedRange<CGFloat> = 72 ... 200
    private static let verticalInset: CGFloat = 8
    private static let minSize = NSSize(width: 480, height: 320)


    ///
    ///
    private static let appearDuration = 0.22
    private static let disappearDuration = 0.15

    ///
    ///
    private static var motionDuration: (appear: Double, disappear: Double) {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? (0, 0) : (appearDuration, disappearDuration)
    }

    ///
    private(set) var animationsFinished = 0

    private(set) var alphaWhenShown: CGFloat = -1

    private var closing = false
    private(set) var suspended = false
    private weak var suspendedHost: NSWindow?
    private var closeToken = 0

    /// The session retains this page. Closing/replacing the preview only detaches it.
    func present(agent: AgentBrowser, origin: Origin) {
        guard let page = agent.pane else { return }
        show(origin: origin, address: page.currentURL, floatingAgent: true) {
            if self.pane !== page {
                if self.agentBrowser === agent { self.pane?.hostedView?.removeFromSuperview() }
                else { self.discardPane(interruptAgent: false) }
            }
            self.discardBrowser()
            self.agentBrowser = agent
            self.pane = page
            agent.dismiss = { [weak self, weak agent] in
                guard let self, self.agentBrowser === agent else { return }
                self.close()
            }
            page.onNavigate = { [weak self, weak page] url in
                guard let self, self.pane === page else { return }
                self.header?.setAddress(url)
            }
        }
    }

    func present(url: String, origin: Origin) {
        show(origin: origin, address: WebAddress.split(url).url, title: nil, icon: .web) {
            if self.agentBrowser != nil { self.discardPane() }
            if let existing = self.pane, existing.profile == origin.profile {
                existing.load(url)
            } else {
                self.replacePane(url: url, profile: origin.profile, engine: origin.engine)
            }
            self.discardBrowser()
        }
    }

    ///
    ///
    func present(file path: String, line: Int? = nil, origin: Origin) {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        show(origin: origin, address: Self.displayPath(path), title: (path as NSString).lastPathComponent,
             icon: exists && isDirectory.boolValue ? .folder : .file) {
            self.discardPane()
            //
            //
            if self.peekedPath != path || (line != nil && self.browser?.viewing != path) {
                self.peekedPath = path
                self.browser = FileBrowser(path: path, line: line)
            } else if let line {
                self.browser?.reveal(line: line)
            }
            self.panel?.title = (path as NSString).lastPathComponent
        }
    }

    private func show(origin: Origin, address: String, title: String? = nil,
                      icon: WebPeekHeaderView.Icon = .web, floatingAgent: Bool = false, content: () -> Void) {
        // External presentation requires the finite source-bound adapter. An
        // unscoped legacy UI callback must never create a native helper panel.
        guard externalPresentation == nil else { return }
        if closing { finishClose() }
        // Agent work needs the conversation behind it. Its movable window has
        // no modal backdrop; ordinary link/file previews keep their existing layout.
        if panel != nil, (agentBrowser != nil) != floatingAgent { finishClose() }
        let wasPlacingAgentWindow = placingAgentWindow
        if floatingAgent { placingAgentWindow = true }
        defer { placingAgentWindow = wasPlacingAgentWindow }
        suspended = false
        suspendedHost = nil
        //
        let fresh = !(panel?.isVisible ?? false)
        let panel = panel ?? makePanel(floatingAgent: floatingAgent)
        //
        if fresh { panel.alphaValue = 0 }
        self.panel = panel
        let backdrop = floatingAgent ? nil : (backdrop ?? WebPeekBackdrop())
        if fresh { backdrop?.alphaValue = 0 }
        self.backdrop = backdrop
        let host = Self.host()

        content()
        self.origin = origin

        //
        //
        header?.set(address: address, title: title, icon: icon)

        //
        if let host {
            if let backdrop, backdrop.parent !== host {
                backdrop.parent?.removeChildWindow(backdrop)
                host.addChildWindow(backdrop, ordered: .above)
            }
            if panel.parent !== host {
                panel.parent?.removeChildWindow(panel)
                host.addChildWindow(panel, ordered: .above)
            }
        }
        place(panel, backdrop: backdrop)

        alphaWhenShown = panel.alphaValue
        backdrop?.orderFront(nil)
        if floatingAgent { panel.orderFront(nil) }
        else { panel.makeKeyAndOrderFront(nil) }
        if fresh {
            fade([backdrop, panel].compactMap { $0 }, to: 1, duration: Self.motionDuration.appear)
        }
    }

    private func fade(
        _ windows: [NSWindow], to alpha: CGFloat, duration: Double,
        then done: (@MainActor () -> Void)? = nil
    ) {
        guard duration > 0 else {
            windows.forEach { $0.alphaValue = alpha }
            animationsFinished += 1
            done?()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            windows.forEach { $0.animator().alphaValue = alpha }
        } completionHandler: { [weak self] in
            // AppKit guarantees animation completion on the main thread. Keep
            // completion synchronous, including when no animations were added.
            MainActor.assumeIsolated {
                self?.animationsFinished += 1
                done?()
            }
        }
    }

    ///
    ///
    func setOwnerShown(_ shown: Bool) {
        if let externalPresentation { externalPresentation.shown(shown); return }
        // Switching chat sessions changes presentation, not the session-owned CDP operation.
        guard let panel, !closing else { return }
        if shown {
            guard suspended else { return }
            suspended = false
            let host = suspendedHost ?? Self.host()
            suspendedHost = nil
            for window in [backdrop, panel].compactMap({ $0 }) {
                window.alphaValue = 1
                if let host, window.parent !== host { host.addChildWindow(window, ordered: .above) }
            }
            place(panel, backdrop: backdrop)
            backdrop?.orderFront(nil)
            panel.orderFront(nil)
        } else {
            guard !suspended, panel.isVisible else { return }
            suspended = true
            suspendedHost = panel.parent
            let wasKey = panel.isKeyWindow
            for window in [backdrop, panel].compactMap({ $0 }) {
                window.parent?.removeChildWindow(window)
                window.orderOut(nil)
            }
            if !wasKey { onKeyChanged?(false) }
        }
    }

    ///
    ///
    func close() {
        if let externalPresentation { externalPresentation.close(); return }
        guard let panel, !closing else { return }
        agentBrowser?.interrupt(L10n.tr("Window hidden"))
        closing = true
        closeToken += 1
        let token = closeToken
        let backdrop = self.backdrop

        panel.ignoresMouseEvents = true
        backdrop?.ignoresMouseEvents = true
        panel.delegate = nil
        panel.onCancel = nil
        onKeyChanged?(false)

        fade(
            [backdrop, panel].compactMap { $0 }, to: 0,
            duration: Self.motionDuration.disappear
        ) { [weak self] in
            guard let self, closeToken == token else { return }
            finishClose()
        }
    }

    private func finishClose() {
        // close() already interrupted the old operation. Finishing its animation
        // must not cancel a later request that is reopening the same browser.
        let interruptAgent = !closing
        closeToken += 1
        closing = false
        suspended = false
        suspendedHost = nil
        if let backdrop {
            self.backdrop = nil
            backdrop.parent?.removeChildWindow(backdrop)
            backdrop.orderOut(nil)
        }
        if let panel {
            self.panel = nil
            header = nil
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        discardPane(interruptAgent: interruptAgent)
        discardBrowser()
        origin = Origin()
    }

    ///
    func promote() {
        if agentBrowser != nil {
            panel?.zoom(nil)
            return
        }
        //
        if let browser {
            let path = browser.viewing ?? browser.directory
            let origin = self.origin
            close()
            onPromoteFile?(path, origin)
            return
        }
        guard let pane, let handler = onPromote else { return }
        let url = pane.currentURL
        let origin = self.origin
        close()
        guard url != WebAddress.blank else { return }
        handler(url, origin)
    }

    func newTerminal(in directory: String) {
        let handler = onNewTerminal
        close()
        handler?(directory)
    }

    func editFile(at path: String) {
        let handler = onEditFile
        close()
        handler?(path)
    }

    ///
    func copyURL() {
        if let browser {
            pasteboard.clearContents()
            pasteboard.setString(browser.viewing ?? browser.directory, forType: .string)
            header?.flashCopied()
            return
        }
        guard let pane, pane.currentURL != WebAddress.blank else { return }
        pasteboard.clearContents()
        pasteboard.setString(pane.currentURL, forType: .string)
        header?.flashCopied()
    }


    private func replacePane(url: String, profile: String?, engine: WebEngine) {
        discardPane()
        let pane = WebPane(sessionID: Self.sessionID, url: url, profile: profile, engine: engine)
        pane.onTitle = { [weak self] title in
            self?.panel?.title = title ?? L10n.tr("Floating preview")
            self?.header?.setTitle(title)
        }
        pane.onNavigate = { [weak self] url in self?.header?.setAddress(url) }
        pane.onOpenNewWindow = { [weak pane] url in
            pane?.load(url)
        }
        self.pane = pane
        pane.start()
    }

    static func displayPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    private func discardBrowser() {
        browser = nil
        peekedPath = nil
    }

    private func discardPane(interruptAgent: Bool = true) {
        guard let pane else { return }
        self.pane = nil
        if let agent = agentBrowser {
            if interruptAgent { agent.interrupt(L10n.tr("Window hidden")) }
            agentBrowser = nil
            pane.hostedView?.removeFromSuperview()
        } else if pane.engine == .chromium, let view = pane.chromiumView, !view.hasBrowser {
            view.delegate = nil
            view.closeCEFBrowser { _ in }
        } else { pane.discard() }
    }

    private func makePanel(floatingAgent: Bool) -> WebPeekPanel {
        let panel = WebPeekPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: floatingAgent ? [.titled, .closable, .resizable, .fullSizeContentView] : [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        //
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        if floatingAgent { panel.title = L10n.tr("Agent Browser") }
        panel.contentMinSize = floatingAgent ? NSSize(width: 360, height: 240) : Self.minSize
        panel.backgroundColor = NSColor(AppTheme.canvas)
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.close() }
        panel.onCopyURL = { [weak self] in self?.copyURL() }
        panel.isPageInFullscreen = { [weak self] in
            self?.pane?.chromiumFullscreen == true
        }
        panel.isMovableByWindowBackground = false
        panel.isMovable = floatingAgent
        let header = floatingAgent ? nil : WebPeekHeaderView()
        header?.onClose = { [weak self] in self?.close() }
        header?.onPromote = { [weak self] in self?.promote() }
        header?.onCopy = { [weak self] in self?.copyURL() }
        self.header = header
        let content = NSHostingView(rootView: WebPeekView(peek: self))
        content.sizingOptions = []
        content.safeAreaRegions = []
        panel.contentView = WebPeekCardView(header: header, content: content)
        return panel
    }

    private static func host() -> NSWindow? {
        if let main = NSApp.mainWindow, !(main is NSPanel) { return main }
        if let key = NSApp.keyWindow, !(key is NSPanel) { return key }
        return NSApp.windows.first { $0.isVisible && !($0 is NSPanel) }
    }

    ///
    ///
    private func place(_ panel: WebPeekPanel, backdrop: WebPeekBackdrop?) {
        if let agent = agentBrowser {
            let bounds = area ?? Self.host()?.frame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1100, height: 760)
            let proposed = agent.windowFrame ?? Self.agentFrame(in: bounds)
            // A dragged window can live on another display. Clamp only to that
            // display's visible frame, never snap it back to the session area.
            let screen = NSScreen.screens.max { a, b in
                let left = a.visibleFrame.intersection(proposed)
                let right = b.visibleFrame.intersection(proposed)
                return (left.isNull ? 0 : left.width * left.height) < (right.isNull ? 0 : right.width * right.height)
            }
            let frame = Self.constrainAgentFrame(proposed, to: screen?.visibleFrame ?? bounds)
            let wasPlacing = placingAgentWindow
            placingAgentWindow = true
            panel.setFrame(frame, display: true)
            placingAgentWindow = wasPlacing
            agent.windowFrame = frame
            return
        }
        guard let area = area ?? Self.host()?.frame else {
            panel.setContentSize(Self.defaultSize)
            panel.center()
            backdrop?.orderOut(nil)
            return
        }
        let frame = Self.cardFrame(in: area)
        backdrop?.setFrame(area, display: true)
        panel.setFrame(frame, display: true)
    }

    static func agentFrame(in area: NSRect) -> NSRect {
        let width = min(560, max(360, area.width * 0.45))
        let height = min(420, max(300, area.height * 0.58))
        return NSRect(x: area.maxX - width - 16, y: area.maxY - height - 16, width: width, height: height)
    }

    static func constrainAgentFrame(_ frame: NSRect, to screen: NSRect) -> NSRect {
        let width = min(frame.width, screen.width)
        let height = min(frame.height, screen.height)
        return NSRect(x: min(max(frame.minX, screen.minX), screen.maxX - width),
                      y: min(max(frame.minY, screen.minY), screen.maxY - height),
                      width: width, height: height)
    }

    private func rememberAgentFrame(_ notification: Notification) {
        guard !placingAgentWindow, let panel, (notification.object as? NSWindow) === panel else { return }
        agentBrowser?.windowFrame = panel.frame
    }

    static func cardFrame(in area: NSRect) -> NSRect {
        let side = min(sideRange.upperBound, max(sideRange.lowerBound, area.width * sideFraction))
        let size = NSSize(
            width: max(minSize.width, area.width - side * 2),
            height: max(minSize.height, area.height - verticalInset * 2)
        )
        return NSRect(
            x: (area.midX - size.width / 2).rounded(),
            y: (area.maxY - verticalInset - size.height).rounded(),
            width: size.width,
            height: size.height
        )
    }

    static var headerHeight: CGFloat { AppTheme.topBarHeight }
}

///
///
///
///
///
final class WebPeekBackdrop: NSPanel {
    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.fullScreenAuxiliary]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        contentView = WebPeekBackdropContent()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class WebPeekBackdropContent: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        applyDim()
    }

    static func dimAlpha(dark: Bool) -> CGFloat { dark ? 0.42 : 0.26 }

    private func applyDim() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = NSColor(AppTheme.mediaScrim).withAlphaComponent(Self.dimAlpha(dark: dark)).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDim()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
}


///
struct WebPeekArea: NSViewRepresentable {
    let peek: WebPeek

    final class Area: NSView {
        weak var peek: WebPeek?
        private var tokens: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach(NotificationCenter.default.removeObserver)
            tokens = []
            guard let window else {
                peek?.noteArea(nil)
                return
            }
            report()
            postsFrameChangedNotifications = true
            tokens.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: self, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            })
            tokens.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.report() }
            })
        }

        ///
        ///
        private func report() {
            guard let window, window.isKeyWindow else { return }
            let inWindow = convert(bounds, to: nil)
            peek?.noteArea(window.convertToScreen(inWindow))
        }

    }

    func makeNSView(context _: NSViewRepresentableContext<Self>) -> Area {
        let view = Area()
        view.peek = peek
        return view
    }

    func updateNSView(_ view: Area, context _: NSViewRepresentableContext<Self>) {
        view.peek = peek
    }
}


extension WebPeek: NSWindowDelegate {
    func windowShouldClose(_: NSWindow) -> Bool {
        close()
        return false
    }

    func windowDidBecomeKey(_: Notification) { onKeyChanged?(true) }
    func windowDidResignKey(_: Notification) { onKeyChanged?(false) }
    func windowDidMove(_ notification: Notification) { rememberAgentFrame(notification) }
    func windowDidResize(_ notification: Notification) { rememberAgentFrame(notification) }
}

///
final class WebPeekPanel: NSPanel {
    var onCancel: (() -> Void)?

    var onCopyURL: (() -> Void)?

    ///
    var isPageInFullscreen: (() -> Bool)?

    override var canBecomeKey: Bool { true }

    ///
    ///
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53,
           !event.modifierFlags.contains(.command),
           isPageInFullscreen?() != true {
            onCancel?()
            return
        }
        if event.type == .keyDown, event.keyCode == 37,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            onCopyURL?()
            return
        }
        super.sendEvent(event)
    }
}


///
///
///
struct WebPeekView: View {
    @ObservedObject var peek: WebPeek

    var body: some View {
        ZStack {
            AppTheme.canvas
            if let pane = peek.pane {
                VStack(spacing: 0) {
                    if let browser = peek.agentBrowser {
                        AgentBrowserControls(browser: browser, pane: pane,
                                             onExpand: { peek.promote() }, onCopy: { peek.copyURL() },
                                             onClose: { peek.close() })
                    }
                    WebPaneView(pane: pane, showsToolbar: false)
                        .id(ObjectIdentifier(pane))
                }
            } else if let browser = peek.browser {
                FilesView(browser: browser, onNewTerminal: { directory in
                    peek.newTerminal(in: directory)
                }, onEditFile: { path in
                    peek.editFile(at: path)
                })
                .id(ObjectIdentifier(browser))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        //
        //
        .ignoresSafeArea()
    }
}
