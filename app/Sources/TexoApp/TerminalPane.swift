import AppKit
import Combine
import TexoCore
import Foundation
import GhosttyTerminal
import SwiftUI

///
///
/// ```
/// ```
///
///
enum TerminalFont {
    static let size: CGFloat = 12.5
    static let family: String =
        NSFont.monospacedSystemFont(ofSize: size, weight: .regular).familyName ?? fallbackFamily
    static let fallbackFamily = "Menlo"
    static func nsFont(weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: weight)
    }
    ///
    ///
    ///
    static let cjkCodepointMap =
        "U+3000-U+303F,U+3400-U+4DBF,U+4E00-U+9FFF,U+F900-U+FAFF,U+FF00-U+FFEF=PingFang SC"

    static let cellHeightAdjust = "5%"
    static let thickenStrength = 64
    static let paneWeight: NSFont.Weight = .medium

    ///
    static let cellWidth: CGFloat = 7.5
    static let cellHeight: CGFloat = 15
}

@MainActor
final class TerminalPane: ObservableObject {
    ///
    static let appearance = TerminalConfiguration { builder in
        builder.withFontFamily(TerminalFont.family)
        builder.withFontFamily(TerminalFont.fallbackFamily)
        builder.withCustom("font-codepoint-map", TerminalFont.cjkCodepointMap)
        builder.withFontSize(Float(TerminalFont.size))
        builder.withCustom("adjust-cell-height", TerminalFont.cellHeightAdjust)
        builder.withCursorStyle(.block)
        builder.withWindowPaddingX(14)
        builder.withWindowPaddingY(8)
        builder.withCursorStyleBlink(true)
        builder.withFontThicken(true)
        builder.withFontThickenStrength(TerminalFont.thickenStrength)
    }

    ///
    ///
    ///
    ///
    static let theme = TerminalTheme(light: configuration(TerminalPalette.light),
                                     dark: configuration(TerminalPalette.dark))

