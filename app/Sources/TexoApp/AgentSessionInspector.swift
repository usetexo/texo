import AppKit
import Combine
import SwiftUI
import TexoCore

extension Session {
    var supportsInspector: Bool {
        switch kind {
        case .agentStream: return true
        case .terminal: return isAgentSession
        case .web, .file, .page: return false
        }
    }
}

enum AgentInspectorDisplayMode: Equatable {
    case hidden
    case docked
    case floating
}

struct AgentInspectorFloatingTarget: Equatable {
    var windowID: UUID?
    var column: WorkspaceModel.PaneColumn
    var sessionID: String
}

///
@MainActor
final class AgentInspectorPreference: ObservableObject {
    static let shared = AgentInspectorPreference()
    private static let key = "agentInspectorVisible"
    private static let widthKey = "agentInspectorWidth"

    @Published var visible: Bool {
        didSet { UserDefaults.standard.set(visible, forKey: Self.key) }
    }

    @Published var floatingTarget: AgentInspectorFloatingTarget? = nil

    @Published var width: CGFloat {
        didSet {
            let clamped = Self.clamped(width)
            guard clamped == width else { width = clamped; return }
            UserDefaults.standard.set(clamped, forKey: Self.widthKey)
        }
    }

    private init() {
        visible = UserDefaults.standard.object(forKey: Self.key) as? Bool ?? true
        let stored = UserDefaults.standard.object(forKey: Self.widthKey) as? Double
        width = Self.clamped(stored.map { CGFloat($0) } ?? AgentSessionInspectorView.defaultWidth)
    }

    static func clamped(_ value: CGFloat) -> CGFloat {
        min(max(value, AgentSessionInspectorView.minimumWidth), AgentSessionInspectorView.maximumWidth)
    }

    func canDock(inPaneWidth width: CGFloat) -> Bool {
        width >= AgentSessionInspectorView.minimumPaneWidth
    }

    func shows(inPaneWidth width: CGFloat) -> Bool {
        visible && canDock(inPaneWidth: width)
    }

    func displayMode(inPaneWidth width: CGFloat, target: AgentInspectorFloatingTarget?) -> AgentInspectorDisplayMode {
        if canDock(inPaneWidth: width) {
            return visible ? .docked : .hidden
        }
        if let target, floatingTarget == target {
            return .floating
        }
        return .hidden
    }

    func isActive(inPaneWidth width: CGFloat, target: AgentInspectorFloatingTarget?) -> Bool {
        displayMode(inPaneWidth: width, target: target) != .hidden
    }

    func toggle(inPaneWidth width: CGFloat, target: AgentInspectorFloatingTarget) {
        if canDock(inPaneWidth: width) {
            floatingTarget = nil
            visible.toggle()
        } else {
            floatingTarget = (floatingTarget == target) ? nil : target
        }
    }

    func dismissFloating(for target: AgentInspectorFloatingTarget? = nil) {
        guard floatingTarget != nil else { return }
        if target == nil || floatingTarget == target {
            floatingTarget = nil
        }
    }

    func width(forPaneWidth paneWidth: CGFloat) -> CGFloat {
        let room = paneWidth - AgentSessionInspectorView.minimumConversationWidth
        return min(Self.clamped(width), max(AgentSessionInspectorView.minimumWidth, room)).rounded()
    }

    func floatingWidth(forPaneWidth paneWidth: CGFloat) -> CGFloat {
        let inset = AgentSessionInspectorView.floatingInset
        let maxRoom = max(160, paneWidth - inset * 2 - 8)
        return min(Self.clamped(width), maxRoom).rounded()
    }
}

struct AgentInspectorContent: Equatable {
    struct PromptImage: Equatable {
        let id: String
        let name: String
        let ready: Bool
    }

    var card: SessionCardInfo?
    var model: String?
    var context: String?
    var firstPrompt: String?
    var firstPromptPartial = false
    var firstPromptImages: [PromptImage] = []
    var firstPromptUnavailable: String? = nil

