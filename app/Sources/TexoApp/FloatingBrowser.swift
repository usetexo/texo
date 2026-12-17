import AppKit
import TexoCore
import SwiftUI

struct FloatingBrowserContext {
    var profile: String? = nil
    var profileName: String? = nil
    var settings = AppSettings()
    var agentSessionID: String? = nil
}

struct FloatingBrowserReference {
    let agentSessionID: String
    let title: String
    let url: String
    let selection: String

    var draftText: String {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let selection = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        let heading = title.isEmpty ? "参考文档：\(url)" : "参考文档：\(title)\n\(url)"
        guard !selection.isEmpty else { return heading }
        let quote = selection.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "> \($0)" }.joined(separator: "\n")
        return heading + "\n\n" + quote
    }
}

struct FloatingBrowserSave {
    let url: String
    let profile: String?
    let agentSessionID: String?
}

@MainActor
final class FloatingBrowserTab: ObservableObject, Identifiable {
    let id = UUID()
    @Published var profileName: String? { didSet { onChange?() } }
    @Published var pane: WebPane { didSet { onChange?() } }
    @Published var title = "" { didSet { onChange?() } }
    @Published var agentSessionID: String? { didSet { onChange?() } }
    var onChange: (() -> Void)?

    init(pane: WebPane, profileName: String?) {
        self.pane = pane
        self.profileName = profileName
    }
}