    private static func configuration(_ scheme: TerminalPalette.Scheme) -> TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withBackground(TerminalPalette.hex(scheme.background))
            builder.withForeground(TerminalPalette.hex(scheme.foreground))
            builder.withCursorColor(TerminalPalette.hex(scheme.cursor))
            builder.withCursorText(TerminalPalette.hex(scheme.cursorText))
            builder.withSelectionBackground(TerminalPalette.hex(scheme.selection))
            builder.withSelectionForeground(TerminalPalette.hex(scheme.selectionText))
            for (index, value) in scheme.ansi.enumerated() {
                builder.withPalette(index, color: "#" + TerminalPalette.hex(value))
            }
        }
    }

    let sessionID: String
    ///
    private(set) var hostIdentity: String?
    private(set) var target: AttachTarget?
    let state = TerminalViewState(
        theme: TerminalPane.theme,
        terminalConfiguration: TerminalPane.appearance
    )

    ///
    var onOpenURL: ((String) -> Void)?


    @Published private(set) var exitCode: Int32?
    @Published private(set) var failure: String?
    @Published private(set) var failureDetail: String?

    ///
    private let box = ConnectionBox()

    ///
    private var terminal: InMemoryTerminalSession?

    ///
    ///
    ///
    private var journal: [Data] = []
    private var journalBytes = 0
    ///
    ///
    static var journalLimit = 4 << 20

    ///
    private(set) var journalRenewals = 0

    ///
    private(set) var replays = 0

    private weak var paintedSurface: TerminalSurface?
    private var paintedGrid: (cols: UInt16, rows: UInt16)?

    ///
    private weak var fedSurface: TerminalSurface?

    ///
    ///
    private(set) var history: Data?

    private(set) var historyFramesSeen = 0

    static var acceptsHistory = true

    ///
    ///
    /// See `holdsDroppedHistory(_:)`.
    private var surfaceHoldsDroppedHistory = false

    ///
    ///
    private func holdsDroppedHistory(_ surface: TerminalSurface) -> Bool {
        surfaceHoldsDroppedHistory && surface === fedSurface
    }

    private var actualGrid: (cols: UInt16, rows: UInt16)?

    ///
    private var forceDraw: (() -> Void)?
    private var drawOwner: ObjectIdentifier?
    private var drawCoalesced = false

    private var measuredSize: AnyCancellable?

    private var connectionGeneration = 0

    init(session: Session) {
        sessionID = session.id
        observeMeasuredSize()
        state.onOpenURL = { [weak self] url, kind in
            self?.openURLFromTerminal(url, kind: kind) ?? false
        }
        attach(to: session)
    }


    ///
    func openURLFromTerminal(_ url: String, kind: TerminalOpenURLKind) -> Bool {
        switch kind {
        case .unknown, .osc8:
            break
        case .text, .html:
            return false
        }
        //
        // `BUG IN CLIENT OF LIBPLATFORM: Trying to recursively lock an os_unfair_lock`.
        //
        DispatchQueue.main.async { [weak self] in self?.onOpenURL?(url) }
        return true
    }

    ///
    ///
    ///
    ///
    private func observeMeasuredSize() {
        measuredSize = state.$surfaceSize
            .compactMap { $0 }
            .sink { [weak self] metrics in
                self?.box.remember(metrics)
                self?.replayIfNeeded()
            }
    }

    ///
    func noteActualGrid(_ grid: (cols: UInt16, rows: UInt16)) {
        actualGrid = grid
        replayIfNeeded()
    }

    private func receive(_ data: Data, kind: HostOutputKind) {
        guard let terminal else { return }
        switch kind {
        case .history:
            historyFramesSeen += 1
            guard Self.acceptsHistory, history == nil else { return }
            history = data
        case .restore:
            journal = [data]
            journalBytes = data.count
        case .output:
            journal.append(data)
            journalBytes += data.count
        }
        if state.surface !== fedSurface {
            fedSurface = state.surface
            surfaceHoldsDroppedHistory = false
        }
        terminal.receive(data)
        scheduleDraw()
        if journalBytes > Self.journalLimit { renewSnapshot() }
    }

    ///
    ///
    private func scheduleDraw() {
        guard forceDraw != nil, !drawCoalesced else { return }
        drawCoalesced = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30) { [weak self] in
            guard let self else { return }
            drawCoalesced = false
            forceDraw?()
        }
    }

    func installDraw(owner: AnyObject, _ draw: @escaping () -> Void) {
        drawOwner = ObjectIdentifier(owner)
        forceDraw = draw
    }

    func removeDraw(owner: AnyObject) {
        guard drawOwner == ObjectIdentifier(owner) else { return }
        drawOwner = nil
        forceDraw = nil
    }

    ///
    ///
    private func renewSnapshot() {
        guard exitCode == nil, failure == nil, let target, let terminal else { return }
        journalRenewals += 1
        if fedSurface != nil, fedSurface === state.surface { surfaceHoldsDroppedHistory = true }
        journal.removeAll()
        journalBytes = 0
        box.detach()
        connect(to: target, terminal: terminal)
        box.resendViewport()
    }

    ///
    ///
    ///
    ///
    ///
    private func replayIfNeeded() {
        guard let surface = state.surface,
              let want = box.measuredViewport,
              let actual = actualGrid, actual == want
        else { return }
        guard surface !== paintedSurface, !holdsDroppedHistory(surface) else {
            paintedSurface = surface
            paintedGrid = actual
            return
        }
        paintedSurface = surface
        paintedGrid = actual
        //
        //
        //
        let surfaceAtSchedule = surface
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.state.surface === surfaceAtSchedule else { return }
            self.replay()
        }
    }

    ///
    private func replay() {
        guard let terminal, !journal.isEmpty else { return }
        guard let surface = state.surface, !holdsDroppedHistory(surface) else { return }
        replays += 1
        terminal.receive(Data("\u{1B}[3J".utf8))
        if let history { terminal.receive(history) }
        for chunk in journal { terminal.receive(chunk) }
        //
        scheduleDraw()
        for delay in [0.2, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.forceDraw?()
            }
        }
    }

    ///
    ///
    func reattach(to session: Session) {
        guard session.hostIdentity != hostIdentity else { return }
        box.detach()
        exitCode = nil
        failure = nil
        failureDetail = nil
        attach(to: session)
        box.resendViewport()
    }

    private func attach(to session: Session) {
        hostIdentity = session.hostIdentity
        target = session.attachTarget
        failureDetail = nil

        guard let target = session.attachTarget else {
            failure = if case let .exited(code) = session.state, code != 0 {
                L10n.tr("Session exited (%lld)", Int64(code))
            } else {
                L10n.tr("Session ended")
            }
            return
        }

        let box = self.box
        let terminal = terminal ?? InMemoryTerminalSession(
            write: { data in box.connection?.send(input: data) },
            resize: { [weak self] viewport in
                let grid = (cols: viewport.columns, rows: viewport.rows)
                Task { @MainActor in self?.noteActualGrid(grid) }
            }
        )
        let isFirstAttach = self.terminal == nil
        self.terminal = terminal

        connect(to: target, terminal: terminal)
        guard failure == nil else { return }

        if isFirstAttach {
            state.configuration = TerminalSurfaceOptions(backend: .inMemory(terminal))
        }
    }

    private func connect(to target: AttachTarget, terminal: InMemoryTerminalSession) {
        connectionGeneration += 1
        let generation = connectionGeneration
        do {
            box.connection = try SessionConnection(
                target: target,
                onOutput: { [weak self] data, kind in
                    Task { @MainActor in
                        guard let self, self.connectionGeneration == generation else { return }
                        self.receive(data, kind: kind)
                    }
                },
                onExit: { [weak self] code in
                    Task { @MainActor in
                        guard let self, self.connectionGeneration == generation else { return }
                        terminal.finish(exitCode: UInt32(bitPattern: code), runtimeMilliseconds: 0)
                        self.exitCode = code
                    }
                },
                onClose: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.connectionGeneration == generation,
                              self.exitCode == nil else { return }
                        self.failure = L10n.tr("Disconnected from the session")
                    }
                },
                onError: { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.connectionGeneration == generation else { return }
                        self.failure = message
                    }
                }
            )
        } catch {
            failure = L10n.tr("Could not connect to this terminal session")
            failureDetail = "\(target)：\(error)"
        }
    }

    ///
    var viewportText: String? { terminal?.readViewportText() }
    var measuredViewport: (cols: UInt16, rows: UInt16)? { box.measuredViewport }

    func typeForProbe(_ text: String) {
        box.connection?.send(input: Data(text.utf8))
    }

    ///
    func reassertSize() {
        box.resendViewport()
    }

    ///
    static func enableDebugLoggingIfAsked() {
        guard ProcessInfo.processInfo.environment["TEXO_TERMINAL_DEBUG"] == "1" else { return }
        let dir = URL(fileURLWithPath: Paths.logDir())
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("terminal-debug.log")
        FileManager.default.createFile(atPath: path.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: path) else { return }
        let queue = DispatchQueue(label: "ctx.terminal-debug")
        TerminalDebugLog.sink = { message in
            queue.async { try? handle.write(contentsOf: Data((message + "\n").utf8)) }
        }
        TerminalDebugLog.categories = [.metrics, .lifecycle]
        TerminalDebugLog.isEnabled = true
        NSLog("终端调试日志：\(path.path)")
    }

    ///
    func detach() {
        connectionGeneration += 1
        box.detach()
    }
}

