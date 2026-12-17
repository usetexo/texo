import AppKit
import TexoCore
import GhosttyTerminal
import SwiftUI

@MainActor
final class FloatingTerminalTab: Identifiable {
    let id = UUID()
    let number: Int
    let state: TerminalViewState
    let terminal: FloatingTerminalView
    var exited = false

    init(number: Int, state: TerminalViewState, terminal: FloatingTerminalView) {
        self.number = number; self.state = state; self.terminal = terminal
    }
}

/// App scratch shells. Every tab owns a persistent surface and PTY.
@MainActor
final class FloatingTerminal: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isVisible = false
    @Published private(set) var ownerID: UUID?
    @Published private(set) var isExpanded = false
    @Published private(set) var tabs: [FloatingTerminalTab] = []
    @Published private(set) var selectedTabID: UUID?
    var selectedTab: FloatingTerminalTab? { tabs.first { $0.id == selectedTabID } }
    var state: TerminalViewState? { selectedTab?.state }
    var terminal: FloatingTerminalView? { selectedTab?.terminal }
    fileprivate weak var deck: FloatingTerminalDeckView?
    private var nextNumber = 1
    private(set) var window: FloatingTerminalPanel?
    private weak var owner: WorkspaceWindowHost?
    private weak var previousResponder: NSResponder?
    private var normalFrame: NSRect?
    var onFocusChanged: ((Bool) -> Void)?
    var onRestoreFocus: (() -> Void)?
    var defaultDirectory: (() -> String?)?
    var onPromote: ((String) -> Void)?

    // Include the toolbar: ⌘W must never reach a workspace session while this panel is key.
    var isKey: Bool { isVisible && window?.isKeyWindow == true }

    func isShown(in owner: WindowState) -> Bool { isVisible && ownerID == owner.id }

    func toggle(in owner: WindowState, host: WorkspaceWindowHost) {
        if isShown(in: owner) { hide() } else { show(in: owner, host: host) }
    }

    func show(in owner: WindowState, host: WorkspaceWindowHost) {
        for tab in tabs { tab.state.controller.tick() }
        for tab in tabs where tab.exited { closeTab(tab.id) }
        if ownerID != owner.id || self.owner !== host {
            hide()
            if let window { window.parent?.removeChildWindow(window) }
            self.owner = host
            ownerID = owner.id
        }
        if !isKey { previousResponder = host.window?.firstResponder }
        if tabs.isEmpty { newTab() }
        let panel = window ?? makePanel()
        if panel.parent !== host.window {
            panel.parent?.removeChildWindow(panel)
            host.window?.addChildWindow(panel, ordered: .above)
        }
        if let screen = host.window?.screen ?? NSScreen.main {
            panel.setFrame(Self.fitting(panel.frame, in: screen.visibleFrame), display: false)
        }
        isVisible = true
        updateSurfaces()
        panel.makeKeyAndOrderFront(nil)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.makeFirstResponder(terminal)
        onFocusChanged?(isKey)
        state?.controller.tick()
    }

    func hide(restoringFocus: Bool = true) {
        let shouldRestore = restoringFocus && isKey
        isVisible = false
        updateSurfaces()
        window?.orderOut(nil)
        onFocusChanged?(false)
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

    func discard() {
        hide()
        for tab in tabs { dispose(tab) }
        tabs = []; selectedTabID = nil
        if let window { window.parent?.removeChildWindow(window) }
        window?.delegate = nil
        window?.onShortcut = nil
        window?.contentView = nil
        window?.close()
        window = nil
        normalFrame = nil
        isExpanded = false
    }

    func closeHost(_ owner: WindowState) {
        guard ownerID == owner.id else { return }
        hide(restoringFocus: false)
        if let window { window.parent?.removeChildWindow(window) }
        self.owner = nil
        ownerID = nil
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
        window.makeFirstResponder(terminal)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) { onFocusChanged?(isKey) }
    func windowDidResignKey(_ notification: Notification) { onFocusChanged?(false) }
    func closeSelectedTab() {
        guard let id = selectedTabID else { hide(); return }
        closeTab(id)
    }

    var currentDirectory: String? { state?.workingDirectory }

    private static func fitting(_ frame: NSRect, in bounds: NSRect?) -> NSRect {
        guard let bounds else { return frame }
        let size = NSSize(width: min(frame.width, bounds.width), height: min(frame.height, bounds.height))
        return NSRect(x: min(max(frame.minX, bounds.minX), bounds.maxX - size.width),
                      y: min(max(frame.minY, bounds.minY), bounds.maxY - size.height),
                      width: size.width, height: size.height)
    }

    private func makePanel() -> FloatingTerminalPanel {
        let bounds = owner?.window?.frame ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1100, height: 760)
        let size = NSSize(width: min(800, bounds.width * 0.75), height: min(480, bounds.height * 0.65))
        let panel = FloatingTerminalPanel(
            contentRect: NSRect(x: bounds.maxX - size.width - 24, y: bounds.minY + 36,
                                width: size.width, height: size.height),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.title = "Terminal"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.isMovable = true
        panel.isMovableByWindowBackground = false
        panel.contentMinSize = NSSize(width: 400, height: 240)
        panel.backgroundColor = NSColor(AppTheme.canvas)
        panel.delegate = self
        panel.onShortcut = { [weak self] in self?.handle($0) }
        panel.contentView = NSHostingView(rootView: FloatingTerminalContent(tool: self)
            )
        window = panel
        return panel
    }

    @discardableResult
    func newTab() -> FloatingTerminalTab {
        let directory = defaultDirectory?() ?? state?.workingDirectory ?? NSHomeDirectory()
        let state = TerminalViewState(
            theme: TerminalPane.theme,
            terminalConfiguration: TerminalPane.appearance
                .appending(.custom(key: "wait-after-command", value: "false"))
        )
        state.adopt(colorScheme: .dark)
        state.configuration = TerminalSurfaceOptions(
            backend: .exec, workingDirectory: directory,
            envVars: ["TEXO_SESSION": "", "TERM": "xterm-256color"]
        )
        let terminal = FloatingTerminalView(frame: .zero)
        terminal.delegate = state
        terminal.controller = state.controller
        terminal.configuration = state.configuration
        terminal.onShortcut = { [weak self] in self?.handle($0) }
        let tab = FloatingTerminalTab(number: nextNumber, state: state, terminal: terminal)
        nextNumber += 1
        state.onClose = { [weak self, weak tab] processAlive in
            guard let self, let tab, self.tabs.contains(where: { $0 === tab }) else { return }
            if !processAlive { tab.exited = true }
            // Never free a surface inside a Ghostty callback.
            DispatchQueue.main.async { [weak self, weak tab] in
                guard let self, let tab, self.tabs.contains(where: { $0 === tab }) else { return }
                if processAlive { self.hide() } else { self.closeTab(tab.id) }
            }
        }
        tabs.append(tab)
        selectTab(tab.id)
        return tab
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        selectedTabID = id
        updateSurfaces()
        if isVisible {
            window?.contentView?.layoutSubtreeIfNeeded()
            window?.makeFirstResponder(terminal)
        }
    }

    func selectRelativeTab(_ offset: Int) {
        guard !tabs.isEmpty, let index = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectTab(tabs[(index + offset + tabs.count) % tabs.count].id)
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[index]
        let selected = selectedTabID == id
        tabs.remove(at: index)
        dispose(tab)
        if tabs.isEmpty {
            selectedTabID = nil
            hide()
        } else if selected {
            selectTab(tabs[min(index, tabs.count - 1)].id)
        } else {
            updateSurfaces()
        }
    }

    private func dispose(_ tab: FloatingTerminalTab) {
        tab.state.onClose = nil
        tab.terminal.onShortcut = nil
        tab.terminal.setSurfaceVisible(false)
        // Detaching alone preserves the PTY; clearing its controller actually frees it.
        tab.terminal.controller = nil
        tab.terminal.delegate = nil
        tab.terminal.removeFromSuperview()
    }

    fileprivate func updateSurfaces() {
        deck?.update(tabs: tabs, selected: selectedTabID, visible: isVisible)
    }

    fileprivate func handle(_ shortcut: FloatingTerminalShortcut) {
        switch shortcut {
        case .hide: hide()
        case .closeTab: closeSelectedTab()
        case .newTab: newTab()
        case .nextTab: selectRelativeTab(1)
        case .previousTab: selectRelativeTab(-1)
        }
    }
}