    var state: String {
        guard let card else { return "" }
        let directory = card.facts.first { $0.0 == "Directory" }?.1
        let parts = card.state.components(separatedBy: " · ").filter { !$0.isEmpty && $0 != directory }
        return parts.isEmpty ? "Idle" : parts.joined(separator: " · ")
    }

    @MainActor
    var stateTone: NSColor {
        switch card?.status {
        case .running: SidebarInk.stateBusy
        case .waiting: SidebarInk.stateWaiting
        case .passed: SidebarInk.statePassed
        case .blocked: SidebarInk.stateFailed
        case .paused, nil: SidebarInk.stateIdle
        }
    }

    var facts: [(String, String)] {
        var facts = (card?.facts ?? []).filter { $0.0 != "Model" }
        if let model, !model.isEmpty {
            let at = facts.firstIndex { $0.0 == "Machine" }.map { $0 + 1 } ?? 0
            facts.insert(("Model", model), at: at)
        }
        if let context, !context.isEmpty {
            let at = facts.firstIndex { $0.0 == "Directory" }.map { $0 + 1 } ?? facts.count
            facts.insert(("Context", context), at: at)
        }
        return facts
    }

    static func == (a: Self, b: Self) -> Bool {
        a.card == b.card && a.model == b.model && a.context == b.context && a.firstPrompt == b.firstPrompt
            && a.firstPromptPartial == b.firstPromptPartial && a.firstPromptImages == b.firstPromptImages
            && a.firstPromptUnavailable == b.firstPromptUnavailable
    }

    static let promptLimit = 1200

    static func excerpt(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > promptLimit else { return trimmed }
        return String(trimmed.prefix(promptLimit)) + "…"
    }

    private static let shellExecutables: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "ksh"]
    private static let texoTUISubcommands: Set<String> = ["minimax-tui", "kimi-tui", "grok-tui", "deepseek-tui"]
    private static let promptValueFlags: Set<String> = [
        "--model", "-m", "--resume", "-r", "--session-id", "--permission-mode", "--add-dir",
        "--cwd", "-C", "--sandbox", "-s", "--ask-for-approval", "-a", "--profile", "-p",
        "--config", "-c", "--output-format", "--input-format", "--append-system-prompt",
        "--system-prompt", "--allowedTools", "--disallowedTools", "--mcp-config", "--settings",
        "--effort", "--fallback-model", "--max-turns", "--agents", "--image", "-i", "--cd",
    ]
    private static let promptSubcommands: Set<String> = [
        "resume", "exec", "login", "logout", "mcp", "help", "config", "doctor", "update",
        "upgrade", "install", "uninstall", "fork", "review", "cloud", "apply", "completion",
        "features", "sandbox", "debug", "setup-token", "migrate-installer", "plugin", "plugins",
    ]

    static func terminalLaunchModel(for session: Session) -> String? {
        guard case let .terminal(command, _, _, _) = session.kind, let first = command.first else { return nil }
        let exe = (first as NSString).lastPathComponent
        guard !exe.isEmpty, !shellExecutables.contains(exe) else { return nil }
        let args = Array(command.dropFirst())
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--" { break }
            if arg == "--model" {
                if i + 1 < args.count, !args[i + 1].isEmpty { return args[i + 1] }
                return nil
            }
            if arg.hasPrefix("--model=") {
                let value = String(arg.dropFirst("--model=".count))
                return value.isEmpty ? nil : value
            }
            i += 1
        }
        return nil
    }

    static func terminalLaunchPrompt(for session: Session) -> String? {
        guard case let .terminal(command, _, _, _) = session.kind, let first = command.first else { return nil }
        let exe = (first as NSString).lastPathComponent
        guard !exe.isEmpty, !shellExecutables.contains(exe) else { return nil }
        let args = Array(command.dropFirst())

        func joined(_ slice: ArraySlice<String>) -> String? {
            let text = slice.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        func explicitFlagPrompt(in items: ArraySlice<String>) -> String? {
            var idx = items.startIndex
            while idx < items.endIndex {
                let arg = items[idx]
                if arg == "--" { break }
                if arg == "--prompt" || arg == "--prompt-interactive" {
                    let next = items.index(after: idx)
                    if next < items.endIndex {
                        let text = items[next].trimmingCharacters(in: .whitespacesAndNewlines)
                        return text.isEmpty ? nil : text
                    }
                    return nil
                }
                for prefix in ["--prompt=", "--prompt-interactive="] where arg.hasPrefix(prefix) {
                    let text = String(arg.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : text
                }
                idx = items.index(after: idx)
            }
            return nil
        }

        if exe == "texo" {
            guard let sub = args.first, texoTUISubcommands.contains(sub) else { return nil }
            let tail = args.dropFirst()
            if let dashDash = tail.firstIndex(of: "--") {
                return joined(tail[tail.index(after: dashDash)...])
            }
            return explicitFlagPrompt(in: tail)
        }

        if let explicit = explicitFlagPrompt(in: args[...]) {
            return explicit
        }

        guard exe == "claude" || exe == "codex" else { return nil }
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--" {
                return joined(args[(i + 1)...])
            }
            if arg.hasPrefix("-") {
                if !arg.contains("="), promptValueFlags.contains(arg) {
                    i += 1
                }
                i += 1
                continue
            }
            if promptSubcommands.contains(arg) { return nil }
            return joined(args[i...])
        }
        return nil
    }
}