/// An app tool, independent of workspace selection and Agent browser ownership.
/// Page instances survive tab switches. Only the selected page's controls enter
/// the focus chain; hiding the window leaves that page mounted as well.
@MainActor
final class FloatingBrowser: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isVisible = false
    @Published private(set) var isKey = false
    @Published private(set) var isExpanded = false
    @Published private(set) var ownerID: UUID?
    @Published private(set) var tabs: [FloatingBrowserTab] = []
    @Published private(set) var selectedTabID: UUID?
    @Published private(set) var focusRequest = 0
    @Published private(set) var addressFocusRequest = 0
    @Published private(set) var profiles: [WebProfile] = []
    private(set) var window: FloatingBrowserPanel?
    private weak var owner: WorkspaceWindowHost?
    private weak var previousResponder: NSResponder?
    private weak var browserResponder: NSResponder?
    private var normalFrame: NSRect?
    private var focusRevision = 0
    private var keyObservers: [NSObjectProtocol] = []
    private var context = FloatingBrowserContext()
    @Published private(set) var isReferencing = false
    var onFocusChanged: ((Bool) -> Void)?
    var onRestoreFocus: (() -> Void)?
    var onCreateProfile: ((String) -> WebProfile?)?
    var onReference: ((FloatingBrowserReference) -> Bool)?
    var onSave: ((FloatingBrowserSave) -> Void)?

    var selectedTab: FloatingBrowserTab? { tabs.first { $0.id == selectedTabID } }
    var pane: WebPane? { selectedTab?.pane }
    var referenceAgentSessionID: String? { selectedTab?.agentSessionID }
    var canSaveCurrentPage: Bool { pane != nil && pane?.currentURL != WebAddress.blank }
    var canReferenceCurrentPage: Bool { referenceAgentSessionID != nil && canSaveCurrentPage }
    func isShown(in owner: WindowState) -> Bool { isVisible && ownerID == owner.id }

    func saveCurrentPage() {
        guard let tab = selectedTab, canSaveCurrentPage, let onSave else { return }
        onSave(FloatingBrowserSave(
            url: tab.pane.currentURL, profile: tab.pane.profile,
            agentSessionID: referenceAgentSessionID))
        hide()
    }

    func referenceCurrentPage() {
        guard !isReferencing, let agentSessionID = referenceAgentSessionID,
              let tab = selectedTab, canReferenceCurrentPage else { return }
        isReferencing = true
        Task {
            let selection = await tab.pane.selectedText()
            guard selectedTabID == tab.id, tab.agentSessionID == agentSessionID else {
                isReferencing = false
                return
            }
            let reference = FloatingBrowserReference(
                agentSessionID: agentSessionID, title: tab.title,
                url: tab.pane.currentURL, selection: selection)
            isReferencing = false
            if onReference?(reference) == true { hide() }
        }
    }

    func toggle(in owner: WindowState, host: WorkspaceWindowHost, context: FloatingBrowserContext) {
        if isShown(in: owner) { hide() } else { show(in: owner, host: host, context: context) }
    }

    /// Opening a workspace page always uses its identity, including the default
    /// identity, rather than inheriting the currently selected browser tab.
    func open(url: String, in owner: WindowState, host: WorkspaceWindowHost,
              context: FloatingBrowserContext, engine: WebEngine? = nil) {
        self.context = context
        updateSettings(context.settings)
        makeTab(url: url, profile: context.profile, profileName: context.profileName, engine: engine)
        show(in: owner, host: host, context: context)
    }

    func showDocuments(in owner: WindowState, host: WorkspaceWindowHost, context: FloatingBrowserContext) {
        guard let agentSessionID = context.agentSessionID else {
            show(in: owner, host: host, context: context)
            return
        }
        self.context = context
        updateSettings(context.settings)
        let existing = selectedTab?.agentSessionID == agentSessionID
            ? selectedTab : tabs.first(where: { $0.agentSessionID == agentSessionID })
        if let tab = existing {
            selectTab(tab.id)
        } else {
            let tab = makeTab(url: context.settings.newTabURL ?? WebAddress.blank,
                profile: context.profile, profileName: context.profileName)
            tab.agentSessionID = agentSessionID
        }
        show(in: owner, host: host, context: context)
    }

    func show(in owner: WindowState, host: WorkspaceWindowHost, context: FloatingBrowserContext) {
        focusRevision += 1
        if ownerID != owner.id || self.owner !== host {
            hide()
            if let window { window.parent?.removeChildWindow(window) }
            self.owner = host
            ownerID = owner.id
        }
        self.context = context
        updateSettings(context.settings)
        if !isKey { previousResponder = host.window?.firstResponder }
        if tabs.isEmpty { newTab() }
        let panel = window ?? makePanel()
        if panel.parent !== host.window {
            panel.parent?.removeChildWindow(panel)
            host.window?.addChildWindow(panel, ordered: .above)
        }
        panel.setFrame(Self.fitting(panel.frame, in: host.window?.screen?.visibleFrame
                                    ?? NSScreen.main?.visibleFrame), display: false)
        isVisible = true
        panel.makeKeyAndOrderFront(nil)
        panel.contentView?.layoutSubtreeIfNeeded()
        if let view = browserResponder as? NSView, view.window === panel,
           !view.isHiddenOrHasHiddenAncestor {
            panel.makeFirstResponder(view)
        } else if pane?.currentURL != WebAddress.blank {
            panel.makeFirstResponder(pane?.hostedView)
        }
        focusRequest += 1
        updateKey(panel.isKeyWindow)
    }

    func hide(restoringFocus: Bool = true) {
        focusRevision += 1
        let shouldRestore = restoringFocus && isKey
        if isKey { browserResponder = window?.firstResponder }
        isVisible = false
        window?.orderOut(nil)
        updateKey(false)
        if shouldRestore, let host = owner?.window, host.isVisible {
            host.makeKeyAndOrderFront(nil)
            if let view = previousResponder as? NSView, view.window === host,
               !view.isHiddenOrHasHiddenAncestor {
                host.makeFirstResponder(view)
            } else {
                onRestoreFocus?()
            }
        }
        previousResponder = nil
    }

    func closeHost(_ owner: WindowState) {
        guard ownerID == owner.id else { return }
        hide(restoringFocus: false)
        if let window { window.parent?.removeChildWindow(window) }
        self.owner = nil
        ownerID = nil
    }

    func updateSettings(_ settings: AppSettings) {
        context.settings = settings
        guard profiles != settings.webProfiles else { return }
        let removed = Set(profiles.map(\.token)).subtracting(settings.webProfiles.map(\.token))
        profiles = settings.webProfiles
        for token in removed { forgetProfile(token) }
        for tab in tabs {
            if let profile = profiles.first(where: { $0.token == tab.pane.profile }) {
                tab.profileName = profile.name
            }
        }
        if let profile = profiles.first(where: { $0.token == context.profile }) {
            context.profileName = profile.name
        }
    }

    /// A page's data store is fixed at creation. Rebuild just this tab, preserving
    /// its URL and all other tabs; choosing the current identity is a no-op.
    func setProfile(_ token: String?, for id: UUID) {
        let token = token.flatMap { $0.isEmpty ? nil : $0 }
        guard token == nil || profiles.contains(where: { $0.token == token }),
              let tab = tabs.first(where: { $0.id == id }), tab.pane.profile != token else { return }
        replacePane(in: tab, url: tab.pane.currentURL, profile: token)
    }

    func forgetProfile(_ token: String) {
        if context.profile == token { context.profile = nil; context.profileName = nil }
        for tab in tabs where tab.pane.profile == token { setProfile(nil, for: tab.id) }
    }

    @discardableResult
    func createProfile(name: String, for id: UUID) -> WebProfile? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, tabs.contains(where: { $0.id == id }),
              let profile = onCreateProfile?(name) else { return nil }
        if !profiles.contains(where: { $0.id == profile.id }) {
            var settings = context.settings
            settings.webProfiles.append(profile)
            updateSettings(settings)
        }
        setProfile(profile.token, for: id)
        return profile
    }

    @discardableResult
    func newTab(url: String? = nil, from source: FloatingBrowserTab? = nil) -> FloatingBrowserTab {
        let source = source ?? selectedTab
        let profile = source == nil ? context.profile : source?.pane.profile
        let profileName = source == nil ? context.profileName : source?.profileName
        let tab = makeTab(url: url ?? context.settings.newTabURL ?? WebAddress.blank,
                       profile: profile, profileName: profileName)
        tab.agentSessionID = source?.agentSessionID
        return tab
    }

    @discardableResult
    private func makeTab(url: String, profile: String?, profileName: String?,
                         engine: WebEngine? = nil) -> FloatingBrowserTab {
        let pane = WebPane(sessionID: "floating-browser-\(UUID().uuidString)",
            url: url, profile: profile,
            engine: engine ?? WebEngine.resolve(url: url, settings: context.settings))
        let tab = FloatingBrowserTab(pane: pane, profileName: profileName)
        configure(tab)
        tabs.append(tab)
        selectTab(tab.id)
        pane.start()
        return tab
    }

    func selectTab(_ id: UUID) {
        guard selectedTabID != id, let tab = tabs.first(where: { $0.id == id }) else { return }
        focusRevision += 1
        let revision = focusRevision
        selectedTabID = id
        addressFocusRequest = 0
        browserResponder = nil
        focusRequest += 1
        window?.title = tab.title.isEmpty ? "Browser" : tab.title
        if isKey, tab.pane.currentURL != WebAddress.blank {
            DispatchQueue.main.async { [weak self, weak tab] in
                guard let self, let tab, self.isKey, self.selectedTabID == tab.id,
                      self.focusRevision == revision else { return }
                self.window?.makeFirstResponder(tab.pane.hostedView)
            }
        }
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        tab.pane.discard()
        if tabs.isEmpty {
            selectedTabID = nil
            browserResponder = nil
            hide()
        } else if selectedTabID == id {
            selectTab(tabs[min(index, tabs.count - 1)].id)
        }
    }

    func focusAddress() {
        guard isVisible else { return }
        focusRevision += 1
        window?.makeKeyAndOrderFront(nil)
        updateKey(window?.isKeyWindow == true)
        addressFocusRequest += 1
    }

    func toggleExpanded() {
        guard let window else { return }
        if let normalFrame {
            window.setFrame(Self.fitting(normalFrame, in: window.screen?.visibleFrame), display: true)
            self.normalFrame = nil
            isExpanded = false
        } else {
            normalFrame = window.frame
            let bounds = owner?.window?.frame ?? window.screen?.visibleFrame ?? window.frame
            window.setFrame(Self.fitting(bounds.insetBy(dx: 16, dy: 16),
                                         in: window.screen?.visibleFrame), display: true)
            isExpanded = true
        }
    }

    func discard() {
        hide()
        let pages = tabs
        tabs = []
        selectedTabID = nil
        for tab in pages { tab.pane.discard() }
        if let window { window.parent?.removeChildWindow(window) }
        window?.delegate = nil
        window?.onShortcut = nil
        window?.contentView = nil
        window?.close()
        window = nil
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        normalFrame = nil
        browserResponder = nil
        isExpanded = false
    }

    private func configure(_ tab: FloatingBrowserTab) {
        tab.onChange = { [weak self] in self?.objectWillChange.send() }
        let pane = tab.pane
        pane.onTitle = { [weak self, weak tab, weak pane] title in
            guard let self, let tab, let pane, tab.pane === pane,
                  self.tabs.contains(where: { $0.id == tab.id }) else { return }
            tab.title = title ?? ""
            if self.selectedTabID == tab.id { self.window?.title = title ?? "Browser" }
        }
        pane.onNavigate = { [weak self, weak tab, weak pane] _ in
            guard let self, let tab, let pane, tab.pane === pane,
                  self.tabs.contains(where: { $0.id == tab.id }) else { return }
            self.objectWillChange.send()
        }
        pane.onOpenNewWindow = { [weak self, weak tab, weak pane] url in
            guard let self, let tab, let pane, tab.pane === pane,
                  self.tabs.contains(where: { $0.id == tab.id }) else { return }
            self.newTab(url: url, from: tab)
        }
        pane.preferredEngine = { [weak self] url in
            self.map { WebEngine.listed(url: url, settings: $0.context.settings) } ?? nil
        }
        pane.onEngineMismatch = { [weak self, weak tab, weak pane] url in
            DispatchQueue.main.async {
                guard let self, let tab, let pane, tab.pane === pane,
                      self.tabs.contains(where: { $0.id == tab.id }) else { return }
                self.replacePane(in: tab, url: url, profile: pane.profile)
            }
        }
        pane.autoPictureInPicture.enabled = false
    }

    private func replacePane(in tab: FloatingBrowserTab, url: String, profile: String?) {
        let old = tab.pane
        let url = url.isEmpty ? WebAddress.blank : url
        let replacement = WebPane(sessionID: old.sessionID, url: url, profile: profile,
            engine: WebEngine.resolve(url: url, settings: context.settings))
        tab.profileName = profile.flatMap { token in profiles.first { $0.token == token }?.name }
            ?? (profile == old.profile ? tab.profileName : nil)
        tab.title = ""
        tab.pane = replacement
        configure(tab)
        old.discard()
        replacement.start()
        guard selectedTabID == tab.id else { return }
        focusRevision += 1
        let revision = focusRevision
        addressFocusRequest = 0
        browserResponder = nil
        focusRequest += 1
        window?.title = "Browser"
        DispatchQueue.main.async { [weak self, weak tab, weak replacement] in
            guard let self, let tab, let replacement, self.isKey,
                  self.selectedTabID == tab.id, self.focusRevision == revision,
                  tab.pane === replacement, let view = replacement.hostedView,
                  view.window === self.window else { return }
            self.window?.makeFirstResponder(view)
        }
    }

    private func updateKey(_ key: Bool) {
        guard isKey != key else { return }
        isKey = key
        onFocusChanged?(key)
    }
    func windowDidBecomeKey(_ notification: Notification) { updateKey(isVisible) }
    func windowDidResignKey(_ notification: Notification) { refreshKeyAfterTransition() }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }

    func closeSelectedTab() {
        guard let id = selectedTabID else { hide(); return }
        closeTab(id)
    }

    private func ownsKeyWindow(_ candidate: NSWindow?) -> Bool {
        guard isVisible, let window, var key = candidate else { return false }
        while key !== window {
            guard let parent = key.sheetParent else { return false }
            key = parent
        }
        return true
    }

    private func refreshKeyAfterTransition() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateKey(NSApp.keyWindow?.isKeyWindow == true && self.ownsKeyWindow(NSApp.keyWindow))
        }
    }

    private static func fitting(_ frame: NSRect, in bounds: NSRect?) -> NSRect {
        guard let bounds else { return frame }
        let width = min(frame.width, bounds.width), height = min(frame.height, bounds.height)
        return NSRect(x: min(max(frame.minX, bounds.minX), bounds.maxX - width),
            y: min(max(frame.minY, bounds.minY), bounds.maxY - height), width: width, height: height)
    }

    private func makePanel() -> FloatingBrowserPanel {
        let bounds = owner?.window?.frame ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1100, height: 760)
        let width = min(960, bounds.width * 0.82), height = min(680, bounds.height * 0.8)
        let panel = FloatingBrowserPanel(contentRect: NSRect(x: bounds.maxX - width - 24,
            y: bounds.minY + 36, width: width, height: height),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        panel.title = "Browser"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(kind)?.isHidden = true
        }
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = false
        panel.contentMinSize = NSSize(width: 600, height: 320)
        panel.backgroundColor = NSColor(AppTheme.canvas)
        panel.delegate = self
        panel.onShortcut = { [weak self] action in
            switch action {
            case .hide: self?.hide()
            case .closeTab: self?.closeSelectedTab()
            case .newTab: self?.newTab()
            case .address: self?.focusAddress()
            }
        }
        panel.contentView = NSHostingView(rootView: FloatingBrowserContent(browser: self)
            )
        window = panel
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            let becameKey = name == NSWindow.didBecomeKeyNotification
            keyObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] notification in
                let changedWindow = notification.object as? NSWindow
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if becameKey {
                        // NSApp.keyWindow can still name the previous window inside this notification.
                        self.updateKey(self.ownsKeyWindow(changedWindow))
                    } else {
                        self.refreshKeyAfterTransition()
                    }
                }
            })
        }
        return panel
    }
}