private final class ConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: SessionConnection?
    private var viewport: (cols: UInt16, rows: UInt16)?

    var connection: SessionConnection? {
        get { lock.synchronized { storage } }
        set { lock.synchronized { storage = newValue } }
    }

    ///
    func remember(_ viewport: TerminalGridMetrics) {
        guard isMeasuredViewport(
            columns: viewport.columns,
            rows: viewport.rows,
            cellWidthPixels: viewport.cellWidthPixels,
            cellHeightPixels: viewport.cellHeightPixels
        ) else { return }
        lock.synchronized {
            self.viewport = (viewport.columns, viewport.rows)
            storage?.resize(cols: viewport.columns, rows: viewport.rows)
        }
    }

    var measuredViewport: (cols: UInt16, rows: UInt16)? {
        lock.synchronized { viewport }
    }

    func resendViewport() {
        lock.synchronized {
            guard let size = viewport else { return }
            storage?.resize(cols: size.cols, rows: size.rows)
        }
    }

    func detach() {
        let existing: SessionConnection? = lock.synchronized {
            let c = storage
            storage = nil
            return c
        }
        existing?.detach()
    }

    deinit { connection?.detach() }
}

struct TerminalPaneView: View {
    @ObservedObject var pane: TerminalPane
    ///
    var isVisible = true
    ///
    ///
    var isFocused = true
    var focusRequest: Int = 0
    var onRestart: (() -> Void)?
    var isRestarting = false
    var isShell = false
    var restoresAgent: AgentTool?

