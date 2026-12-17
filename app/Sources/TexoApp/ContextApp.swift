import AppKit
import TexoCore
import SwiftUI

@main
struct ContextApp: App {
    @NSApplicationDelegateAdaptor(WorkspaceApplicationDelegate.self) private var appDelegate
    // Lifetime only. Dynamic menus observe their own command subtree; broker
    // traffic must not invalidate the WindowGroup/Settings scene owner.
    @State private var lifetime = WorkspaceLifetime()
    private var model: WorkspaceModel { lifetime.model }

    init() {
        autoreleasepool {
            if Bundle.main.object(forInfoDictionaryKey:"TexoBusinessOnlyBundle") as? Bool == true && !NativeBusinessHost.isHeadless {
                FileHandle.standardError.write(Data("此包只提供无窗口业务服务；请从 texo Web 启动。\n".utf8));exit(70)
            }
            Self.applyBundleDefaultHomeIfNeeded()
            Self.prepareDataRoot()
            // Intercept before scenes, browser engines, probes or writable Models.
            if NativeBusinessHost.isHeadless {
                if let complaint=Paths.misplacedRootComplaint() {FileHandle.standardError.write(Data(complaint.utf8));exit(70)}
                NativeBusinessHost.runHeadless()
            }
            // Chromium can start lazily, but NSApp's protocol subclass must be
            // installed before SwiftUI registers KVO; changing isa later crashes.
            WebEngine.prepareApplication()
            Self.refuseMisplacedRoot()
            TerminalPane.enableDebugLoggingIfAsked()
            Probe.runIfAsked()
            do {try NativeBusinessHost.prepare()}
            catch {
                FileHandle.standardError.write(Data("业务副本仍由原宿主持有或尚未确认：\(error)\n".utf8))
                exit(70)
            }
            if ProcessInfo.processInfo.environment["TEXO_SMOKE"] != nil {
                NSApplication.shared.setActivationPolicy(.accessory)
            }
            WebEngine.bootstrap()
            MainThreadStallMonitor.shared.start()
        }
    }

    private static func applyBundleDefaultHomeIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        guard env["TEXO_HOME"]?.isEmpty != false else { return }
        let leaf = Paths.bundleDefaultHomeName()
        guard leaf != ".texo" else { return }
        let resolved = Paths.root(texoHome: nil, home: env["HOME"], defaultHomeName: leaf)
        setenv("TEXO_HOME", resolved, 1)
    }

    private static func prepareDataRoot() {
        guard Paths.misplacedRootComplaint() == nil else { return }
        do { try Paths.prepareDataRoot() }
        catch {
            let message = L10n.tr("Legacy data migration is incomplete. Keep the old data and backups, quit the old app and Core, then try again.\n%@", String(describing: error))
            FileHandle.standardError.write(Data((message + "\n").utf8))
            if !NativeBusinessHost.isHeadless {
                let alert = NSAlert()
                alert.messageText = "Data Migration Incomplete"
                alert.informativeText = message
                alert.alertStyle = .critical
                alert.runModal()
            }
            exit(70)
        }
    }

    ///
    private static func refuseMisplacedRoot() {
        guard let complaint = Paths.misplacedRootComplaint() else { return }
        FileHandle.standardError.write(Data("\(complaint)\n".utf8))
        let alert = NSAlert()
        alert.messageText = "Dev Build Started with the Wrong Root"
        alert.informativeText = complaint
        alert.alertStyle = .critical
        alert.runModal()
        exit(1)
    }

    var body: some Scene {
        WindowGroup(Build.productName, id: WorkspaceWindow.sceneID, for: String.self) { workspaceID in
            WorkspaceWindow(model: model, workspaceID: workspaceID)
                .frame(minWidth: 900, minHeight: 560)
                .tint(AppTheme.accent)
                .task {
                    #if DEBUG
                    if ProcessInfo.processInfo.environment["TEXO_SMOKE"] == "settings" {
                        SettingsSceneSmoke.run(model: model)
                        return
                    }
                    #endif
                    await model.start()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .defaultPosition(.center)
        .commands { WorkspaceCommands(model: model) }

        Settings {
            SettingsView(model: model)
                .frame(minWidth: SettingsKit.Metrics.windowMinSize.width,
                       idealWidth: SettingsKit.Metrics.windowDefaultSize.width,
                       minHeight: SettingsKit.Metrics.windowMinSize.height,
                       idealHeight: SettingsKit.Metrics.windowDefaultSize.height)
                .navigationTitle("Settings")
                .toolbarBackground(.hidden, for: .windowToolbar)
        }
    }


}

///
/// Window lifetime and binding sync observe only the committed window presentation.
struct WorkspaceWindow: View {
    static let sceneID = "workspace"

    let model: WorkspaceModel
    @Binding var workspaceID: String?
    @State private var window: WindowState
    @StateObject private var presentation: WorkspaceWindowViewModel
    @Environment(\.openWindow) private var openWindow

    init(model: WorkspaceModel, workspaceID: Binding<String?>) {
        self.model = model
        _workspaceID = workspaceID
        let window = WindowState(workspaceID: workspaceID.wrappedValue)
        _window = State(initialValue: window)
        _presentation = StateObject(wrappedValue: WorkspaceWindowViewModel(model: model, window: window))
    }

    var body: some View {
        RootView(model: model, window: window)
            .navigationTitle(presentation.snapshot.title)
            .onAppear {
                model.register(window)
                model.windowOpener = { id in openWindow(id: Self.sceneID, value: id) }
                Self.smokeTestIfAsked(model: model)
                WorkspaceSwitchSmoke.runIfAsked(model: model)
                ScrollHitchSmoke.runIfAsked(model: model)
            }
            .onChange(of: presentation.snapshot.workspaceID) { _, id in
                if let id, id != workspaceID { workspaceID = id }
            }
    }
}

extension WorkspaceWindow {
    ///
    static func smokeTestIfAsked(model: WorkspaceModel) {
        guard ProcessInfo.processInfo.environment["TEXO_SMOKE"] == "multiwindow",
              model.windows.count == 1
        else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { model.newWindow() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            let main = NSApp.windows.filter { $0.isVisible && !($0 is NSPanel) }
            var lines: [String] = []
            lines.append("windows=\(main.count)")
            for window in main {
                let state = model.windows.first { model.windowCoordinator.host(for: $0).window === window }
                lines.append(
                    "title=\(window.title) workspace=\(state?.workspaceID ?? "-") key=\(window.isKeyWindow)"
                )
            }
            lines.append("registered=\(model.windows.map { $0.workspaceID ?? "nil" })")
            lines.append("current=\(model.workspaces.currentID)")
            FileHandle.standardError.write(Data((lines.joined(separator: "\n") + "\n").utf8))
            exit(0)
        }
    }
}

/// Native composition observes its window coordinator; child views receive scoped values.
struct RootView: View {
    let model: WorkspaceModel
    var window: WindowState? = nil

    var body: some View {
        WorkspaceRootContent(model: model, window: window)
            .id(WorkspacePresentationIdentity(model: ObjectIdentifier(model),
                                              window: (window ?? model.activeWindow).id))
    }
}

private struct WorkspaceRootContent: View {
    let model: WorkspaceModel
    let window: WindowState?
    @StateObject private var presentation: WorkspaceRootCoordinator

    init(model: WorkspaceModel, window: WindowState? = nil) {
        self.model = model
        self.window = window
        _presentation = StateObject(wrappedValue: WorkspaceRootCoordinator(model: model, window: window))
    }

    private var host: WindowState { window ?? model.activeWindow }

    private var sessionConfirmationShown: Binding<Bool> {
        Binding(
            get: { model.sessionConfirmation != nil && model.activeWindow === host },
            set: { if !$0 { model.sessionConfirmation = nil } })
    }

    private var sessionConfirmationTitle: String {
        model.sessionConfirmation?.title ?? ""
    }

    private var sessionConfirmationMessage: String {
        model.sessionConfirmation?.message ?? ""
    }

    private var sessionConfirmationDestructive: Bool {
        model.sessionConfirmation?.isDestructive ?? true
    }

    private var folderConfirmationShown: Binding<Bool> {
        Binding(
            get: { model.folderConfirmation != nil && model.activeWindow === host },
            set: { if !$0 { model.folderConfirmation = nil } })
    }

    private var folderConfirmationTitle: String {
        model.folderConfirmation?.title ?? ""
    }

    private func makeSessionConfirmationExtraView(
        updateConfirm: @escaping @MainActor (String, Bool) -> Void
    ) -> NSView? {
        guard let pending = model.sessionConfirmation, pending.action == .archive else { return nil }
        let targets = pending.documents.isEmpty
            ? []
            : model.layout.moveTargets(for: .session(pending.session.id))
        return ArchiveConfirmationExtraView(
            pending: pending,
            moveTargets: targets,
            onToggleArchiveChildren: { [weak model] includeChildren in
                guard let model, var current = model.sessionConfirmation else { return }
                current.archiveChildren = includeChildren
                model.sessionConfirmation = current
                updateConfirm(current.confirmLabel, current.isDestructive)
            },
            onToggleReleasePages: { [weak model] release in
                guard let model, var current = model.sessionConfirmation else { return }
                current.releasePages = release
                model.sessionConfirmation = current
                updateConfirm(current.confirmLabel, current.isDestructive)
            },
            onSelectDocumentDestination: { [weak model] destination in
                model?.sessionConfirmation?.documentDestination = destination
            }
        )
    }

    var body: some View {
        HSplitView {
            SidebarView(model: model)
                .environment(\.windowState, host)
                .modifier(MacShellSidebarCard())
                .frame(minWidth: SidebarSplitWidth.minimum, idealWidth: SidebarSplitWidth.initial, maxWidth: SidebarSplitWidth.maximum)
                .background(SidebarSplitWidth().frame(width: 0, height: 0))
                .ignoresSafeArea(.container, edges: .top)
                .overlay(alignment: .bottom) {
                    if model.activeWindow === host {
                        UndoNoticeBar(model: model)
                            .padding(.bottom, 48)
                            .animation(.easeOut(duration: MacMotion.fade), value: model.undoNotice?.id)
                    }
                }

            detail
                .background(WebPeekArea(peek: model.peek))
                .padding(.top, MacShell.detailTopInset)
                .overlay(alignment: .top) {
                    MacShellInspectorTopStrip(
                        rightmost: presentation.snapshot.right ?? presentation.snapshot.left,
                        rightFraction: presentation.snapshot.right == nil ? nil : presentation.snapshot.rightFraction)
                    .frame(height: MacShell.inset)
                }
                .frame(minWidth: 560, maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    ZStack {
                        AppTheme.canvas
                        if MacShell.glass {
                            MacShellInspectorGlass(
                                left: presentation.snapshot.left, right: presentation.snapshot.right,
                                rightFraction: presentation.snapshot.right == nil ? nil : presentation.snapshot.rightFraction)
                        }
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    HostMemoryAlertOverlay(model: model, window: host)
                }
                .ignoresSafeArea(.container, edges: .top)
        }
        .background(AppTheme.canvas)
        .background(WindowButtonAligner().frame(width: 0, height: 0))
        .background {
            if let window {
                WindowBinder(model: model, window: window).frame(width: 0, height: 0)
            }
        }
        .environment(\.windowState, host)
        .onChange(of: presentation.snapshot.left?.id) { _, _ in
            SessionSwitchMotion.crossfade(in: model.windowCoordinator.host(for: host).window)
        }
        .environment(\.remoteFiles, model.remoteFiles)
        .confirmSheet(
            isPresented: sessionConfirmationShown,
            title: sessionConfirmationTitle,
            message: sessionConfirmationMessage,
            action: model.sessionConfirmation?.confirmLabel ?? "Confirm",
            destructive: sessionConfirmationDestructive,
            extraView: { updateConfirm in makeSessionConfirmationExtraView(updateConfirm: updateConfirm) }
        ) {
            model.confirmSessionAction()
        }
        .confirmSheet(
            isPresented: folderConfirmationShown,
            title: folderConfirmationTitle,
            message: model.folderConfirmation?.message ?? "",
            action: model.folderConfirmation?.isProject == true ? "Remove" : "Delete"
        ) {
            model.confirmRemoveFolder()
        }
        .sheet(item: Binding(get: { model.remoteCwdPick }, set: { model.remoteCwdPick = $0 })) { pick in
            RemoteDirectoryPicker(
                remote: pick.remote,
                client: pick.client,
                initial: pick.current,
                ownerName: pick.ownerName,
                machineName: model.remoteLabel(pick.remote),
                purpose: pick.purpose
            ) { path in
                model.setRemoteCwd(path, for: pick.owner, on: pick.remote)
            }
        }
        .background {
            if let launch = host.agentLaunch {
                AgentLaunchPresentation(launch: launch) {
                    if host.agentLaunch === launch { host.agentLaunch = nil }
                }
                .id(launch.id)
            }
        }

    }

    ///
    ///
    ///
    private var detail: some View {
        GeometryReader { geometry in
            let split = SplitGeometry(
                size: geometry.size,
                rightFraction: presentation.snapshot.right == nil
                    ? nil : presentation.snapshot.rightFraction
            )
            ZStack(alignment: .topLeading) {
                if let card = split.right {
                    MacShellPinnedCardBackdrop(rect: card)
                }
                ZStack(alignment: .topLeading) {
                WebPaneDeck(
                    model: model, window: host, snap: presentation.snapshot.web, split: split
                )
                    .equatable()
                //
                TerminalPaneDeck(
                    model: model, window: host,
                    snap: presentation.snapshot.terminals, split: split
                )
                .equatable()
                // See `WorkspaceModel.liveAgentPanes`.
                AgentPaneDeck(
                    model: model, window: host, snap: presentation.snapshot.agents, split: split
                )
                    .equatable()
                columnChrome(.left, split: split)
                columnChrome(.right, split: split)
                }
                .clipShape(SplitClipShape(split: split))
                if let card = split.right {
                    MacShellPinnedCardRim(rect: card)
                }
                if split.hasRight {
                    SplitDivider(
                        split: split,
                        onDrag: { model.dragRightColumn(to: $0) },
                        onCommit: { model.commitRightColumnFraction(in: host) }
                    )
                        .frame(height: geometry.size.height)
                        .offset(x: split.dividerX - SplitGeometry.grabWidth / 2)
                }
            }
            .coordinateSpace(name: SplitGeometry.space)
            .background(ColumnFocusArea(split: split) { model.focusColumn($0, in: host) })
        }
    }

    @ViewBuilder
    private func columnChrome(_ column: WorkspaceModel.PaneColumn, split: SplitGeometry) -> some View {
        let session = column == .right ? presentation.snapshot.right : presentation.snapshot.left
        if column == .left || split.hasRight {
            let rect = split.rect(of: column)
            Group {
                if column == .left, let pending = presentation.snapshot.pending {
                    PendingSessionPane(tab: pending.value)
                } else if column == .left, let selectedTask = presentation.snapshot.selectedTask {
                    NativeControlMount(make: { ControlPlaneTaskDetailNSView(frame: .zero) }) { view in
                        view.update(
                            task: selectedTask,
                            folderName: presentation.snapshot.selectedTaskFolderName,
                            resolvedDirectory: presentation.snapshot.selectedTaskDirectory,
                            model: model,
                            windowState: host
                        )
                    }
                } else if let session {
                    if showsWebPane(session) {
                        Color.clear
                    } else {
                        classicDetail(session, column: column)
                    }
                } else if column == .left {
                    WelcomeView(
                        model: model, snapshot: presentation.snapshot.welcome
                    ).equatable()
                }
            }
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX)
        }
    }

    ///
    private func showsWebPane(_ session: Session) -> Bool {
        guard !session.archived, case .web = session.kind else { return false }
        return model.webPane(for: session) != nil
    }

    @ViewBuilder
    private func classicDetail(
        _ session: Session, column: WorkspaceModel.PaneColumn
    ) -> some View {
        if session.archived {
            AgentArchivedCardContainer(session: session, model: model)
        } else {
            SessionDetail(session: session, model: model, column: column)
                .id(session.id)
        }
    }
}

struct WelcomeView: View, Equatable {
    nonisolated static func == (a: WelcomeView, b: WelcomeView) -> Bool { a.snapshot == b.snapshot }
    let model: WorkspaceModel
    let snapshot: WelcomeSnapshot
    @Environment(\.openSettings) private var openSettings
    @Environment(\.windowState) private var windowState
    private var recentSessions: [Session] { snapshot.recentSessions }
    private var directory: String { snapshot.directory }
    init(model: WorkspaceModel, snapshot: WelcomeSnapshot) { self.model = model; self.snapshot = snapshot }
    init(model: WorkspaceModel, recentSessions: [Session], directory: String) {
        self.init(model: model, snapshot: WelcomeSnapshot(recentSessions: recentSessions,
            directory: directory))
    }

    ///
    enum QuickStart: Hashable, Identifiable {
        case program(WorkspaceModel.NewSessionProgram)
        case web

        var id: String {
            switch self {
            case let .program(program): program.rawValue
            case .web: "web"
            }
        }

        var label: String {
            switch self {
            case let .program(program): program.label
            case .web: "Web"
            }
        }

        var icon: MenuIcon {
            switch self {
            case let .program(program): program.icon
            case .web: .web
            }
        }
    }

    static let quickStarts: [QuickStart] = [
        .program(.claudePanel), .program(.claudeInteractive), .program(.codexPanel), .program(.ctxAgent), .program(.opencodePanel),
        .program(.deepseek), .program(.kimi), .program(.grokPanel), .program(.antigravityPanel), .program(.minimax), .program(.shell), .web,
    ]

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    if snapshot.showOnboarding {
                        OnboardingCard(
                            directory: directory,
                            tools: .shared,
                            onLaunchProgram: { program, cwd in
                                let window = windowState ?? model.activeWindow
                                let folder = model.focusedFolder(in: window)
                                let destination = model.creationDestination(in: folder, window: window)
                                Task { await model.newSession(in: folder, program: program, cwd: cwd, at: destination) }
                            },
                            onDismiss: {
                                model.dismissOnboarding()
                            }
                        )
                    }
                    if !snapshot.hasProjects { projectStart }
                    recent

                    quickStart
                }
                .frame(maxWidth: 780, alignment: .leading)
                .padding(.horizontal, 44)
                .padding(.vertical, 48)
                //
                .frame(
                    maxWidth: .infinity,
                    minHeight: geometry.size.height,
                    alignment: .center
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.canvas)
        .overlay(alignment: .topTrailing) {
            MacUpdateToolbarOverlay(model: model)
                .frame(width: MacUpdateToolbarButton.diameter, height: MacUpdateToolbarButton.diameter)
                .padding(.top, floor((AppTheme.topBarHeight - MacUpdateToolbarButton.diameter) / 2))
                .padding(.trailing, DesignTokens.Space.regular)
        }
    }

    private var projectStart: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            Text("Project")
                .font(.system(size: MacType.list, weight: .medium))
                .foregroundStyle(AppTheme.mutedText)
            HStack(spacing: 12) {
                Image(systemName: "folder")
                    .font(.system(size: MacType.title))
                    .foregroundStyle(AppTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open a Project Folder")
                        .font(.system(size: MacType.list, weight: .medium))
                        .foregroundStyle(AppTheme.text)
                    Text("Sessions and terminals created in this project open in this folder. You can also drag a folder from Finder into the sidebar.")
                        .font(.system(size: MacType.secondary))
                        .foregroundStyle(AppTheme.mutedText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button("New Empty Group") { model.newFolder(under: nil) }
                    .controlSize(.large)
                Button("Open Project Folder…") { model.openProject() }
                    .controlSize(.large)
                    .help("⌘O")
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.controlPrimary)
                    .accessibilityIdentifier("welcome-open-project")
            }
            .padding(DesignTokens.Space.regular)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.large))
        }
    }

    @ViewBuilder
    private var recent: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            Text("Recent Sessions")
                .font(.system(size: MacType.list, weight: .medium))
                .foregroundStyle(AppTheme.mutedText)

            if recentSessions.isEmpty {
                HStack(spacing: DesignTokens.Space.small) {
                    Image(systemName: "bubble.left.and.bubble.right")
                    Text("No sessions yet; start one below")
                }
                .font(.system(size: MacType.list))
                .foregroundStyle(AppTheme.mutedText)
                .padding(.horizontal, DesignTokens.Space.treeIndent)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.large))
            } else {
                VStack(spacing: 2) {
                    ForEach(recentSessions) { session in
                        RecentSessionButton(session: session) { model.reveal(session) }
                    }
                }
                .padding(4)
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.large))
                .overlay {
                    RoundedRectangle(cornerRadius: MacRadius.large)
                        .stroke(AppTheme.hairline, lineWidth: 1)
                }
            }
        }
    }

    private var quickStart: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Start")
                    .font(.system(size: MacType.list, weight: .medium))
                    .foregroundStyle(AppTheme.mutedText)
                Spacer(minLength: 12)
                if snapshot.hasProjects {
                    Button("Open Project…") { model.openProject() }
                        .buttonStyle(.plain)
                        .font(.system(size: MacType.secondary, weight: .medium))
                        .foregroundStyle(AppTheme.accentInk)
                        .help("⌘O")
                        .accessibilityIdentifier("welcome-open-another-project")
                }
                Label((directory as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.mutedText)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help(directory)
            }

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: DesignTokens.Space.small), count: 3),
                spacing: DesignTokens.Space.small
            ) {
                ForEach(Self.quickStarts) { item in
                    QuickStartButton(item: item, primary: item == .program(.shell)) {
                        switch item {
                        case let .program(program):
                            Task { await model.newSession(in: model.focusedFolder, program: program) }
                        case .web:
                            model.promptForWebSession(in: model.focusedFolder)
                        }
                    }
                }
            }
        }
    }
}

