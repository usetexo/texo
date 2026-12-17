import AppKit
import Combine
import SwiftUI
import TexoCore

/// Native presentation only. The CLI owns manifest validation, downloads,
/// package verification, atomic installation and rollback for both update paths.
@MainActor
final class MacAppUpdate: ObservableObject {
    struct Release: Decodable, Equatable {
        var versionName: String
        var versionCode: UInt64
        var notes: String
        var size: UInt64
        var build: String? = nil

        init(versionName: String, versionCode: UInt64, notes: String, size: UInt64, build: String? = nil) {
            self.versionName = versionName
            self.versionCode = versionCode
            self.notes = notes
            self.size = size
            self.build = build
        }
    }
    struct Check: Decodable { var available: Bool; var supported: Bool; var release: Release }
    enum Phase: Equatable { case idle, checking, downloading, ready, installing, current, failed }

    private static let dismissedKey = "ctx.update.dismissed"
    private static let snoozedUntilKey = "ctx.update.snoozedUntil"

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var release: Release?
    @Published private(set) var message = ""
    @Published private(set) var snoozedUntil: Date?

    private let configuredEnabled: Bool
    private var probeEnabled: Bool?
    var enabled: Bool { probeEnabled ?? configuredEnabled }
    private let checkInterval: TimeInterval
    private let snoozeInterval: TimeInterval
    private let currentBuildSHA: String
    private let now: () -> Date
    private var stage: String?
    private var lastAttempt: Date?
    private var process: Process?
    private var silentProcess: Process?
    private(set) var silentRefreshRunning = false
    private var timer: Task<Void, Never>?
    private var output: [String] = []
    private var silentOutput: [String] = []
    private let executable: URL?
    private let defaults: UserDefaults
    private let terminate: @MainActor () -> Void

    deinit { timer?.cancel() }

    init(
        executable: URL? = nil,
        defaults: UserDefaults = .standard,
        enabled: Bool = BuildDistribution.current.autoUpdateEnabled,
        checkInterval: TimeInterval = 6 * 3600,
        snoozeInterval: TimeInterval = 24 * 3600,
        currentBuildSHA: String = Build.sha,
        now: @escaping () -> Date = { Date() },
        terminate: @escaping @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
    ) {
        self.configuredEnabled = enabled
        self.checkInterval = checkInterval
        self.snoozeInterval = snoozeInterval
        self.currentBuildSHA = currentBuildSHA
        self.now = now
        self.executable = executable ?? Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("texo")
        self.defaults = defaults
        self.terminate = terminate
        let storedSnooze = defaults.double(forKey: Self.snoozedUntilKey)
        if storedSnooze > 0 {
            let until = Date(timeIntervalSince1970: storedSnooze)
            if now() < until {
                self.snoozedUntil = until
            } else {
                defaults.removeObject(forKey: Self.snoozedUntilKey)
            }
        }
    }

    var busy: Bool { [.checking, .downloading, .installing].contains(phase) }
    var hasStagedUpdate: Bool { stage != nil }

    var isSnoozed: Bool {
        guard let snoozedUntil else { return false }
        return now() < snoozedUntil
    }

    enum SidebarState: Equatable {
        case ready(String), installing, failed(String)
    }

    var sidebarState: SidebarState? {
        guard enabled, let release, !isSnoozed else { return nil }
        switch phase {
        case .ready where hasStagedUpdate: return .ready(release.versionName)
        case .installing: return .installing
        case .failed where hasStagedUpdate: return .failed(message)
        default: return nil
        }
    }

    var showsSidebarIndicator: Bool { sidebarState != nil }