    var body: some View {
        ZStack {
            TerminalSurfaceHost(state: pane.state)
                //
                //
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            //
            //
            if isFocused {
                TerminalFocusGrabber(claim: focusRequest, state: pane.state)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            }
            TerminalRepaintTrigger(pane: pane, isActive: isVisible)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
            if let failure = pane.failure, !isShell || !isRestarting {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundStyle(AppTheme.mutedText)
                    Text(failure)
                        .font(.headline)
                        .foregroundStyle(AppTheme.text)
                    if let detail = pane.failureDetail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(AppTheme.mutedText)
                            .lineLimit(3)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    if isRestarting {
                        ProgressView()
                            .controlSize(.small)
                        Text(restoresAgent.map { L10n.tr("Restoring the %@ conversation…", $0.label) } ?? L10n.tr("Reopening…"))
                            .font(.caption)
                            .foregroundStyle(AppTheme.mutedText)
                    } else if let onRestart {
                        Button(
                            restoresAgent.map { L10n.tr("Restore the %@ conversation", $0.label) }
                                ?? L10n.tr("Reopen with the same command"),
                            action: onRestart
                        )
                        .keyboardShortcut(.defaultAction)
                        if let tool = restoresAgent {
                            Text(L10n.tr("Resumes %@ in the original directory. The previous terminal screen cannot be restored.", tool.label))
                                .font(.caption)
                                .foregroundStyle(AppTheme.mutedText)
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
                .padding(24)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.large))
                .overlay(RoundedRectangle(cornerRadius: MacRadius.large).stroke(AppTheme.hairline, lineWidth: 1))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        //
        .onAppear { pane.reassertSize() }
        .onChange(of: isVisible) { _, visible in
            guard visible else { return }
            pane.reassertSize()
        }
    }
}

///
private struct TerminalRepaintTrigger: NSViewRepresentable {
    let pane: TerminalPane
    let isActive: Bool

    func makeNSView(context _: NSViewRepresentableContext<Self>) -> NSView {
        TerminalRepaintAnchorView(pane: pane, isActive: isActive)
    }

    func updateNSView(_ view: NSView, context _: NSViewRepresentableContext<Self>) {
        (view as? TerminalRepaintAnchorView)?.setActive(isActive)
    }
}

private final class TerminalRepaintAnchorView: NSView {
    private weak var observedWindow: NSWindow?
    private let pane: TerminalPane
    private var isActive: Bool
    private var geometry: SurfaceGeometryWatch?

    init(pane: TerminalPane, isActive: Bool) {
        self.pane = pane
        self.isActive = isActive
        super.init(frame: .zero)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: NSApp
        )
        //
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        geometry = SurfaceGeometryWatch { [weak self] in
            guard let self, let view = terminalOfThisPane() else { return nil }
            let grid = pane.state.surfaceSize.map {
                "grid=\($0.columns)x\($0.rows) cell=\($0.cellWidthPixels)x\($0.cellHeightPixels)px"
            } ?? "grid=还没量"
            return (view, grid)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeCurrentWindow()
        //
        if window != nil, isActive {
            pane.installDraw(owner: self) { [weak self] in self?.drawNow() }
            geometry?.start()
        } else {
            pane.removeDraw(owner: self)
            geometry?.stop()
        }
        requestRepaint()
    }

    ///
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        guard window != nil else { return }
        if active {
            pane.installDraw(owner: self) { [weak self] in self?.drawNow() }
            geometry?.start()
            requestRepaint()
        } else {
            pane.removeDraw(owner: self)
            geometry?.stop()
            standDown()
        }
    }

    private func standDown() {
        guard let terminal = terminalOfThisPane() else { return }
        terminal.setSurfaceVisible(false)
        DispatchQueue.main.async { [weak self, weak terminal] in
            guard let self, let terminal, !self.isActive,
                  let window = self.window, terminal.window === window,
                  let responder = window.firstResponder as? NSView,
                  responder === terminal || responder.isDescendant(of: terminal)
            else { return }
            window.makeFirstResponder(nil)
        }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        requestRepaint()
    }

    private func observeCurrentWindow() {
        let center = NotificationCenter.default
        if let observedWindow {
            center.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: observedWindow)
            center.removeObserver(self, name: NSWindow.didEndLiveResizeNotification, object: observedWindow)
            center.removeObserver(self, name: NSWindow.didExitFullScreenNotification, object: observedWindow)
        }
        observedWindow = window
        guard let window else { return }
        center.addObserver(
            self,
            selector: #selector(windowNeedsRepaint),
            name: NSWindow.didDeminiaturizeNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(windowNeedsRepaint),
            name: NSWindow.didEndLiveResizeNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(windowNeedsRepaint),
            name: NSWindow.didExitFullScreenNotification,
            object: window
        )
    }