private struct RecentSessionButton: View {
    let session: Session
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Space.small) {
                SessionIcon(program: session.brandProgram, kind: session.kind, favicon: nil)
                Text(session.displayName)
                    .foregroundStyle(AppTheme.text)
                    .lineLimit(1)
                Spacer(minLength: 12)
                if !session.isShellSession {
                    Circle()
                        .fill(stateColor)
                        .frame(width: 6, height: 6)
                }
                Text(kindLabel)
                    .foregroundStyle(AppTheme.mutedText)
                Image(systemName: "chevron.right")
                    .font(.system(size: MacType.footnote, weight: .semibold))
                    .foregroundStyle(AppTheme.mutedText)
            }
            .font(.system(size: MacType.list))
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .background(hovering ? AppTheme.surfaceHover : .clear, in: RoundedRectangle(cornerRadius: MacRadius.medium))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    ///
    private var kindLabel: String {
        typealias Program = WorkspaceModel.NewSessionProgram
        switch session.kind {
        case let .agentStream(command, _, _, _):
            switch session.streamProgram {
            case "claude": return command.contains("claude-tmux-app") ? Program.claudeInteractive.label : Program.claudePanel.label
            case "codex": return Program.codexPanel.label
            case "opencode": return Program.opencodePanel.label
            case "texo-agent": return Program.ctxAgent.label
            case "kimi": return Program.kimi.label
            case "minimax": return Program.minimax.label
            case "grok": return Program.grokPanel.label
            case "antigravity": return Program.antigravityPanel.label
            case "deepseek": return Program.deepseek.label
            default: return "Agent"
            }
        case .terminal:
            switch session.brandProgram {
            case "claude": return Program.claudeInteractive.label
            case "codex": return Program.codex.label
            case "opencode": return Program.opencode.label
            case "deepseek": return Program.deepseekTui.label
            case "kimi": return Program.kimi.label
            case "minimax": return Program.minimaxTui.label
            case "grok": return "Grok TUI" // Support existing terminal sessions. New sessions offer only the graphical panel.
            case "antigravity": return Program.antigravity.label
            case "": return Program.shell.label
            case let other: return other
            }
        case .web: return "Web"
        case .file: return "Files"
        case .page: return "Page"
        }
    }

    private var stateColor: Color {
        switch session.state {
        case .waiting: AppTheme.stateWaiting
        case .busy: AppTheme.stateBusy
        case .scheduled: AppTheme.stateScheduled
        case .idle: AppTheme.stateIdle
        case let .exited(code): code == 0 ? AppTheme.stateIdle : AppTheme.stateFailed
        }
    }
}