@MainActor
final class AgentInspectorResizeHandle: NSView {
    var onDragStart: ((CGFloat) -> Void)?
    var onDrag: ((CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDoubleClick?(); return }
        onDragStart?(event.locationInWindow.x)
    }

    override func mouseDragged(with event: NSEvent) { onDrag?(event.locationInWindow.x) }

    override func mouseUp(with event: NSEvent) { onDragEnd?() }
}

@MainActor
final class AgentSessionInspectorView: NSView {
    static let defaultWidth: CGFloat = 280
    static let minimumWidth: CGFloat = 220
    static let maximumWidth: CGFloat = 480
    static let minimumPaneWidth: CGFloat = 640
    static let minimumConversationWidth: CGFloat = 360
    static let floatingInset: CGFloat = 8
    static let floatingCornerRadius: CGFloat = CGFloat(DesignTokens.Radius.large)
    static let resizeHitWidth: CGFloat = 6
    static let promptImageLimit = 4
    static let promptImageMaxSize = NSSize(width: 180, height: 140)

    static func floatingFrame(inPaneBounds bounds: NSRect, width cardWidth: CGFloat) -> NSRect {
        let inset = floatingInset
        let w = min(cardWidth, max(0, bounds.width - inset * 2)).rounded()
        let x = max(inset, bounds.width - inset - w).rounded()
        let h = max(0, bounds.height - inset * 2)
        return NSRect(x: x, y: inset, width: w, height: h)
    }

    private let cardContainer = NativeSurfaceView(frame: .zero)
    private var floatingGlass: MacGlassPlate?
    private let page = ToolPageView(insets: NSEdgeInsets(top: 12, left: 16, bottom: 16, right: 14), spacing: 12)
    private let rule = NativeSurfaceView(frame: .zero)
    private let resizeHandle = AgentInspectorResizeHandle(frame: .zero)
    private(set) var content: AgentInspectorContent?
    var plain = false {
        didSet {
            guard plain != oldValue else { return }
            applyChrome()
            if let content { page.setContent(sections(for: content)) }
        }
    }
    var floating = false {
        didSet {
            guard floating != oldValue else { return }
            applyChrome()
            needsLayout = true
            if let content { page.setContent(sections(for: content)) }
            syncDismissMonitors()
        }
    }
    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    private var windowCloseObserver: NSObjectProtocol?
    private weak var observedWindow: NSWindow?