    @objc private func applicationDidBecomeActive(_: Notification) {
        requestRepaint()
    }

    @objc private func windowNeedsRepaint(_: Notification) {
        requestRepaint()
    }

    @objc private func screenParametersDidChange(_: Notification) {
        DispatchQueue.main.async { [weak self] in self?.requestRepaint() }
    }

    private func requestRepaint(remaining: Int = 3) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard isActive else { return }
            guard let terminal = terminalOfThisPane() else {
                if remaining > 1 { requestRepaint(remaining: remaining - 1) }
                return
            }

            terminal.setSurfaceVisible(false)
            terminal.fitToSize()
            terminal.setSurfaceVisible(true)
            terminal.needsDisplay = true
            terminal.layer?.setNeedsDisplay()
        }
    }

    ///
    ///
    private func drawNow() {
        terminalOfThisPane()?.fitToSize()
    }

    private func terminalOfThisPane() -> TerminalView? {
        findTerminal(of: pane.state, from: self)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

///
///
/// ```
/// NSHostingView.layout() → AppTerminalView.layout() → core.fitToSize()
///   → synchronizeMetrics() → terminalDidResize() → @Published surfaceSize = …
/// ```
///
/// "Publishing changes from within view updates is not allowed, this will cause
///
///
private struct TerminalSurfaceHost: NSViewRepresentable {
    let state: TerminalViewState
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: NSViewRepresentableContext<Self>) -> ShellCommandTerminalHost {
        let view = ShellCommandTerminalHost()
        context.coordinator.attach(state, to: view.terminalView)
        state.adopt(colorScheme: colorScheme)
        return view
    }

    func updateNSView(_ view: ShellCommandTerminalHost, context: NSViewRepresentableContext<Self>) {
        context.coordinator.attach(state, to: view.terminalView)
        state.adopt(colorScheme: colorScheme)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private var configuration: AnyCancellable?
        private weak var attached: TerminalViewState?

        func attach(_ state: TerminalViewState, to view: TerminalView) {
            guard attached !== state else { return }
            attached = state
            view.delegate = state
            view.controller = state.controller
            view.configuration = state.configuration
            configuration = state.$configuration
                .dropFirst() // Subscribing immediately emits the current value, already applied above.
                .sink { [weak view] options in
                    view?.configuration = options
                }
        }
    }
}

///
///
private struct TerminalFocusGrabber: NSViewRepresentable {
    let claim: Int
    let state: TerminalViewState

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSView {
        let view = NSView()
        grab(from: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ view: NSView, context: NSViewRepresentableContext<Self>) {
        grab(from: view, coordinator: context.coordinator)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator { var last = -1 }

    private func grab(from view: NSView, coordinator: Coordinator) {
        guard claim != coordinator.last else { return }
        coordinator.last = claim
        attempt(from: view, remaining: 3)
    }

    private func attempt(from view: NSView, remaining: Int) {
        DispatchQueue.main.async {
            guard let window = view.window, let terminal = findTerminal(of: state, from: view) else {
                if remaining > 1 { attempt(from: view, remaining: remaining - 1) }
                return
            }
            guard window.firstResponder !== terminal else { return }
            window.makeFirstResponder(terminal)
        }
    }

}

///
///
///
@MainActor
private func findTerminal(of state: TerminalViewState, from view: NSView) -> TerminalView? {
    var ancestor = view.superview
    while let current = ancestor {
        if let hit = terminal(in: current, of: state) { return hit }
        ancestor = current.superview
    }
    return nil
}

@MainActor
private func terminal(in view: NSView, of state: TerminalViewState) -> TerminalView? {
    if let terminal = view as? TerminalView, terminal.delegate === state { return terminal }
    for subview in view.subviews {
        if let hit = terminal(in: subview, of: state) { return hit }
    }
    return nil
}