fileprivate enum FloatingTerminalShortcut {
    case hide, closeTab, newTab, nextTab, previousTab
    static func matching(_ event: NSEvent) -> Self? {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection([.control, .command, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if FloatingToggleKeys.isTerminal(event) { return .hide }
        if modifiers == .command {
            if key == "w" { return .closeTab }
            if key == "t" { return .newTab }
        }
        if modifiers == [.command, .shift] {
            if key == "[" || key == "{" { return .previousTab }
            if key == "]" || key == "}" { return .nextTab }
        }
        return nil
    }
}

final class FloatingTerminalPanel: NSPanel {
    fileprivate var onShortcut: ((FloatingTerminalShortcut) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performClose(_ sender: Any?) { onShortcut?(.hide) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let shortcut = FloatingTerminalShortcut.matching(event) { onShortcut?(shortcut); return true }
        return super.performKeyEquivalent(with: event)
    }
}

final class FloatingTerminalView: TerminalView {
    fileprivate var onShortcut: ((FloatingTerminalShortcut) -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let shortcut = FloatingTerminalShortcut.matching(event) { onShortcut?(shortcut); return true }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if let shortcut = FloatingTerminalShortcut.matching(event) { onShortcut?(shortcut) }
        else { super.keyDown(with: event) }
    }
}

/// Keep every surface attached; switching changes visibility, never the shell lifetime.
fileprivate final class FloatingTerminalDeckView: NSView {
    func update(tabs: [FloatingTerminalTab], selected: UUID?, visible: Bool) {
        let retained = Set(tabs.map { ObjectIdentifier($0.terminal) })
        for view in subviews where !retained.contains(ObjectIdentifier(view)) { view.removeFromSuperview() }
        for tab in tabs {
            let view = tab.terminal
            if view.superview !== self {
                view.frame = bounds
                view.autoresizingMask = [.width, .height]
                addSubview(view)
            }
            let shown = visible && tab.id == selected
            view.isHidden = !shown
            view.setSurfaceVisible(shown)
        }
    }
}

private struct FloatingTerminalSurface: NSViewRepresentable {
    @ObservedObject var tool: FloatingTerminal
    func makeNSView(context _: NSViewRepresentableContext<Self>) -> FloatingTerminalDeckView {
        let deck = FloatingTerminalDeckView()
        tool.deck = deck
        return deck
    }
    func updateNSView(_ view: FloatingTerminalDeckView, context _: NSViewRepresentableContext<Self>) {
        view.update(tabs: tool.tabs, selected: tool.selectedTabID, visible: tool.isVisible)
    }
}

private struct FloatingTerminalTabLabel: View {
    let tab: FloatingTerminalTab
    @ObservedObject var state: TerminalViewState
    let selected: Bool
    let select: () -> Void
    let close: () -> Void
    var body: some View {
        HStack(spacing: DesignTokens.Space.tight) {
            Button(action: select) {
                Text(state.title.isEmpty ? L10n.tr("Terminal %lld", tab.number) : state.title)
                    .lineLimit(1).frame(maxWidth: 130).padding(.leading, 8).padding(.vertical, DesignTokens.Space.tight)
                    .contentShape(Rectangle())
            }.help(state.workingDirectory ?? L10n.tr("Terminal %lld", tab.number))
                .accessibilityIdentifier("floating-terminal-tab-\(tab.number)")
            Button(action: close) { Image(systemName: "xmark").font(.system(size: MacIcon.small)).frame(width: 20, height: 24) }
                .help(L10n.tr("Close this terminal tab and end its process"))
                .accessibilityIdentifier("floating-terminal-tab-close-\(tab.number)")
        }
        .foregroundStyle(selected ? AppTheme.text : AppTheme.mutedText)
        .background(selected ? AppTheme.surfaceSelected : .clear, in: RoundedRectangle(cornerRadius: MacRadius.small))
    }
}

private struct FloatingTerminalContent: View {
    @ObservedObject var tool: FloatingTerminal
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Space.small) {
                FloatingWindowDragHandle()
                    .frame(width: 20, height: 28)
                    .overlay { Image(systemName: "line.3.horizontal").allowsHitTesting(false) }
                    .help("Drag Window").accessibilityIdentifier("floating-terminal-drag")
                ScrollView(.horizontal, showsIndicators: false) {
                    ScrollViewReader { proxy in
                        HStack(spacing: 4) {
                            ForEach(tool.tabs) { tab in
                                FloatingTerminalTabLabel(tab: tab, state: tab.state, selected: tab.id == tool.selectedTabID,
                                    select: { tool.selectTab(tab.id) }, close: { tool.closeTab(tab.id) })
                                    .id(tab.id)
                            }
                        }
                        .onChange(of: tool.selectedTabID) { _, id in if let id { proxy.scrollTo(id) } }
                    }
                }
                Button { tool.newTab() } label: { Image(systemName: "plus").frame(width: 24, height: 28) }
                    .help(L10n.tr("New terminal tab (⌘T)")).accessibilityIdentifier("floating-terminal-new-tab")
                if tool.onPromote != nil {
                    Button { tool.onPromote?(tool.currentDirectory ?? NSHomeDirectory()) } label: {
                        Label(L10n.tr("Convert to session"), systemImage: "sidebar.left")
                    }
                    .disabled(tool.selectedTab == nil)
                    .help(L10n.tr("Create a terminal session in the sidebar using the same directory. The floating tab keeps its shell."))
                    .accessibilityIdentifier("floating-terminal-promote")
                }
                Button { tool.toggleExpanded() } label: {
                    Image(systemName: tool.isExpanded
                          ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: 24, height: 28)
                }.help("Zoom or Restore Window").accessibilityIdentifier("floating-terminal-expand")
                Button { tool.hide() } label: { Image(systemName: "chevron.down").frame(width: 24, height: 28) }
                    .help(L10n.tr("Hide the quick terminal (⌃`), keeping its tabs open")).accessibilityIdentifier("floating-terminal-close")
            }
            .buttonStyle(.plain).font(.system(size: MacType.secondary)).foregroundStyle(AppTheme.text)
            .padding(.horizontal, DesignTokens.Space.treeIndent).frame(height: 36).background(AppTheme.sidebar)
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
            FloatingTerminalSurface(tool: tool).frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(AppTheme.canvas).ignoresSafeArea()
    }
}


struct FloatingTerminalCommands: Commands {
    @ObservedObject var tool: FloatingTerminal
    let model: WorkspaceModel

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Toggle("Quick Terminal", isOn: Binding(
                get: { tool.isShown(in: model.activeWindow) },
                set: { _ in model.toggleFloatingTerminal() }
            ))
            .keyboardShortcut(FloatingToggleKeys.terminal)
        }
    }
}