    func start() {
        guard enabled, timer == nil, currentBuildSHA != "unknown", ProcessInfo.processInfo.environment["TEXO_PROBE"] == nil else { return }
        check(automatic: true)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                self?.refreshSnoozeExpiration()
                self?.check(automatic: true)
            }
        }
    }

    func refreshSnoozeExpiration() {
        if let until = snoozedUntil, now() >= until {
            snoozedUntil = nil
            defaults.removeObject(forKey: Self.snoozedUntilKey)
        }
    }

    func check(automatic: Bool = false) {
        guard enabled else {
            if !automatic {
                phase = .current
                message = L10n.tr("Automatic updates are disabled for this source build")
            }
            return
        }
        refreshSnoozeExpiration()
        if !automatic { clearSnooze() }
        guard !busy, !automatic || currentBuildSHA != "unknown" else { return }
        let currentNow = now()
        if automatic, let lastAttempt, currentNow.timeIntervalSince(lastAttempt) < checkInterval { return }
        if phase == .ready, let currentReady = release, stage != nil {
            silentRefresh(currentReady: currentReady, at: currentNow)
            return
        }
        lastAttempt = currentNow
        phase = .checking
        message = L10n.tr("Checking for updates…")
        command(["update", "check"], automatic: automatic) { [weak self] success in
            guard let self else { return }
            guard success, let line = self.output.last(where: { $0.hasPrefix("{") }),
                  let data = line.data(using: .utf8), let check = try? JSONDecoder().decode(Check.self, from: data)
            else { self.handleFailure(automatic: automatic); return }
            self.release = check.release
            if !check.available {
                self.phase = .current
                self.message = L10n.tr("Up to date")
            } else if !check.supported {
                self.phase = .current
                self.message = L10n.tr("The new version requires a newer macOS. You can keep using this version.")
            } else {
                self.prepareDownload(automatic: automatic)
            }
        }
    }

    func install() {
        guard !busy, stage != nil, phase == .ready || phase == .failed else { return }
        if let silentProcess {
            silentProcess.terminate()
            self.silentProcess = nil
            silentRefreshRunning = false
        }
        phase = .installing
        message = L10n.tr("Preparing installation…")
        // AppKit's termination delegate performs the save before starting a helper.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.terminate() }
        }
    }

    func quitBlocked(_ reason: String) {
        guard phase == .installing else { return }
        phase = .ready
        message = reason
    }

    /// Called once the delegate has permission to exit. A failed save never
    /// leaves a detached installer waiting for an unrelated future quit.
    func installBeforeQuit(reply: @escaping @MainActor (Bool) -> Void) {
        guard phase == .installing, let stage else { reply(true); return }
        command(["update", "install", "--stage", stage, "--wait-pid", String(ProcessInfo.processInfo.processIdentifier), "--relaunch"]) { [weak self] success in
            guard let self else { reply(false); return }
            if !success {
                self.handleFailure(automatic: false)
            }
            reply(success)
        }
    }

    func snooze() {
        let until = now().addingTimeInterval(snoozeInterval)
        snoozedUntil = until
        defaults.set(until.timeIntervalSince1970, forKey: Self.snoozedUntilKey)
        if let release {
            defaults.set(String(release.versionCode), forKey: Self.dismissedKey)
        }
    }

    func dismiss() { snooze() }

    func clearSnooze() {
        if snoozedUntil != nil { snoozedUntil = nil }
        defaults.removeObject(forKey: Self.snoozedUntilKey)
    }

    /// Directly stage update state for deterministic probes and UI gallery snapshots.
    func stageForProbe(
        phase: Phase,
        release: Release?,
        message: String = "",
        stage: String? = "/tmp/probe-stage",
        snoozedUntil: Date? = nil
    ) {
        self.probeEnabled = true
        self.phase = phase
        self.release = release
        self.message = message
        self.stage = [.ready, .installing, .failed].contains(phase) ? stage : nil
        self.snoozedUntil = snoozedUntil
    }
    private func prepareDownload(automatic: Bool) {
        guard let release else { return }
        phase = .downloading
        message = L10n.tr("Downloading update…")
        command(["update", "prepare"], automatic: automatic) { [weak self] success in
            guard let self else { return }
            guard success, let line = self.output.last(where: { $0.hasPrefix("{") }),
                  let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                  let stage = object["stage"] else {
                self.handleFailure(automatic: automatic)
                return
            }
            self.stage = stage
            self.phase = .ready
            self.message = L10n.tr("Version %@ is ready to install", release.versionName)
        }
    }

    private func silentRefresh(currentReady: Release, at currentNow: Date) {
        guard !silentRefreshRunning, let executable else { return }
        lastAttempt = currentNow
        silentRefreshRunning = true
        runSilentCommand(executable: executable, arguments: ["update", "check"]) { [weak self] success in
            guard let self, self.silentRefreshRunning else { return }
            guard success, let line = self.silentOutput.last(where: { $0.hasPrefix("{") }),
                  let data = line.data(using: .utf8),
                  let check = try? JSONDecoder().decode(Check.self, from: data) else {
                self.silentRefreshRunning = false
                self.lastAttempt = self.now().addingTimeInterval(-self.checkInterval + 300)
                return
            }
            guard check.available, check.supported else {
                self.silentRefreshRunning = false
                return
            }
            let isNewer = check.release.versionCode > currentReady.versionCode
                || (check.release.versionCode == currentReady.versionCode
                    && check.release.build != nil
                    && check.release.build != currentReady.build)
            guard isNewer else {
                self.silentRefreshRunning = false
                return
            }
            self.runSilentCommand(executable: executable, arguments: ["update", "prepare"]) { [weak self] prepared in
                guard let self, self.silentRefreshRunning else { return }
                self.silentRefreshRunning = false
                guard prepared,
                      self.phase == .ready,
                      let stageLine = self.silentOutput.last(where: { $0.hasPrefix("{") }),
                      let stageData = stageLine.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: stageData) as? [String: String],
                      let newStage = object["stage"] else {
                    self.lastAttempt = self.now().addingTimeInterval(-self.checkInterval + 300)
                    return
                }
                self.release = check.release
                self.stage = newStage
                self.message = L10n.tr("Version %@ is ready to install", check.release.versionName)
            }
        }
    }

    private func handleFailure(automatic: Bool) {
        lastAttempt = now().addingTimeInterval(-checkInterval + 300)
        if automatic && stage == nil {
            phase = .idle
            message = ""
            return
        }
        phase = .failed
        message = output.last { !$0.isEmpty } ?? L10n.tr("Update failed. Try again.")
    }

    private func command(_ args: [String], automatic: Bool = false, done: @escaping @MainActor (Bool) -> Void) {
        output = []
        guard let executable else {
            output = [L10n.tr("Updater not found")]
            done(false)
            return
        }
        do {
            process = try CtxCommand.run(ctx: executable, arguments: args, onLine: { line in
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    self.output.append(line)
                    if self.output.count > 12 { self.output.removeFirst() }
                    guard !line.hasPrefix("{") else { return }
                    if self.message != line { self.message = line }
                } }
            }, onExit: { outcome in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.process = nil; done(outcome == .succeeded) } }
            })
        } catch {
            output = [error.localizedDescription]
            done(false)
        }
    }

    private func runSilentCommand(executable: URL, arguments: [String], done: @escaping @MainActor (Bool) -> Void) {
        silentOutput = []
        do {
            silentProcess = try CtxCommand.run(ctx: executable, arguments: arguments, onLine: { line in
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    self.silentOutput.append(line)
                    if self.silentOutput.count > 12 { self.silentOutput.removeFirst() }
                } }
            }, onExit: { outcome in
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    self.silentProcess = nil
                    done(outcome == .succeeded)
                } }
            })
        } catch {
            silentProcess = nil
            done(false)
        }
    }
}