    var imageProvider: (String) -> NSImage? = { _ in nil }
    var onOpenImage: (String, String, NSImage) -> Void = { _, _, _ in }
    var onRequestImage: (String, String) -> Void = { _, _ in }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        rule.fillColor = NSColor(AppTheme.shellEdge)
        resizeHandle.onDragStart = { [weak self] x in self?.beginResize(atWindowX: x) }
        resizeHandle.onDrag = { [weak self] x in self?.updateResize(toWindowX: x) }
        resizeHandle.onDragEnd = { [weak self] in self?.endResize() }
        resizeHandle.onDoubleClick = { AgentInspectorPreference.shared.width = Self.defaultWidth }
        resizeHandle.setAccessibilityIdentifier("agent-inspector-resize")
        addSubview(cardContainer)
        cardContainer.addSubview(page)
        cardContainer.addSubview(rule)
        cardContainer.addSubview(resizeHandle)
        applyChrome()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(L10n.tr("Session Info"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override var isHidden: Bool {
        didSet {
            if isHidden != oldValue { syncDismissMonitors() }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncDismissMonitors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyChrome()
    }

    override func layout() {
        super.layout()
        cardContainer.frame = bounds
        floatingGlass?.frame = cardContainer.bounds
        resizeHandle.frame = NSRect(x: 0, y: 0, width: Self.resizeHitWidth, height: bounds.height)
        if floating {
            rule.frame = .zero
            page.frame = cardContainer.bounds
            layer?.shadowPath = bounds.width > 0 && bounds.height > 0
                ? CGPath(roundedRect: bounds, cornerWidth: Self.floatingCornerRadius, cornerHeight: Self.floatingCornerRadius, transform: nil)
                : nil
        } else {
            rule.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height)
            page.frame = NSRect(x: 1, y: 0, width: max(0, bounds.width - 1), height: bounds.height)
            layer?.shadowPath = nil
        }
    }


    private var resizeStart: (windowX: CGFloat, width: CGFloat)?

    func beginResize(atWindowX x: CGFloat) {
        let initial = bounds.width > 1 ? AgentInspectorPreference.clamped(bounds.width) : AgentInspectorPreference.shared.width
        resizeStart = (x, initial)
    }

    func updateResize(toWindowX x: CGFloat) {
        guard let start = resizeStart else { return }
        var target = start.width + (start.windowX - x)
        if floating, let parentWidth = superview?.bounds.width, parentWidth > 1 {
            let maxFloating = max(Self.minimumWidth, parentWidth - Self.floatingInset * 2 - 8)
            target = min(target, maxFloating)
        }
        AgentInspectorPreference.shared.width = target
    }

    func endResize() { resizeStart = nil }


    func shouldDismissFloatingClick(inWindowPoint point: NSPoint, hitView: NSView?) -> Bool {
        let local = convert(point, from: nil)
        if bounds.contains(local) { return false }
        var cursor = hitView
        while let view = cursor {
            if view.accessibilityIdentifier() == "agent-inspector-toggle" { return false }
            cursor = view.superview
        }
        return true
    }

    func handleLocalMouseDown(_ event: NSEvent) -> NSEvent? {
        guard floating, !isHidden, let win = window, win.attachedSheet == nil else { return event }
        if event.window !== win {
            if event.window?.level == win.level {
                AgentInspectorPreference.shared.dismissFloating()
            }
            return event
        }
        let hit = win.contentView?.hitTest(event.locationInWindow)
        if shouldDismissFloatingClick(inWindowPoint: event.locationInWindow, hitView: hit) {
            AgentInspectorPreference.shared.dismissFloating()
        }
        return event
    }

    func handleLocalKeyDown(_ event: NSEvent) -> NSEvent? {
        guard floating, !isHidden, let win = window, win.attachedSheet == nil, event.window === win else { return event }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 && mods.isEmpty {
            AgentInspectorPreference.shared.dismissFloating()
            return nil
        }
        return event
    }

    private func syncDismissMonitors() {
        guard floating, !isHidden, let win = window else {
            removeDismissMonitors()
            return
        }
        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let self else { return event }
                return self.handleLocalMouseDown(event)
            }
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handleLocalKeyDown(event)
            }
        }
        if observedWindow !== win {
            if let windowCloseObserver {
                NotificationCenter.default.removeObserver(windowCloseObserver)
                self.windowCloseObserver = nil
            }
            observedWindow = win
            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.floating else { return }
                    AgentInspectorPreference.shared.dismissFloating()
                }
            }
        }
    }

    private func removeDismissMonitors() {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
            self.windowCloseObserver = nil
        }
        observedWindow = nil
    }

    private func applyChrome() {
        if floating {
            rule.isHidden = true
            cardContainer.cornerRadius = Self.floatingCornerRadius
            cardContainer.layer?.cornerCurve = .continuous
            cardContainer.layer?.masksToBounds = true
            if MacShell.glass {
                let glass = floatingGlass ?? {
                    let plate = MacGlassPlate(cornerRadius: Self.floatingCornerRadius)
                    cardContainer.addSubview(plate, positioned: .below, relativeTo: page)
                    floatingGlass = plate
                    return plate
                }()
                glass.cornerRadius = Self.floatingCornerRadius
                glass.frame = cardContainer.bounds
                cardContainer.fillColor = .clear
                cardContainer.borderColor = MacGlass.lightOnly(NSColor(AppTheme.floatingCardEdge))
                cardContainer.borderWidth = 1
            } else {
                floatingGlass?.removeFromSuperview()
                floatingGlass = nil
                cardContainer.fillColor = NSColor(AppTheme.floatingCard)
                cardContainer.borderColor = NSColor(AppTheme.floatingCardEdge)
                cardContainer.borderWidth = 1
            }
            page.background = .clear
            layer?.masksToBounds = false
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = isDark ? 0.44 : 0.14
            layer?.shadowRadius = isDark ? 18 : 14
            layer?.shadowOffset = CGSize(width: 0, height: 4)
        } else {
            floatingGlass?.removeFromSuperview()
            floatingGlass = nil
            cardContainer.cornerRadius = 0
            cardContainer.borderWidth = 0
            cardContainer.borderColor = .clear
            cardContainer.fillColor = .clear
            cardContainer.layer?.masksToBounds = false
            layer?.shadowOpacity = 0
            layer?.shadowPath = nil
            rule.isHidden = MacShell.glass && !plain
            page.background = plain || MacShell.glass ? .clear : SidebarInk.sidebar
        }
    }

    func apply(_ next: AgentInspectorContent) {
        applyChrome()
        guard next != content else { return }
        content = next
        page.setContent(sections(for: next))
    }

    private func sections(for next: AgentInspectorContent) -> [NSView] {
        Self.sections(for: next, image: imageProvider, openImage: onOpenImage, requestImage: onRequestImage,
                      cardFill: (plain || floating) ? NSColor(AgentPaneStyle.current.messageSurface) : NativePanePalette.surface)
    }

    static func sections(for content: AgentInspectorContent,
                         image: (String) -> NSImage? = { _ in nil },
                         openImage: @escaping (String, String, NSImage) -> Void = { _, _, _ in },
                         requestImage: (String, String) -> Void = { _, _ in },
                         cardFill: NSColor = NativePanePalette.surface) -> [NSView] {
        var views: [NSView] = []
        if let card = content.card {
            var head: [NSView] = [titleRow(card.title)]
            if !content.state.isEmpty { head.append(stateRow(content)) }
            views.append(ToolKit.vstack(head, spacing: DesignTokens.Space.small))
        }
        let facts = content.facts
        if !facts.isEmpty { views.append(factsGrid(facts)) }
        views.append(ToolKit.divider())
        views.append(promptSection(content, image: image, openImage: openImage, requestImage: requestImage, cardFill: cardFill))
        return views
    }

    private static func titleRow(_ text: String) -> NSView {
        let title = ToolKit.label(text, size: MacType.body, weight: .semibold, wraps: true)
        title.maximumNumberOfLines = 3
        title.setAccessibilityIdentifier("agent-inspector-title")
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            title.topAnchor.constraint(equalTo: row.topAnchor),
            title.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            title.trailingAnchor.constraint(equalTo: row.trailingAnchor),
        ])
        return row
    }

    private static func stateRow(_ content: AgentInspectorContent) -> NSView {
        let dotSize: CGFloat = 6
        let dot = NativeSurfaceView(frame: .zero)
        dot.fillColor = content.stateTone
        dot.cornerRadius = dotSize / 2
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: dotSize).isActive = true
        dot.heightAnchor.constraint(equalToConstant: dotSize).isActive = true
        dot.setAccessibilityIdentifier("agent-inspector-state-dot")
        let label = ToolKit.label(content.state, size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true)
        label.maximumNumberOfLines = 4
        label.setAccessibilityIdentifier("agent-inspector-state")
        return ToolKit.hstack([dot, label], spacing: DesignTokens.Space.small)
    }

    private static func factsGrid(_ facts: [(String, String)]) -> NSView {
        let rows = facts.map { fact -> [NSView] in
            let name = ToolKit.label(fact.0, size: MacType.secondary, color: SidebarInk.faint)
            name.setContentHuggingPriority(.required, for: .horizontal)
            let value = ToolKit.label(fact.1, size: MacType.secondary, wraps: true)
            value.maximumNumberOfLines = 3
            value.lineBreakMode = fact.0 == "Directory" ? .byTruncatingMiddle : .byTruncatingTail
            value.isSelectable = true
            if fact.1.count > 36 { value.toolTip = fact.1 }
            return [name, value]
        }
        let grid = NSGridView(views: rows)
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.columnSpacing = 12
        grid.rowSpacing = 5
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .leading
        grid.setAccessibilityIdentifier("agent-inspector-facts")
        return grid
    }

    private static func promptSection(_ content: AgentInspectorContent,
                                      image: (String) -> NSImage?,
                                      openImage: @escaping (String, String, NSImage) -> Void,
                                      requestImage: (String, String) -> Void,
                                      cardFill: NSColor) -> NSView {
        let header = ToolKit.label("First Prompt", size: MacType.secondary, weight: .semibold, color: NativePanePalette.mutedText)
        var parts: [NSView] = [header]
        let prompt = content.firstPrompt.map(AgentInspectorContent.excerpt) ?? ""
        let images = content.firstPromptImages
        if !prompt.isEmpty {
            let text = ToolKit.label(prompt, size: MacType.secondary, wraps: true)
            text.isSelectable = true
            text.maximumNumberOfLines = 16
            text.cell?.truncatesLastVisibleLine = true
            text.setAccessibilityIdentifier("agent-inspector-first-prompt")
            let card = ToolKit.card(text, insets: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
            card.fillColor = cardFill
            parts.append(card)
        }
        if !images.isEmpty {
            parts.append(imagesStack(images, image: image, openImage: openImage, requestImage: requestImage, cardFill: cardFill))
            if images.count > promptImageLimit {
                parts.append(ToolKit.label(L10n.tr("Additional images in the conversation: %lld", images.count - promptImageLimit), size: MacType.caption,
                                           color: NativePanePalette.mutedText, wraps: true))
            }
        }
        if prompt.isEmpty && images.isEmpty {
            let message = content.firstPromptPartial
                ? "Earlier records aren't loaded."
                : (content.firstPromptUnavailable?.isEmpty == false ? content.firstPromptUnavailable! : "No prompt yet.")
            parts.append(ToolKit.label(message, size: MacType.secondary, color: NativePanePalette.mutedText, wraps: true))
        } else if content.firstPromptPartial {
            parts.append(ToolKit.label("Earlier records aren't loaded; this is the earliest loaded one.", size: MacType.caption,
                                       color: NativePanePalette.mutedText, wraps: true))
        }
        return ToolKit.vstack(parts, spacing: DesignTokens.Space.small)
    }

    private static func imagesStack(_ images: [AgentInspectorContent.PromptImage],
                                    image: (String) -> NSImage?,
                                    openImage: @escaping (String, String, NSImage) -> Void,
                                    requestImage: (String, String) -> Void,
                                    cardFill: NSColor) -> NSView {
        let stack = NSStackView(views: [])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setAccessibilityIdentifier("agent-inspector-first-prompt-images")
        for slot in images.prefix(promptImageLimit) {
            if slot.ready, let loaded = image(slot.id) {
                let button = NativeImageThumbnailButton(frame: .zero)
                button.translatesAutoresizingMaskIntoConstraints = false
                let size = button.configure(image: loaded, name: slot.name, maxSize: promptImageMaxSize) {
                    openImage(slot.id, slot.name, loaded)
                }
                button.widthAnchor.constraint(equalToConstant: size.width).isActive = true
                button.heightAnchor.constraint(equalToConstant: size.height).isActive = true
                button.setAccessibilityIdentifier("agent-inspector-first-prompt-image")
                stack.addArrangedSubview(button)
            } else {
                stack.addArrangedSubview(imageChip(name: slot.name, cardFill: cardFill))
                requestImage(slot.id, slot.name)
            }
        }
        return stack
    }

    private static func imageChip(name: String, cardFill: NSColor) -> NSView {
        let icon = NSImageView()
        icon.image = NativePanePalette.symbol("photo", size: MacType.caption, color: NativePanePalette.mutedText)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 14).isActive = true
        let label = ToolKit.label(name, size: MacType.caption, color: NativePanePalette.mutedText)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let chip = ToolKit.card(ToolKit.hstack([icon, label], spacing: DesignTokens.Space.small),
                                insets: NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8))
        chip.fillColor = cardFill
        chip.setAccessibilityIdentifier("agent-inspector-first-prompt-image-chip")
        let holder = NSView()
        holder.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(chip)
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            chip.topAnchor.constraint(equalTo: holder.topAnchor),
            chip.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            chip.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor),
        ])
        return holder
    }
}