final class FloatingBrowserPanel: NSPanel {
    enum Shortcut { case hide, closeTab, newTab, address }
    var onShortcut: ((Shortcut) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performClose(_ sender: Any?) { onShortcut?(.hide) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.control, .command, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if FloatingToggleKeys.isBrowser(event) { onShortcut?(.hide); return true }
        if modifiers == .command {
            switch key {
            case "w": onShortcut?(.closeTab); return true
            case "t": onShortcut?(.newTab); return true
            case "l": onShortcut?(.address); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct FloatingBrowserContent: View {
    @ObservedObject var browser: FloatingBrowser
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Space.small) {
                FloatingWindowDragHandle().frame(width: 20, height: 30)
                    .overlay(Image(systemName: "line.3.horizontal").allowsHitTesting(false))
                    .help("Drag Window")
                    .accessibilityIdentifier("floating-browser-drag")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(browser.tabs) { tab in FloatingBrowserTabButton(tab: tab, browser: browser) }
                    }
                }
                Button { browser.newTab() } label: { Image(systemName: "plus").frame(width: 24, height: 28) }
                    .help(L10n.tr("New tab (⌘T)")).accessibilityIdentifier("floating-browser-new-tab")
                Button { browser.saveCurrentPage() } label: {
                    Label(L10n.tr("Save as resource"), systemImage: "bookmark")
                }
                .disabled(!browser.canSaveCurrentPage)
                .help(L10n.tr("Save as a web session in this group. You can find it with the web filter."))
                .accessibilityIdentifier("floating-browser-save-document")
                if browser.referenceAgentSessionID != nil {
                    Button { browser.referenceCurrentPage() } label: {
                        Label(L10n.tr("Add to agent draft"), systemImage: "text.quote")
                    }
                    .disabled(!browser.canReferenceCurrentPage || browser.isReferencing)
                    .help(L10n.tr("Add the page link and selected text to the agent draft"))
                    .accessibilityIdentifier("floating-browser-reference-agent")
                }
                Button { browser.toggleExpanded() } label: {
                    Image(systemName: browser.isExpanded
                        ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: 24, height: 28)
                }.help("Zoom or Restore Window").accessibilityIdentifier("floating-browser-expand")
                Button { browser.hide() } label: { Image(systemName: "chevron.down").frame(width: 24, height: 28) }
                    .help(L10n.tr("Hide the quick browser (⌃⇧`), keeping its tabs open")).accessibilityIdentifier("floating-browser-hide")
            }
            .buttonStyle(.plain).font(.system(size: MacType.secondary)).foregroundStyle(AppTheme.text)
            .padding(.horizontal, DesignTokens.Space.treeIndent).frame(height: 36).background(AppTheme.sidebar)
            ZStack {
                if let tab = browser.selectedTab {
                    FloatingBrowserPage(tab: tab, browser: browser).id(tab.id)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(AppTheme.canvas).ignoresSafeArea()
    }
}

private struct FloatingBrowserPage: View {
    @ObservedObject var tab: FloatingBrowserTab
    @ObservedObject var browser: FloatingBrowser
    @State private var showsNewProfile = false
    @State private var newProfileName = ""
    var body: some View {
        WebPaneView(pane: tab.pane, focusRequest: browser.focusRequest,
            profileName: tab.profileName ?? AppSettings.defaultWebProfileName,
            engineLabel: tab.pane.engine.label,
            isVisible: browser.isVisible, isFocused: browser.isKey,
            addressFocusRequest: browser.addressFocusRequest, profiles: browser.profiles,
            onSelectProfile: { browser.setProfile($0, for: tab.id) },
            onCreateProfile: browser.onCreateProfile == nil ? nil : {
                newProfileName = ""
                showsNewProfile = true
            })
            .id(ObjectIdentifier(tab.pane))
            .alert(L10n.tr("New browser profile"), isPresented: $showsNewProfile) {
                TextField(L10n.tr("Profile name"), text: $newProfileName)
                Button("Cancel", role: .cancel) {}
                Button(L10n.tr("Create and use")) { browser.createProfile(name: newProfileName, for: tab.id) }
                    .disabled(newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text(L10n.tr("Switch profiles and reload this tab. Other tabs keep their profiles."))
            }
    }
}

private struct FloatingBrowserTabButton: View {
    @ObservedObject var tab: FloatingBrowserTab
    @ObservedObject var browser: FloatingBrowser
    var body: some View {
        HStack(spacing: DesignTokens.Space.tight) {
            Button { browser.selectTab(tab.id) } label: {
                HStack(spacing: 4) {
                    Circle().fill(AppTheme.profileColor(tab.pane.paletteIndex)).frame(width: 5, height: 5)
                    Text(L10n.tr(tab.title.isEmpty ? (URL(string: tab.pane.currentURL)?.host ?? "New Tag") : tab.title))
                        .lineLimit(1).frame(minWidth: 48, maxWidth: 150, alignment: .leading)
                }
            }
            .help("\(tab.title.isEmpty ? tab.pane.currentURL : tab.title) · \(tab.profileName ?? AppSettings.defaultWebProfileName)")
            Button { browser.closeTab(tab.id) } label: {
                Image(systemName: "xmark").font(.system(size: MacIcon.small))
            }.help(L10n.tr("Close tab"))
        }.padding(.horizontal, 8).padding(.vertical, DesignTokens.Space.tight)
            .background(browser.selectedTabID == tab.id ? AppTheme.surfaceSelected : .clear,
                        in: RoundedRectangle(cornerRadius: MacRadius.small))
    }
}


struct FloatingBrowserCommands: Commands {
    @ObservedObject var browser: FloatingBrowser
    let model: WorkspaceModel
    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Toggle("Quick Browser", isOn: Binding(
                get: { browser.isShown(in: model.activeWindow) },
                set: { _ in model.toggleFloatingBrowser() }
            )).keyboardShortcut(FloatingToggleKeys.browser)
            Button(L10n.tr("Browser address bar")) { browser.focusAddress() }
                .keyboardShortcut("l").disabled(!browser.isKey)
        }
    }
}