@MainActor
enum UpdatePresentation {
    static func notes(_ source: String) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        let lines = source.components(separatedBy: .newlines)
        for (index, line) in lines.enumerated() {
            let item = line.trimmingCharacters(in: .whitespaces)
            let bullet = ["- ", "* ", "• "].contains { item.hasPrefix($0) }
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = DesignTokens.Space.tight
            if bullet {
                style.headIndent = DesignTokens.Space.regular
                style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
            }
            let text = bullet ? "•\t" + item.dropFirst(2) : line
            result.append(NSAttributedString(string: text + (index < lines.count - 1 ? "\n" : ""),
                attributes: [.font: NSFont.systemFont(ofSize: DesignTokens.TypeScale.secondary),
                             .foregroundColor: SidebarInk.text, .paragraphStyle: style]))
        }
        return result
    }
}

/// Floating macOS 26 Liquid Glass circular update button placed beside the top-bar tool capsule.
@MainActor
final class MacUpdateToolbarButton: NativeSurfaceView {
    static let diameter: CGFloat = DesignTokens.Space.row

    private weak var model: WorkspaceModel?
    private let updater: MacAppUpdate
    private lazy var glassPlate = MacGlassPlate(cornerRadius: Self.diameter / 2)
    let button = NativeCustomButton(frame: .zero)
    private let busyRing = BusyRingLayerView()
    private var subscription: AnyCancellable?
    private var syncPending = false
    var onVisibilityChange: (() -> Void)?

    var showsControl: Bool { updater.sidebarState != nil }