@MainActor
final class TerminalSessionInspectorContainerNSView: NSView {
    let inspector = AgentSessionInspectorView(frame: .zero)
    private weak var workspace: WorkspaceModel?
    private weak var windowState: WindowState?
    private var sessionID = ""
    private var displayMode: AgentInspectorDisplayMode = .hidden
    private var inspectorWidth: CGFloat = AgentSessionInspectorView.defaultWidth
    private var cachedCard: SessionCardInfo?
    private var workspaceSubscription: AnyCancellable?
    private var streamSubscription: AnyCancellable?
    private weak var boundStream: AgentStreamModel?
    private var requestedInspectorImages = Set<String>()

    var cardOverride: SessionCardInfo? {
        didSet {
            cachedCard = cardOverride
            refresh(card: false)
        }
    }
    var contentOverride: AgentInspectorContent? {
        didSet { refresh(card: false) }
    }
    var inspectorContent: AgentInspectorContent? { inspector.content }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        inspector.isHidden = true
        addSubview(inspector)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !inspector.isHidden else { return nil }
        let local = convert(point, from: superview)
        guard inspector.frame.contains(local) else { return nil }
        return inspector.hitTest(local)
    }

    override func layout() {
        super.layout()
        switch displayMode {
        case .hidden:
            break
        case .docked:
            let w = min(inspectorWidth, bounds.width)
            inspector.frame = NSRect(x: max(0, bounds.width - w), y: 0, width: w, height: bounds.height)
        case .floating:
            inspector.frame = AgentSessionInspectorView.floatingFrame(inPaneBounds: bounds, width: inspectorWidth)
        }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        refresh(card: true)
    }

    func configure(
        workspace: WorkspaceModel,
        window: WindowState,
        sessionID: String,
        mode: AgentInspectorDisplayMode,
        inspectorWidth: CGFloat,
        plain: Bool
    ) {
        let targetChanged = self.workspace !== workspace || self.sessionID != sessionID
        let becameActive = self.displayMode == .hidden && mode != .hidden
        let windowChanged = self.windowState !== window
        let layoutChanged = self.displayMode != mode || self.inspectorWidth != inspectorWidth
        self.workspace = workspace
        self.windowState = window
        self.sessionID = sessionID
        self.displayMode = mode
        self.inspectorWidth = inspectorWidth
        inspector.floating = (mode == .floating)
        inspector.plain = plain
        inspector.isHidden = (mode == .hidden)
        if layoutChanged { needsLayout = true }

        if targetChanged {
            cachedCard = cardOverride
            requestedInspectorImages.removeAll()
            unbindStream()
            workspaceSubscription = workspace.objectWillChange
                .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
                .sink { [weak self] _ in self?.refresh(card: true) }
        }
        if mode != .hidden && (targetChanged || becameActive || windowChanged) {
            refresh(card: true)
        }
    }

    func tearDown() {
        workspaceSubscription = nil
        unbindStream()
        displayMode = .hidden
        inspector.floating = false
        inspector.isHidden = true
    }

    private func unbindStream() {
        streamSubscription = nil
        boundStream = nil
        inspector.imageProvider = { _ in nil }
        inspector.onOpenImage = { _, _, _ in }
        inspector.onRequestImage = { _, _ in }
    }

    private func bindStream(_ stream: AgentStreamModel) {
        guard boundStream !== stream else { return }
        boundStream = stream
        requestedInspectorImages.removeAll()
        streamSubscription = stream.objectWillChange
            .throttle(for: .milliseconds(400), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.refresh(card: false) }
        inspector.imageProvider = { [weak stream] id in stream?.imageCache[id] }
        inspector.onOpenImage = { [weak self, weak stream] id, name, fallback in
            guard let self, let stream else { return }
            Task { @MainActor in
                let original = await stream.fullSizeImage(id: id, name: name)
                NativeImagePreviewSheet.present(AgentImagePreviewItem(image: original ?? fallback, name: name), in: self.window)
            }
        }
        inspector.onRequestImage = { [weak self, weak stream] id, name in
            guard let self, let stream, !self.requestedInspectorImages.contains(id) else { return }
            self.requestedInspectorImages.insert(id)
            Task { @MainActor in
                await stream.loadImageFromDisk(id: id, name: name)
                if stream.imageCache[id] != nil { self.refresh(card: false) }
            }
        }
    }

    private func refresh(card: Bool) {
        guard displayMode != .hidden, !isHiddenOrHasHiddenAncestor else { return }
        if let contentOverride {
            inspector.apply(contentOverride)
            return
        }
        guard let workspace, let session = workspace.session(withID: sessionID) else { return }
        if card || cachedCard == nil {
            cachedCard = cardOverride ?? workspace.sessionCardInfo(sessionID, in: windowState ?? workspace.activeWindow)
        }
        let content: AgentInspectorContent
        if let stream = workspace.agentStreamModel(for: session) {
            bindStream(stream)
            stream.loadOriginPromptIfNeeded()
            let prompt = stream.inspectorFirstPrompt
            content = AgentInspectorContent(
                card: cachedCard,
                model: stream.inspectorModelLine,
                context: stream.inspectorContextLine,
                firstPrompt: prompt.text,
                firstPromptPartial: prompt.partial,
                firstPromptImages: prompt.images.map {
                    .init(id: $0.id, name: $0.name, ready: stream.imageCache[$0.id] != nil)
                }
            )
        } else {
            if boundStream != nil { unbindStream() }
            let launchPrompt = AgentInspectorContent.terminalLaunchPrompt(for: session)
            let launchModel = AgentInspectorContent.terminalLaunchModel(for: session)
                ?? cachedCard?.facts.first { $0.0 == "Model" }?.1
            content = AgentInspectorContent(
                card: cachedCard,
                model: launchModel,
                firstPrompt: launchPrompt,
                firstPromptUnavailable: launchPrompt == nil ? "Terminal sessions don't record prompts." : nil
            )
        }
        inspector.apply(content)
    }
}

struct TerminalSessionInspectorBridge: NSViewRepresentable {
    let workspace: WorkspaceModel
    let window: WindowState
    let sessionID: String
    let mode: AgentInspectorDisplayMode
    let inspectorWidth: CGFloat
    let plain: Bool

    func makeNSView(context: NSViewRepresentableContext<Self>) -> TerminalSessionInspectorContainerNSView {
        let view = TerminalSessionInspectorContainerNSView(frame: .zero)
        view.configure(workspace: workspace, window: window, sessionID: sessionID,
                       mode: mode, inspectorWidth: inspectorWidth, plain: plain)
        return view
    }

    func updateNSView(_ view: TerminalSessionInspectorContainerNSView, context: NSViewRepresentableContext<Self>) {
        view.configure(workspace: workspace, window: window, sessionID: sessionID,
                       mode: mode, inspectorWidth: inspectorWidth, plain: plain)
    }

    static func dismantleNSView(_ view: TerminalSessionInspectorContainerNSView, coordinator: ()) {
        view.tearDown()
    }
}