private struct QuickStartButton: View {
    let item: WelcomeView.QuickStart
    var primary = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Space.small) {
                Group {
                    if let image = item.icon.image {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                    }
                }
                .frame(width: 20, height: 20)
                Text(item.label)
                    .font(.system(size: MacType.list, weight: .medium))
                    .foregroundStyle(AppTheme.text)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(hovering ? AppTheme.surfaceHover : AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.large))
            .overlay {
                RoundedRectangle(cornerRadius: MacRadius.large)
                    .stroke(primary ? AppTheme.accent.opacity(0.28) : AppTheme.hairline, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

///
struct WindowButtonAligner: NSViewRepresentable {
    final class Probe: NSView {
        private let splitDivider = SidebarDividerLine()
        private lazy var buttonAligner = WindowButtonAlignmentController { [weak self] window in
            SessionSwitchMotion.prepare(in: window)
            self?.splitDivider.sync()
        }

        func detach() {
            buttonAligner.detach()
            splitDivider.detach()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            buttonAligner.attach(to: window)
            splitDivider.attach(to: window)
            DispatchQueue.main.async { [weak window] in SessionSwitchMotion.prepare(in: window) }
        }
    }

    func makeNSView(context _: NSViewRepresentableContext<Self>) -> Probe { Probe() }
    static func dismantleNSView(_ probe: Probe, coordinator: ()) { probe.detach() }
    func updateNSView(_: Probe, context _: NSViewRepresentableContext<Self>) {}
}

///
///
struct WindowChromeArea: View {
    var body: some View {
        Bridge().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct Bridge: NSViewRepresentable {
    func makeNSView(context _: NSViewRepresentableContext<Self>) -> WindowDragAreaView { WindowDragAreaView() }
    func updateNSView(_: WindowDragAreaView, context _: NSViewRepresentableContext<Self>) {}
}

final class WindowDragAreaView: NSView {
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2 else {
            window?.performDrag(with: event)
            return
        }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }
}

///
///
///
private struct WebPaneDeck: View, Equatable {
    nonisolated static func == (a: WebPaneDeck, b: WebPaneDeck) -> Bool {
        a.snap == b.snap && a.split == b.split
    }

    let model: WorkspaceModel
    let window: WindowState
    let snap: WebDeckSnapshot
    let split: SplitGeometry

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(snap.entries, id: \.sessionID) { entry in
                let column = entry.column
                let isVisible = column != nil
                let rect = split.rect(of: column ?? .left)
                WebPaneView(
                    pane: entry.pane,
                    focusRequest: snap.focusRequests,
                    profileName: entry.profileName,
                    engineLabel: entry.engineLabel,
                    isVisible: isVisible,
                    isFocused: entry.isFocused,
                    onCloseColumn: column == .right
                        ? { model.closeRightColumn(in: window) } : nil,
                    // The renderer needs an identity; the live payload is resolved when the menu opens.
                    sessionMenu: WebSessionMenu(sessionID: entry.sessionID, model: model)
                )
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX)
                .opacity(isVisible ? 1 : 0)
                .allowsHitTesting(isVisible)
                .zIndex(isVisible ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

///
struct TerminalPaneDeck: View, Equatable {
    nonisolated static func == (a: TerminalPaneDeck, b: TerminalPaneDeck) -> Bool {
        a.snap == b.snap && a.split == b.split
    }

    let model: WorkspaceModel
    let window: WindowState
    let snap: TerminalDeckSnapshot
    let split: SplitGeometry

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(snap.entries, id: \.sessionID) { entry in
                TerminalDeckItemView(
                    model: model,
                    window: window,
                    entry: entry,
                    focusRequests: snap.focusRequests,
                    split: split
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct TerminalDeckItemView: View {
    let model: WorkspaceModel
    let window: WindowState
    let entry: TerminalDeckSnapshot.Entry
    let focusRequests: Int
    let split: SplitGeometry
    @ObservedObject private var inspectorPreference = AgentInspectorPreference.shared

    var body: some View {
        let column = entry.column
        let isVisible = column != nil
        let loopInset: CGFloat = entry.hasLoopBanner ? SessionLoopBannerMetrics.height + 1 : 0
        let taskInset: CGFloat = entry.hasTaskBanner ? ControlPlaneTaskBannerMetrics.height + 1 : 0
        let rect = split.rect(of: column ?? .left)
            .insetBy(top: AppTheme.topBarHeight + 1 + loopInset + taskInset)
        let target = AgentInspectorFloatingTarget(
            windowID: window.id,
            column: column ?? .left,
            sessionID: entry.inspectorSessionID
        )
        let mode: AgentInspectorDisplayMode = (isVisible && entry.supportsInspector)
            ? inspectorPreference.displayMode(inPaneWidth: rect.width, target: target)
            : .hidden
        let shouldClearFloating = inspectorPreference.floatingTarget == target
            && (!isVisible || inspectorPreference.canDock(inPaneWidth: rect.width))
        let dockedWidth = mode == .docked ? inspectorPreference.width(forPaneWidth: rect.width) : 0
        let inspectorWidth: CGFloat = switch mode {
        case .hidden: 0
        case .docked: dockedWidth
        case .floating: inspectorPreference.floatingWidth(forPaneWidth: rect.width)
        }
        let terminalWidth = max(1, rect.width - dockedWidth)

        ZStack(alignment: .topLeading) {
            TerminalPaneView(
                pane: entry.pane,
                isVisible: isVisible,
                isFocused: entry.isFocused,
                focusRequest: focusRequests,
                onRestart: entry.session.isShellSession ? nil : {
                    Task { await model.restart(entry.session) }
                },
                isRestarting: entry.isRestarting,
                isShell: entry.session.isShellSession,
                restoresAgent: entry.restoresAgent
            )
            .task(id: isVisible) {
                guard isVisible, entry.session.launchedInteractiveShell || entry.session.isShellSession,
                      entry.session.isDead,
                      !model.isRemoteOffline(entry.session) else { return }
                await model.restart(entry.session)
            }
            .frame(width: terminalWidth, height: rect.height)

            if entry.supportsInspector {
                TerminalSessionInspectorBridge(
                    workspace: model,
                    window: window,
                    sessionID: entry.inspectorSessionID,
                    mode: mode,
                    inspectorWidth: inspectorWidth,
                    plain: mode == .docked && split.hasRight
                )
                .frame(width: rect.width, height: rect.height)
                .allowsHitTesting(isVisible && mode != .hidden)
            }
        }
        .onChange(of: shouldClearFloating, initial: true) { _, clear in
            guard clear else { return }
            DispatchQueue.main.async {
                AgentInspectorPreference.shared.dismissFloating(for: target)
            }
        }
        .frame(width: rect.width, height: rect.height, alignment: .topLeading)
        .offset(x: rect.minX, y: rect.minY)
        .opacity(isVisible ? 1 : 0)
        .allowsHitTesting(isVisible)
        .zIndex(isVisible ? 1 : 0)
    }
}

///
///
private struct AgentPaneDeck: NSViewRepresentable, Equatable {
    nonisolated static func == (a: AgentPaneDeck, b: AgentPaneDeck) -> Bool {
        a.snap == b.snap && a.split == b.split
    }

    let model: WorkspaceModel
    let window: WindowState
    let snap: AgentDeckSnapshot
    let split: SplitGeometry

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentPaneDeckNSView {
        let view = AgentPaneDeckNSView(frame: NSRect(origin: .zero, size: split.size))
        view.apply(model: model, window: window, snap: snap, split: split)
        return view
    }

    func updateNSView(_ view: AgentPaneDeckNSView, context: NSViewRepresentableContext<Self>) {
        view.apply(model: model, window: window, snap: snap, split: split)
    }

    static func dismantleNSView(_ view: AgentPaneDeckNSView, coordinator: ()) {
        view.tearDownAll()
    }
}

@MainActor
final class AgentPaneDeckNSView: NSView {
    private var panes: [String: AgentStreamPaneNSView] = [:]

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        for sub in subviews.reversed() {
            guard !sub.isHidden, sub.frame.contains(local) else { continue }
            if let hit = sub.hitTest(local) {
                return hit
            }
        }
        return nil
    }

    func apply(model: WorkspaceModel, window: WindowState, snap: AgentDeckSnapshot, split: SplitGeometry) {
        let keepIDs = Set(snap.entries.map(\.sessionID))
        for (sessionID, pane) in panes where !keepIDs.contains(sessionID) {
            pane.removeFromSuperview()
            let stream = pane.model
            pane.stop()
            panes.removeValue(forKey: sessionID)
            DispatchQueue.main.async {
                stream.paneGate.setVisible(false)
            }
        }

        for entry in snap.entries {
            let sessionID = entry.sessionID
            let isVisible = entry.column != nil
            let loopInset: CGFloat = entry.hasLoopBanner ? SessionLoopBannerMetrics.height + 1 : 0
            let taskInset: CGFloat = entry.hasTaskBanner ? ControlPlaneTaskBannerMetrics.height + 1 : 0
            let rect = split.rect(of: entry.column ?? .left).insetBy(top: AppTheme.topBarHeight + 1 + loopInset + taskInset)

            let pane: AgentStreamPaneNSView
            if let existing = panes[sessionID] {
                pane = existing
                if pane.model !== entry.stream {
                    pane.rebindIfNeeded(model: entry.stream, style: .current, layout: pane.transcriptLayout)
                }
            } else {
                let created = AgentStreamPaneNSView(model: entry.stream)
                panes[sessionID] = created
                addSubview(created)
                pane = created
            }

            pane.remoteFiles = model.remoteFiles
            pane.windowID = window.id
            pane.openURLHandler = { [weak model] url in
                model?.openLinkFromPane(url.absoluteString, session: sessionID)
            }
            pane.attachInspector(workspace: model, sessionID: sessionID, window: window, column: entry.column ?? .left)
            pane.splitOpen = split.hasRight
            if !isVisible, let current = AgentInspectorPreference.shared.floatingTarget,
               current.windowID == window.id, current.sessionID == sessionID {
                DispatchQueue.main.async {
                    AgentInspectorPreference.shared.dismissFloating(for: current)
                }
            }

            if pane.frame != rect {
                pane.frame = rect
                pane.layoutSubtreeIfNeeded()
            }
            if pane.isHidden != !isVisible {
                pane.isHidden = !isVisible
            }
            if isVisible {
                // Keep visible pane ordered on top of any hidden siblings.
                if subviews.last !== pane {
                    addSubview(pane, positioned: .above, relativeTo: nil)
                }
            }

            let stream = entry.stream
            if stream.paneGate.isVisible != isVisible {
                DispatchQueue.main.async { [weak pane] in
                    stream.paneGate.setVisible(isVisible)
                    pane?.syncTranscriptAndOverlay()
                }
            }
        }
    }

    func tearDownAll() {
        let all = panes.values
        panes.removeAll()
        for pane in all {
            pane.removeFromSuperview()
            let stream = pane.model
            pane.stop()
            DispatchQueue.main.async {
                stream.paneGate.setVisible(false)
            }
        }
    }
}

/// Resource identity and content selection are projected per session and window.
private struct SessionDetail: View {
    let session: Session
    let model: WorkspaceModel
    var column: WorkspaceModel.PaneColumn = .left
    @Environment(\.windowState) private var windowState
    var body: some View {
        let window = windowState ?? model.activeWindow
        SessionDetailContent(model: model, window: window, session: session, column: column)
            .id(WorkspacePresentationIdentity(model: ObjectIdentifier(model), window: window.id))
    }
}

private struct SessionDetailContent: View {
    let model: WorkspaceModel
    let window: WindowState
    let column: WorkspaceModel.PaneColumn
    @StateObject private var presentation: SessionDetailCoordinator
    private var snapshot: SessionDetailSnapshot { presentation.snapshot }
    private var session: Session { snapshot.session }
    private var runtime: Session { snapshot.execution?.session ?? session }
    init(model: WorkspaceModel, window: WindowState, session: Session, column: WorkspaceModel.PaneColumn) {
        self.model = model; self.window = window; self.column = column
        _presentation = StateObject(wrappedValue: SessionDetailCoordinator(model: model, window: window, session: session))
    }

    var body: some View {
        Group {
            detail
        }.task(id: snapshot.execution?.session?.hostIdentity) {
            guard let execution = snapshot.execution, let active = execution.session, active.id != session.id else { return }
            model.preparePanel(for: active)
            if window.focusedColumn == column { model.focusPane() }
        }.task(id: snapshot.tuiViewRequest) {
            guard snapshot.tuiViewRequest != nil else { return }
            model.requestTUIView(for: session.id)
        }
    }

    @ViewBuilder
    private var detail: some View {
        if snapshot.openedSubagent != nil, let subTask = snapshot.subagentTask {
            SubagentDetailView(
                task: subTask,
                parentTitle: session.displayName,
                isLocalSession: session.origin == nil,
                onBack: { model.closeSubagent() }
            )
            .background {
                if column == snapshot.focusedColumn {
                    Button("") { model.closeSubagent() }.keyboardShortcut("1").hidden()
                }
            }
        } else if case .web = session.kind {
            ProgressView("Preparing page…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: session.id) { model.prepareWebPane(for: session) }
        } else if snapshot.execution == nil, case .agentStream = session.kind, (openedChange == nil || snapshot.file == nil) {
            AgentSessionDetailContainer(
                model: model,
                window: window,
                column: column,
                snapshot: snapshot
            )
        } else {
            splitDetail
        }
    }

    private var splitDetail: some View {
        VStack(spacing: 0) {
            SessionTopBar(
                session: session, model: model, column: column, openedChange: openedChange,
                remoteLabels: snapshot.remoteLabels
            )

            MacShellInspectorHairline(session: session, splitOpen: snapshot.splitOpen)

            if let loopTask = snapshot.loopTask {
                NativeControlMount(make: { SessionLoopBannerNSView(frame: .zero) }) {
                    $0.update(task: loopTask, model: model, windowState: window)
                }
                    .frame(height: SessionLoopBannerMetrics.height)
                Rectangle().fill(AppTheme.hairline).frame(height: 1)
            }

            if let cpTask = snapshot.controlPlaneTask {
                NativeControlMount(make: { ControlPlaneTaskBannerNSView(frame: .zero) }) {
                    $0.update(task: cpTask, model: model, windowState: window)
                }
                    .frame(height: ControlPlaneTaskBannerMetrics.height)
                Rectangle().fill(AppTheme.hairline).frame(height: 1)
            }

            if let opened = openedChange, let file = snapshot.file {
                if let diff = snapshot.diff?.value {
                    DiffView(model: diff, file: file, cwd: opened.directory, session: opened.session)
                } else {
                    ProgressView("Preparing diff…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .task(id: opened.directory) {
                            model.prepareDiff(
                                forCwd: opened.directory,
                                on: model.originOfSession(opened.session)
                            )
                        }
                }
            } else {
                main
            }
        }
        //
        .background {
            if column == snapshot.focusedColumn {
                Button("") { model.closeChange() }.keyboardShortcut("1").hidden()
            }
        }
    }

    private var openedChange: WorkspaceModel.OpenedChange? { snapshot.opened }

    private var waitingSymbol: String {
        if case .tuiView = snapshot.execution?.source { return "terminal" }
        return "clock.arrow.circlepath"
    }

    private var openLinkInApp: OpenURLAction {
        OpenURLAction { [weak model] url in
            model?.openLinkFromPane(url.absoluteString, session: session.id)
            return .handled
        }
    }

    @ViewBuilder
    private var main: some View {
        if let message = snapshot.execution?.waiting {
            ContentUnavailableView(message, systemImage: waitingSymbol)
        } else if case .agentStream = runtime.kind, snapshot.offline || runtime.attachTarget == nil {
            AgentOfflineHistoryContainer(
                session: runtime,
                model: model,
                windowID: window.id,
                offline: snapshot.offline,
                restarting: snapshot.restarting,
                access: snapshot.historyAccess
            )
        } else if snapshot.offline, let origin = session.origin {
            VStack(spacing: 12) {
                Image(systemName: "network.slash").font(.system(size: MacIcon.empty))
                Text(L10n.tr("%@ is disconnected", snapshot.remoteLabels[origin.name.lowercased()] ?? origin.name)).font(.headline)
                Text("Tabs and groups are preserved; reconnect to continue.")
                    .foregroundStyle(AppTheme.mutedText)
                Button("Reconnect") {
                    Task { await model.setRemoteConnected(true, name: origin.name) }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if case let .page(page) = session.kind {
            PageView(page: page, model: model)
        } else if case .agentStream = runtime.kind {
            if let stream = snapshot.stream?.value, !snapshot.inAgentDeck {
                AgentStreamView(model: stream)
                .environment(\.openURL, openLinkInApp)
            } else if snapshot.stream != nil {
                //
                Color.clear
            } else if runtime.attachTarget == nil {
                AgentStreamPlaceholder(
                    session: runtime, model: model, isRestarting: snapshot.restarting
                )
                .equatable()
            } else {
                ProgressView("Connecting to agent…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: runtime.hostIdentity) { model.preparePanel(for: runtime) }
            }
        } else if case .file = session.kind {
            if let browser = snapshot.browser?.value {
                FilesView(browser: browser, onNewTerminal: { directory in
                    Task { await model.newSession(in: model.focusedFolder, cwd: directory) }
                }, editsInline: true)
                .environment(\.openURL, openLinkInApp)
            } else {
                ProgressView("Preparing file pane…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task(id: runtime.hostIdentity) { model.preparePanel(for: runtime) }
            }
        } else if snapshot.hasTerminal {
            //
            //
            Color.clear
        } else {
            ProgressView("Preparing terminal…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: runtime.hostIdentity) { model.preparePanel(for: runtime) }
        }
    }

}

///
///
private struct AgentOfflineHistoryContainer: NSViewRepresentable {
    let session: Session
    let model: WorkspaceModel
    let windowID: UUID
    let offline: Bool
    let restarting: Bool
    let access: AgentHistoryAccess?

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentOfflineHistoryNSView {
        let view = AgentOfflineHistoryNSView(frame: .zero)
        view.apply(session: session, model: model, windowID: windowID, offline: offline, restarting: restarting, access: access)
        return view
    }

    func updateNSView(_ view: AgentOfflineHistoryNSView, context: NSViewRepresentableContext<Self>) {
        view.apply(session: session, model: model, windowID: windowID, offline: offline, restarting: restarting, access: access)
    }

    static func dismantleNSView(_ view: AgentOfflineHistoryNSView, coordinator: ()) {
        view.tearDown()
    }
}

@MainActor
final class AgentOfflineHistoryNSView: NativeSurfaceView {
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private var paneView: AgentStreamPaneNSView?
    private var previewStream: AgentStreamModel?
    private var currentKey = ""
    private var buttonAction: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = NSColor(AppTheme.canvas)
        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .small
        actionButton.target = self
        actionButton.action = #selector(handleActionButton)
        addSubview(actionButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func handleActionButton() {
        buttonAction?()
    }

    func apply(
        session: Session,
        model: WorkspaceModel,
        windowID: UUID,
        offline: Bool,
        restarting: Bool,
        access: AgentHistoryAccess?
    ) {
        if offline, let origin = session.origin {
            actionButton.isHidden = false
            actionButton.title = "Reconnect"
            actionButton.isEnabled = true
            buttonAction = { [weak model] in
                Task { await model?.setRemoteConnected(true, name: origin.name) }
            }
        } else if session.isDead && !session.archived {
            actionButton.isHidden = false
            actionButton.title = restarting ? "Reconnecting…" : "Reconnect Session"
            actionButton.isEnabled = !restarting
            buttonAction = { [weak model] in
                Task { await model?.restart(session) }
            }
        } else {
            actionButton.isHidden = true
            buttonAction = nil
        }

        let reason = offline ? "Origin machine offline" : "Agent not running"
        let key = "\(access?.replica.scope ?? "local")/\(access?.identity ?? "local")/\(session.id)/\(offline)"
        if currentKey != key || previewStream == nil {
            previewStream?.detach()
            let nextStream = AgentStreamModel.historyPreview(session: session, access: access, reason: reason)
            currentKey = key
            previewStream = nextStream
            if let existing = paneView {
                existing.rebindIfNeeded(model: nextStream, style: .current, layout: AgentTranscriptLayout())
            } else {
                let created = AgentStreamPaneNSView(model: nextStream)
                addSubview(created)
                paneView = created
            }
        }
        paneView?.remoteFiles = model.remoteFiles
        paneView?.windowID = windowID
        paneView?.openURLHandler = { [weak model] url in
            model?.openLinkFromPane(url.absoluteString, session: session.id)
        }
        paneView?.attachInspector(workspace: model, sessionID: session.id,
                                  window: model.windows.first { $0.id == windowID })
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        var barH: CGFloat = 0
        if !actionButton.isHidden {
            actionButton.sizeToFit()
            let bw = ceil(actionButton.frame.width)
            let bh = ceil(actionButton.frame.height)
            barH = bh + 12
            actionButton.frame = NSRect(x: max(12, w - 12 - bw), y: 6, width: bw, height: bh)
        }
        paneView?.frame = NSRect(x: 0, y: barH, width: w, height: max(0, h - barH))
    }

    func tearDown() {
        paneView?.stop()
        paneView?.removeFromSuperview()
        paneView = nil
        previewStream?.detach()
        previewStream = nil
    }
}

struct AgentStreamPlaceholder: NSViewRepresentable, Equatable {
    nonisolated static func == (a: AgentStreamPlaceholder, b: AgentStreamPlaceholder) -> Bool {
        a.session.id == b.session.id && a.session.isDead == b.session.isDead
            && a.session.archived == b.session.archived
            && a.isRestarting == b.isRestarting
    }

    let session: Session
    let model: WorkspaceModel
    let isRestarting: Bool

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentStreamPlaceholderNSView {
        let view = AgentStreamPlaceholderNSView(frame: .zero)
        view.apply(session: session, model: model, isRestarting: isRestarting)
        return view
    }

    func updateNSView(_ view: AgentStreamPlaceholderNSView, context: NSViewRepresentableContext<Self>) {
        view.apply(session: session, model: model, isRestarting: isRestarting)
    }

    static func dismantleNSView(_ view: AgentStreamPlaceholderNSView, coordinator: ()) {
        view.cancelAutoRestart()
    }
}

private struct AgentArchivedCardContainer: NSViewRepresentable {
    let session: Session
    let model: WorkspaceModel

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentArchivedSessionNSView {
        let view = AgentArchivedSessionNSView(frame: .zero)
        view.apply(session: session, model: model)
        return view
    }

    func updateNSView(_ view: AgentArchivedSessionNSView, context: NSViewRepresentableContext<Self>) {
        view.apply(session: session, model: model)
    }
}

@MainActor
final class AgentArchivedSessionNSView: NativeSurfaceView {
    private let iconView = NSImageView(frame: .zero)
    private let titleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .semibold), color: NativePanePalette.text, lines: 1)
    private let subtitleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.list), color: NSColor(AppTheme.mutedText), lines: 0)
    private let restoreButton = NSButton(title: L10n.tr("Unarchive"), target: nil, action: nil)
    private let deleteButton = NSButton(title: L10n.tr("Delete Session…"), target: nil, action: nil)
    private var onRestore: (() -> Void)?
    private var onDelete: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = NSColor(AppTheme.canvas)
        iconView.image = NSImage(systemSymbolName: "archivebox.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 30, weight: .regular))
        iconView.contentTintColor = NSColor(AppTheme.mutedText)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.alignment = NSTextAlignment.center
        addSubview(titleLabel)

        subtitleLabel.alignment = NSTextAlignment.center
        subtitleLabel.stringValue = L10n.tr("This session is archived. Its record and resumable conversation are preserved.")
        addSubview(subtitleLabel)

        restoreButton.bezelStyle = .rounded
        restoreButton.target = self
        restoreButton.action = #selector(handleRestore)
        addSubview(restoreButton)

        deleteButton.bezelStyle = .rounded
        deleteButton.hasDestructiveAction = true
        deleteButton.target = self
        deleteButton.action = #selector(handleDelete)
        addSubview(deleteButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func handleRestore() { onRestore?() }
    @objc private func handleDelete() { onDelete?() }

    func apply(session: Session, model: WorkspaceModel) {
        titleLabel.stringValue = session.displayName
        onRestore = { [weak model] in
            Task { await model?.restoreArchived(session: session.id) }
        }
        onDelete = { [weak model] in
            model?.requestDelete(session)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 48, h > 48 else { return }
        let maxW = max(80, w - 48)
        titleLabel.sizeToFit()
        let titleH = ceil(titleLabel.frame.height)
        let subSz = subtitleLabel.sizeThatFits(NSSize(width: min(460, maxW), height: CGFloat.greatestFiniteMagnitude))
        let subH = ceil(subSz.height)
        restoreButton.sizeToFit()
        deleteButton.sizeToFit()
        let rw = ceil(restoreButton.frame.width)
        let dw = ceil(deleteButton.frame.width)
        let bh = max(ceil(restoreButton.frame.height), ceil(deleteButton.frame.height))
        let totalH: CGFloat = 34 + 12 + titleH + 12 + subH + 12 + bh
        var y = max(24, floor((h - totalH) * 0.5))

        iconView.frame = NSRect(x: floor((w - 36) * 0.5), y: y, width: 36, height: 34)
        y += 46
        let tw = min(maxW, ceil(titleLabel.frame.width) + 4)
        titleLabel.frame = NSRect(x: floor((w - tw) * 0.5), y: y, width: tw, height: titleH)
        y += titleH + 12
        let sw = min(460, maxW)
        subtitleLabel.frame = NSRect(x: floor((w - sw) * 0.5), y: y, width: sw, height: subH)
        y += subH + 12
        let rowW = rw + 8 + dw
        let rx = floor((w - rowW) * 0.5)
        restoreButton.frame = NSRect(x: rx, y: y, width: rw, height: bh)
        deleteButton.frame = NSRect(x: rx + rw + 8, y: y, width: dw, height: bh)
    }
}

/// 100% Pure AppKit Session Conversation Column Container (TopBar + Hairline + Conversation Body / Deck Pass-Through).
private struct AgentSessionDetailContainer: NSViewRepresentable {
    let model: WorkspaceModel
    let window: WindowState
    let column: WorkspaceModel.PaneColumn
    let snapshot: SessionDetailSnapshot

    func makeNSView(context: NSViewRepresentableContext<Self>) -> AgentSessionDetailNSView {
        let view = AgentSessionDetailNSView(
            session: snapshot.session,
            model: model,
            window: window,
            column: column,
            snapshot: snapshot
        )
        return view
    }

    func updateNSView(_ view: AgentSessionDetailNSView, context: NSViewRepresentableContext<Self>) {
        view.apply(model: model, window: window, column: column, snapshot: snapshot)
    }

    static func dismantleNSView(_ view: AgentSessionDetailNSView, coordinator: ()) {
        view.tearDown()
    }
}

@MainActor
final class AgentSessionDetailNSView: NSView {
    private let topBar: SessionTopBarNSView
    private let hairline = NativeSurfaceView(frame: .zero)
    private let loopBanner = SessionLoopBannerNSView(frame: .zero)
    private let loopHairline = NativeSurfaceView(frame: .zero)
    private let taskBanner = ControlPlaneTaskBannerNSView(frame: .zero)
    private let taskHairline = NativeSurfaceView(frame: .zero)

    private var offlineHistoryView: AgentOfflineHistoryNSView?
    private var fallbackStreamView: AgentStreamPaneNSView?
    private var placeholderView: AgentStreamPlaceholderNSView?
    private var attachingSpinner: NSProgressIndicator?
    private var attachingLabel: NSTextField?

    private weak var model: WorkspaceModel?
    private var isFocusedColumn = false
    private var hasOpenedChange = false
    private var hasLoopBanner = false
    private var hasTaskBanner = false
    private var passThroughBody = false
    private var lastPrepareIdentity: String?

    override var isFlipped: Bool { true }

    init(
        session: Session,
        model: WorkspaceModel,
        window: WindowState,
        column: WorkspaceModel.PaneColumn,
        snapshot: SessionDetailSnapshot
    ) {
        self.topBar = SessionTopBarNSView(
            session: session,
            model: model,
            column: column,
            openedChange: snapshot.opened,
            remoteLabels: snapshot.remoteLabels
        )
        super.init(frame: .zero)
        topBar.windowState = window
        hairline.fillColor = .clear
        loopHairline.fillColor = NSColor(AppTheme.hairline)
        taskHairline.fillColor = NSColor(AppTheme.hairline)
        loopBanner.isHidden = true
        loopHairline.isHidden = true
        taskBanner.isHidden = true
        taskHairline.isHidden = true
        addSubview(topBar)
        addSubview(hairline)
        addSubview(loopBanner)
        addSubview(loopHairline)
        addSubview(taskBanner)
        addSubview(taskHairline)
        apply(model: model, window: window, column: column, snapshot: snapshot)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        let headerBottom = AppTheme.topBarHeight + 1
            + (hasLoopBanner ? SessionLoopBannerMetrics.height + 1 : 0)
            + (hasTaskBanner ? ControlPlaneTaskBannerMetrics.height + 1 : 0)
        if local.y <= headerBottom {
            return super.hitTest(point)
        }
        // When the live pane is rendered inside `AgentPaneDeckNSView` directly beneath us,
        // let all mouse/scroll events in the body region pass straight through to it!
        if passThroughBody {
            return nil
        }
        return super.hitTest(point)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isFocusedColumn,
           hasOpenedChange,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "1" {
            model?.closeChange()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func apply(
        model: WorkspaceModel,
        window: WindowState,
        column: WorkspaceModel.PaneColumn,
        snapshot: SessionDetailSnapshot
    ) {
        let session = snapshot.session
        self.model = model
        self.isFocusedColumn = (column == snapshot.focusedColumn)
        self.hasOpenedChange = (snapshot.opened != nil)
        let hadLoopBanner = self.hasLoopBanner
        if let loopTask = snapshot.loopTask {
            self.hasLoopBanner = true
            loopBanner.isHidden = false
            loopHairline.isHidden = false
            loopBanner.update(task: loopTask, model: model, windowState: window)
        } else {
            self.hasLoopBanner = false
            loopBanner.isHidden = true
            loopHairline.isHidden = true
        }
        let hadTaskBanner = self.hasTaskBanner
        if let cpTask = snapshot.controlPlaneTask {
            self.hasTaskBanner = true
            taskBanner.isHidden = false
            taskHairline.isHidden = false
            taskBanner.update(task: cpTask, model: model, windowState: window)
        } else {
            self.hasTaskBanner = false
            taskBanner.isHidden = true
            taskHairline.isHidden = true
        }
        if hadLoopBanner != self.hasLoopBanner || hadTaskBanner != self.hasTaskBanner {
            needsLayout = true
        }

        topBar.update(
            session: session,
            model: model,
            column: column,
            openedChange: snapshot.opened,
            remoteLabels: snapshot.remoteLabels,
            windowState: window
        )

        enum BodyMode {
            case offlineHistory
            case fallbackStream(AgentStreamModel)
            case deckPassThrough
            case placeholder
            case attaching
        }

        let mode: BodyMode
        if snapshot.offline || session.attachTarget == nil {
            if !snapshot.offline, session.attachTarget == nil, snapshot.stream == nil, snapshot.historyAccess == nil, !session.isDead {
                mode = .placeholder
            } else {
                mode = .offlineHistory
            }
        } else if let stream = snapshot.stream?.value, !snapshot.inAgentDeck {
            mode = .fallbackStream(stream)
        } else if snapshot.stream != nil {
            mode = .deckPassThrough
        } else if session.attachTarget == nil {
            mode = .placeholder
        } else {
            mode = .attaching
        }

        passThroughBody = false
        if case .deckPassThrough = mode {
            passThroughBody = true
        }

        // Tear down inactive subviews cleanly
        if case .offlineHistory = mode {} else {
            offlineHistoryView?.tearDown()
            offlineHistoryView?.removeFromSuperview()
            offlineHistoryView = nil
        }
        if case .fallbackStream = mode {} else {
            fallbackStreamView?.stop()
            fallbackStreamView?.removeFromSuperview()
            fallbackStreamView = nil
        }
        if case .placeholder = mode {} else {
            placeholderView?.cancelAutoRestart()
            placeholderView?.removeFromSuperview()
            placeholderView = nil
        }
        if case .attaching = mode {} else {
            attachingSpinner?.stopAnimation(nil)
            attachingSpinner?.removeFromSuperview()
            attachingSpinner = nil
            attachingLabel?.removeFromSuperview()
            attachingLabel = nil
            lastPrepareIdentity = nil
        }

        switch mode {
        case .offlineHistory:
            let oh = offlineHistoryView ?? {
                let v = AgentOfflineHistoryNSView(frame: .zero)
                addSubview(v)
                return v
            }()
            offlineHistoryView = oh
            oh.apply(
                session: session,
                model: model,
                windowID: window.id,
                offline: snapshot.offline,
                restarting: snapshot.restarting,
                access: snapshot.historyAccess
            )

        case .fallbackStream(let stream):
            let pane: AgentStreamPaneNSView
            if let existing = fallbackStreamView {
                pane = existing
                pane.rebindIfNeeded(model: stream, style: .current, layout: pane.transcriptLayout)
            } else {
                let created = AgentStreamPaneNSView(model: stream)
                addSubview(created)
                fallbackStreamView = created
                pane = created
            }
            pane.remoteFiles = model.remoteFiles
            pane.windowID = window.id
            pane.openURLHandler = { [weak model] url in
                model?.openLinkFromPane(url.absoluteString, session: session.id)
            }
            pane.attachInspector(workspace: model, sessionID: session.id, window: window, column: column)

        case .deckPassThrough:
            break

        case .placeholder:
            let ph = placeholderView ?? {
                let v = AgentStreamPlaceholderNSView(frame: .zero)
                addSubview(v)
                return v
            }()
            placeholderView = ph
            ph.apply(session: session, model: model, isRestarting: snapshot.restarting)

        case .attaching:
            if attachingSpinner == nil {
                let sp = NSProgressIndicator(frame: .zero)
                sp.style = .spinning
                sp.controlSize = .regular
                sp.startAnimation(nil)
                addSubview(sp)
                attachingSpinner = sp

                let lbl = NativeLabel.make(font: .systemFont(ofSize: MacType.list), color: NSColor(AppTheme.mutedText), lines: 1)
                lbl.stringValue = L10n.tr("Connecting to agent…")
                addSubview(lbl)
                attachingLabel = lbl
            }
            let pid = String(describing: session.hostIdentity)
            if lastPrepareIdentity != pid {
                lastPrepareIdentity = pid
                DispatchQueue.main.async { [weak model] in
                    model?.preparePanel(for: session)
                }
            }
        }

        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        let topH = AppTheme.topBarHeight
        topBar.frame = NSRect(x: 0, y: 0, width: w, height: topH)
        hairline.frame = NSRect(x: 0, y: topH, width: w, height: 1)
        let inspectorShown = AgentInspectorPreference.shared.shows(inPaneWidth: w)
        let splitOpen = topBar.splitOpen
        let shows = inspectorShown && !MacShell.glass && !splitOpen
        hairline.fillColor = shows ? NSColor(AppTheme.sidebar) : inspectorShown && splitOpen ? NSColor(AppTheme.shellEdge) : .clear
        if shows || (inspectorShown && splitOpen) {
            let inspectorWidth = AgentInspectorPreference.shared.width(forPaneWidth: w)
            hairline.frame = NSRect(x: w - inspectorWidth, y: topH, width: shows ? inspectorWidth : 1, height: 1)
        }

        var contentY = topH + 1
        if hasLoopBanner {
            let bannerH = SessionLoopBannerMetrics.height
            loopBanner.frame = NSRect(x: 0, y: contentY, width: w, height: bannerH)
            loopHairline.frame = NSRect(x: 0, y: contentY + bannerH, width: w, height: 1)
            contentY += bannerH + 1
        }
        if hasTaskBanner {
            let bannerH = ControlPlaneTaskBannerMetrics.height
            taskBanner.frame = NSRect(x: 0, y: contentY, width: w, height: bannerH)
            taskHairline.frame = NSRect(x: 0, y: contentY + bannerH, width: w, height: 1)
            contentY += bannerH + 1
        }

        let bodyRect = NSRect(x: 0, y: contentY, width: w, height: max(0, h - contentY))
        offlineHistoryView?.frame = bodyRect
        fallbackStreamView?.frame = bodyRect
        fallbackStreamView?.splitOpen = topBar.splitOpen
        placeholderView?.frame = bodyRect

        if let sp = attachingSpinner, let lbl = attachingLabel {
            lbl.sizeToFit()
            let lw = ceil(lbl.frame.width)
            let lh = ceil(lbl.frame.height)
            let totalH = 24 + 10 + lh
            let sy = bodyRect.minY + max(24, floor((bodyRect.height - totalH) * 0.5))
            sp.frame = NSRect(x: floor((w - 24) * 0.5), y: sy, width: 24, height: 24)
            lbl.frame = NSRect(x: floor((w - lw) * 0.5), y: sy + 34, width: lw, height: lh)
        }
    }

    func tearDown() {
        offlineHistoryView?.tearDown()
        fallbackStreamView?.stop()
        placeholderView?.cancelAutoRestart()
        attachingSpinner?.stopAnimation(nil)
    }
}

@MainActor
final class AgentStreamPlaceholderNSView: NativeSurfaceView {
    private let iconView = NSImageView(frame: .zero)
    private let titleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.list, weight: .semibold), color: NativePanePalette.text, lines: 1)
    private let spinner = NSProgressIndicator(frame: .zero)
    private let restartButton = NSButton(title: "", target: nil, action: nil)
    private let subtitleLabel = NativeLabel.make(font: .systemFont(ofSize: MacType.list), color: NSColor(AppTheme.mutedText), lines: 0)
    private let commandField = NativeSelectableTextView()
    private let attachField = NativeSelectableTextView()
    private var toolBanner: NativeAgentToolBannerView?
    private var currentCommandText = ""
    private var currentAttachText = ""
    private var currentToolID: String?
    private var currentTools: AgentTools?

    private var restartAction: (() -> Void)?
    private var lastHostIdentity: String?
    private var autoRestartTask: Task<Void, Never>?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = NSColor(AppTheme.canvas)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = NSColor(AppTheme.mutedText)
        addSubview(iconView)

        titleLabel.alignment = NSTextAlignment.center
        addSubview(titleLabel)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)

        restartButton.bezelStyle = .rounded
        restartButton.keyEquivalent = "\r"
        restartButton.target = self
        restartButton.action = #selector(handleRestart)
        addSubview(restartButton)

        subtitleLabel.alignment = NSTextAlignment.center
        addSubview(subtitleLabel)

        addSubview(commandField)
        addSubview(attachField)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func handleRestart() {
        restartAction?()
    }

    func cancelAutoRestart() {
        autoRestartTask?.cancel()
        autoRestartTask = nil
    }

    private static func agentLabel(for session: Session) -> String {
        switch session.streamProgram {
        case "codex": "Codex"
        case "opencode": "OpenCode"
        case "deepseek": "DeepSeek"
        case "kimi": "Kimi Code"
        case "minimax": "MiniMax Code"
        case "grok": "Grok Build"
        case "antigravity": "Antigravity"
        case "claude": "Claude"
        case "texo-agent": "Texo Agent"
        default: "agent"
        }
    }

    func apply(session: Session, model: WorkspaceModel, isRestarting: Bool) {
        let isDead = session.isDead && !session.archived
        let label = Self.agentLabel(for: session)

        if isDead {
            iconView.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: MacIcon.empty, weight: .light))
            titleLabel.stringValue = L10n.tr("This session's process is gone")
            commandField.isHidden = true
            attachField.isHidden = true
            currentCommandText = ""
            currentAttachText = ""

            if isRestarting {
                spinner.isHidden = false
                spinner.startAnimation(nil)
                restartButton.isHidden = true
                subtitleLabel.stringValue = L10n.tr("Restoring the %@ conversation…", label)
            } else {
                spinner.stopAnimation(nil)
                spinner.isHidden = true
                restartButton.isHidden = false
                restartButton.title = L10n.tr("Restore the %@ conversation", label)
                restartAction = { [weak model] in
                    Task { await model?.restart(session) }
                }
                subtitleLabel.stringValue = L10n.tr("It reopens in the original directory and resumes the last conversation.")
            }

            if let tool = session.agentTool {
                let tools = AgentTools.forRemote(session.origin?.name)
                currentToolID = tool
                currentTools = tools
                let banner = toolBanner ?? {
                    let b = NativeAgentToolBannerView(frame: .zero)
                    b.onHeightChanged = { [weak self] in self?.needsLayout = true }
                    addSubview(b)
                    return b
                }()
                toolBanner = banner
                _ = banner.configure(
                    toolID: tool,
                    style: AgentPaneStyle.current,
                    afterInstall: "Click Reconnect above to continue",
                    attached: false,
                    tools: tools,
                    width: max(80, min(520, bounds.width > 64 ? bounds.width - 64 : 460))
                )
            } else {
                currentToolID = nil
                currentTools = nil
                toolBanner?.removeFromSuperview()
                toolBanner = nil
            }
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            restartButton.isHidden = true
            currentToolID = nil
            currentTools = nil
            toolBanner?.removeFromSuperview()
            toolBanner = nil

            iconView.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: MacIcon.empty, weight: .light))
            titleLabel.stringValue = L10n.tr("This is an event-stream agent session")
            subtitleLabel.stringValue = L10n.tr("It runs and reports status — this version just has no conversation panel yet.")

            var cmdText = ""
            if case let .agentStream(cmd, _, _, _) = session.kind {
                cmdText = cmd.joined(separator: " ")
            }
            currentCommandText = cmdText
            commandField.isHidden = cmdText.isEmpty
            currentAttachText = L10n.tr("View the event stream: texo attach %@", session.id)
            attachField.isHidden = false
        }

        let identity = String(describing: session.hostIdentity)
        if lastHostIdentity != identity {
            lastHostIdentity = identity
            autoRestartTask?.cancel()
            if isDead {
                autoRestartTask = Task { @MainActor [weak model] in
                    await model?.autoRestartStream(session)
                }
            }
        }

        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > 64, h > 64 else { return }
        let maxW = max(80, w - 64)
        let muted = NSColor(AppTheme.mutedText)

        var items: [(NSView, NSSize)] = []
        items.append((iconView, NSSize(width: 36, height: 34)))

        titleLabel.sizeToFit()
        items.append((titleLabel, NSSize(width: min(maxW, ceil(titleLabel.frame.width) + 4), height: ceil(titleLabel.frame.height))))

        if !spinner.isHidden {
            items.append((spinner, NSSize(width: 16, height: 16)))
        }
        if !restartButton.isHidden {
            restartButton.sizeToFit()
            items.append((restartButton, NSSize(width: ceil(restartButton.frame.width), height: ceil(restartButton.frame.height))))
        }

        let subSize = subtitleLabel.sizeThatFits(NSSize(width: min(520, maxW), height: CGFloat.greatestFiniteMagnitude))
        items.append((subtitleLabel, NSSize(width: min(520, maxW), height: ceil(subSize.height))))

        if !commandField.isHidden, !currentCommandText.isEmpty {
            let csz = commandField.configure(
                text: currentCommandText,
                size: 11,
                mono: true,
                color: muted,
                alignment: NSTextAlignment.center,
                width: min(560, maxW)
            )
            items.append((commandField, NSSize(width: min(560, maxW), height: csz.height)))
        }
        if !attachField.isHidden, !currentAttachText.isEmpty {
            let asz = attachField.configure(
                text: currentAttachText,
                size: 11,
                mono: true,
                color: muted,
                alignment: NSTextAlignment.center,
                width: min(560, maxW)
            )
            items.append((attachField, NSSize(width: min(560, maxW), height: asz.height)))
        }
        if let banner = toolBanner, let tool = currentToolID, let tools = currentTools {
            let bw = min(520, maxW)
            let bh = banner.configure(
                toolID: tool,
                style: AgentPaneStyle.current,
                afterInstall: "Click Reconnect above to continue",
                attached: false,
                tools: tools,
                width: bw
            )
            if bh > 0 {
                items.append((banner, NSSize(width: bw, height: bh)))
            }
        }

        let spacing: CGFloat = 12
        let totalH = items.reduce(CGFloat(0)) { $0 + $1.1.height } + CGFloat(max(0, items.count - 1)) * spacing
        var y = max(32, floor((h - totalH) * 0.5))
        for (view, size) in items {
            let x = floor((w - size.width) * 0.5)
            view.frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            y += size.height + spacing
        }
    }
}

struct DiffChip: View {
    let path: String
    let close: () -> Void

    var body: some View {
        HStack(spacing: DesignTokens.Space.small) {
            (Text(directory).foregroundStyle(AppTheme.mutedText)
                + Text(name).foregroundStyle(AppTheme.text))
                .font(.system(size: MacType.caption, weight: .medium))
                .lineLimit(1)
                .truncationMode(.head)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: MacIcon.small, weight: .semibold))
                    .foregroundStyle(AppTheme.mutedText)
            }
            .buttonStyle(.plain)
            .help("Go to this session (⌘1)")
        }
        .padding(.horizontal, DesignTokens.Space.small)
        .frame(height: 26)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.medium))
        .overlay { RoundedRectangle(cornerRadius: MacRadius.medium).stroke(AppTheme.hairline, lineWidth: 1) }
        .help(path)
    }

    private var directory: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir.isEmpty ? "" : dir + "/"
    }

    private var name: String { (path as NSString).lastPathComponent }
}



///
///
struct WebDeckSnapshot: Equatable {
    struct Entry: Equatable {
        let sessionID: String
        let pane: WebPane
        let column: WorkspaceModel.PaneColumn?
        let profileName: String?
        let engineLabel: String?
        let isFocused: Bool

        static func == (a: Entry, b: Entry) -> Bool {
            a.sessionID == b.sessionID && a.pane === b.pane && a.column == b.column
                && a.profileName == b.profileName && a.engineLabel == b.engineLabel
                && a.isFocused == b.isFocused
        }
    }

    var entries: [Entry]
    var focusRequests: Int
}

struct TerminalDeckSnapshot: Equatable {
    struct Entry: Equatable {
        let sessionID: String
        let session: Session
        let pane: TerminalPane
        let column: WorkspaceModel.PaneColumn?
        let isFocused: Bool
        let isRestarting: Bool
        let restoresAgent: AgentTool?
        var hasLoopBanner: Bool = false
        var hasTaskBanner: Bool = false
        var inspectorSessionID: String = ""
        var supportsInspector: Bool = false

        static func == (a: Entry, b: Entry) -> Bool {
            a.sessionID == b.sessionID && a.session == b.session && a.pane === b.pane && a.column == b.column
                && a.isFocused == b.isFocused && a.isRestarting == b.isRestarting
                && a.restoresAgent == b.restoresAgent
                && a.session.isShellSession == b.session.isShellSession
                && a.hasLoopBanner == b.hasLoopBanner
                && a.hasTaskBanner == b.hasTaskBanner
                && a.inspectorSessionID == b.inspectorSessionID
                && a.supportsInspector == b.supportsInspector
        }
    }

    var entries: [Entry]
    var focusRequests: Int
}

struct AgentDeckSnapshot: Equatable {
    struct Entry: Equatable {
        let sessionID: String
        let stream: AgentStreamModel
        let column: WorkspaceModel.PaneColumn?
        var hasLoopBanner: Bool = false
        var hasTaskBanner: Bool = false

        static func == (a: Entry, b: Entry) -> Bool {
            a.sessionID == b.sessionID && a.stream === b.stream && a.column == b.column
                && a.hasLoopBanner == b.hasLoopBanner
                && a.hasTaskBanner == b.hasTaskBanner
        }
    }

    var entries: [Entry]
}



///
struct SidebarSplitWidth: NSViewRepresentable {
    static let minimum = SidebarSplitWidthMetrics.minimum
    static let initial = SidebarSplitWidthMetrics.initial
    static let maximum = SidebarSplitWidthMetrics.maximum

    final class Probe: NSView {
        private let controller: SidebarSplitWidthController

        init(controller: SidebarSplitWidthController = SidebarSplitWidthController()) {
            self.controller = controller
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else {
                controller.detach()
                return
            }
            DispatchQueue.main.async { [weak self] in self?.attachIfReady() }
        }

        override func layout() {
            super.layout()
            attachIfReady()
        }

        func detach() {
            controller.detach()
        }

        private func attachIfReady() {
            guard window != nil else { return }
            var view: NSView? = superview
            while let current = view, !(current is NSSplitView) { view = current.superview }
            guard let split = view as? NSSplitView else { return }
            controller.attachIfReady(to: split)
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {}
    static func dismantleNSView(_ nsView: Probe, coordinator: ()) { nsView.detach() }
}