    init(model: WorkspaceModel, updater: MacAppUpdate? = nil) {
        self.model = model
        self.updater = updater ?? model.appUpdate
        super.init(frame: NSRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        cornerRadius = Self.diameter / 2

        button.shapeStyle = .circle
        button.normalFill = .clear
        button.dimsWhenDisabled = false
        button.horizontalPadding = 0
        button.identifier = NSUserInterfaceItemIdentifier("toolbar-update-button")
        button.setAccessibilityIdentifier("toolbar-update-button")
        button.onTap = { [weak self] in self?.updater.install() }
        button.contextMenu = { [weak self] in self?.makeContextMenu() }
        addSubview(button)

        subscription = self.updater.objectWillChange.sink { [weak self] _ in
            guard let self, !self.syncPending else { return }
            self.syncPending = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.syncPending = false
                    self.syncUpdateButton()
                    self.onVisibilityChange?()
                }
            }
        }
        applySurface()
        syncUpdateButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.diameter, height: Self.diameter)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySurface()
        syncUpdateButton()
    }

    override func layout() {
        super.layout()
        glassPlate.frame = bounds
        button.frame = bounds.insetBy(dx: 1, dy: 1)
        let ringSize: CGFloat = DesignTokens.TypeScale.secondary
        busyRing.frame = NSRect(
            x: floor((button.bounds.width - ringSize) / 2),
            y: floor((button.bounds.height - ringSize) / 2),
            width: ringSize,
            height: ringSize
        )
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, showsControl else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return button.isEnabled ? button : self
    }

    func syncUpdateButton() {
        let state = updater.sidebarState
        let visible = state != nil
        isHidden = !visible
        button.isHidden = !visible
        guard let state else {
            busyRing.removeFromSuperview()
            button.iconImage = nil
            button.iconTint = nil
            return
        }
        button.titleText = ""
        switch state {
        case .ready(let version):
            busyRing.removeFromSuperview()
            button.isEnabled = true
            button.iconImage = Self.symbol("arrow.down.to.line")
            button.iconTint = NSColor(AppTheme.accent)
            button.toolTip = L10n.tr("Update ready: %@ — click to restart and update", version)
            button.accessibilityCustomLabel = L10n.tr("Restart to Update")
        case .installing:
            button.isEnabled = false
            button.iconImage = nil
            button.iconTint = nil
            busyRing.configure(
                color: NSColor(AppTheme.accent),
                spinning: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )
            if busyRing.superview !== button { button.addSubview(busyRing) }
            button.toolTip = L10n.tr("Preparing installation…")
            button.accessibilityCustomLabel = L10n.tr("Preparing installation…")
        case .failed(let reason):
            busyRing.removeFromSuperview()
            button.isEnabled = true
            button.iconImage = Self.symbol("arrow.clockwise")
            button.iconTint = NSColor(AppTheme.stateFailed)
            let detail = reason.isEmpty ? L10n.tr("Update failed. Try again.") : reason
            button.toolTip = detail
            button.accessibilityCustomLabel = L10n.tr("Retry")
        }
        needsLayout = true
        button.needsDisplay = true
    }

    private func applySurface() {
        cornerRadius = Self.diameter / 2
        if MacShell.glass {
            fillColor = .clear
            borderWidth = 0
            shadow = nil
            glassPlate.cornerRadius = Self.diameter / 2
            glassPlate.frame = bounds
            if glassPlate.superview !== self {
                addSubview(glassPlate, positioned: .below, relativeTo: button)
            }
            button.hoverFill = NativePanePalette.text.withAlphaComponent(0.08)
        } else {
            glassPlate.removeFromSuperview()
            fillColor = NSColor(AppTheme.sidebar)
            borderColor = NSColor(AppTheme.shellEdge)
            borderWidth = 1
            shadow = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? {
                let shadow = NSShadow()
                shadow.shadowColor = NSColor(AppTheme.shellShadow)
                shadow.shadowBlurRadius = 8
                shadow.shadowOffset = NSSize(width: 0, height: -2)
                return shadow
            }() : nil
            button.hoverFill = NSColor(AppTheme.surfaceHover)
        }
    }

    private static func symbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: DesignTokens.TypeScale.secondary, weight: .medium)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }

    private func makeContextMenu() -> NSMenu? {
        guard let state = updater.sidebarState else { return nil }
        switch state {
        case .installing:
            return nil
        case .ready(let version):
            let menu = TexoMenu.make("App Updates")
            menu.addActionItem(title: L10n.tr("Restart to Update (%@)…", version)) { [weak self] in
                self?.updater.install()
            }
            menu.addActionItem(title: L10n.tr("View Release Notes…")) { [weak self] in
                self?.openAboutSettings()
            }
            menu.addActionItem(title: L10n.tr("Hide for 24 Hours")) { [weak self] in
                self?.updater.snooze()
            }
            return menu
        case .failed:
            let menu = TexoMenu.make("App Updates")
            menu.addActionItem(title: L10n.tr("Retry")) { [weak self] in
                self?.updater.install()
            }
            menu.addActionItem(title: L10n.tr("View Release Notes…")) { [weak self] in
                self?.openAboutSettings()
            }
            menu.addActionItem(title: L10n.tr("Hide for 24 Hours")) { [weak self] in
                self?.updater.snooze()
            }
            return menu
        }
    }

    private func openAboutSettings() {
        guard let model else { return }
        model.requestedSettingsPage = .about
        model.openSettingsWindow()
    }
}

/// SwiftUI mount for the floating update button on empty workspaces without a session top bar.
struct MacUpdateToolbarOverlay: NSViewRepresentable {
    let model: WorkspaceModel

    func makeNSView(context: Context) -> MacUpdateToolbarButton {
        MacUpdateToolbarButton(model: model)
    }

    func updateNSView(_ nsView: MacUpdateToolbarButton, context: Context) {
        nsView.syncUpdateButton()
    }
}
