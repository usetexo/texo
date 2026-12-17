import AppKit
import TexoCore
import SwiftUI

///
///
///
///
///
///
///
@MainActor
final class Omnibar: ObservableObject {
    let folder: String?
    @Published private(set) var remote: String?

    enum Creation: Hashable {
        case web
        case program(WorkspaceModel.NewSessionProgram)
        case openFolder
        case openTextFile
        case group

        var tui: Creation? {
            guard case let .program(program) = self, let partner = program.tuiPartner else { return nil }
            return .program(partner)
        }

        var name: String {
            switch self {
            case .web: "Web"
            case let .program(program): program.creationLabel
            case .openFolder: "Open Project…"
            case .openTextFile: "Open Text or Markdown File…"
            case .group: "New Empty Group"
            }
        }

        var icon: MenuIcon {
            switch self {
            case .web: .web
            case let .program(program): program.icon
            case .openFolder: .folder
            case .openTextFile: .textFile
            case .group: .group
            }
        }

        func matches(_ query: String) -> Bool {
            if name.localizedCaseInsensitiveContains(query) { return true }
            if self == .openFolder {
                let lower = query.lowercased()
                if ["项目", "project", "xm", "文件夹", "folder", "目录", "directory"].contains(where: { lower.contains($0) || $0.hasPrefix(lower) && lower.count >= 2 }) {
                    return true
                }
            }
            if self == .openTextFile {
                let lower = query.lowercased()
                return lower == "md" || lower == "txt" || lower == ".md" || lower == ".txt"
            }
            return false
        }
    }

    struct Machine {
        var remote: String?
        var label: String
        var home: String
        var directory: String
        var allowsWeb = true
        var isAvailable = true
        var status: String? = nil
    }

    @Published var creation: Creation { didSet {
        resetSelection()
        if case .program = creation, case .web = oldValue { warmIsolation() }
    } }
    @Published private(set) var queryFocusRequests = 0
    @Published private var directories: [String: String] = [:]
    @Published var useIsolation = false { didSet { warmIsolation() } }
    @Published var isolationMode: IsolationMode = .cow { didSet { warmIsolation() } }
    var editingDirectory = false { didSet { if oldValue && !editingDirectory { warmIsolation() } } }

    private func warmIsolation() {
        guard useIsolation, isolationMode == .cow, showsDirectory, directoryIsValid,
              let path = normalizedDirectory, path != machine.home else { return }
        context.warmIsolation?(path, remote)
    }
    var machines: [Machine] { context.machines }
    var programs: [[WorkspaceModel.NewSessionProgram]] {
        WorkspaceModel.NewSessionProgram.menuGroups(order: context.settings.agentOrder).map { group in
            group.filter { !missing.contains($0) } + group.filter { missing.contains($0) }
        }
    }

    ///
    @Published private(set) var missing: Set<WorkspaceModel.NewSessionProgram> = []

    private func refreshMissing() {
        let all = WorkspaceModel.NewSessionProgram.menuGroups().flatMap { $0 }
        let found = Set(all.filter { program in
            guard let tool = AgentToolStatus.requiredForLaunch(command: program.command(), stream: program.streamsEvents)
            else { return false }
            return context.toolInstalled(tool, remote) == false
        })
        if found != missing { missing = found }
    }

    func isMissing(_ creation: Creation) -> Bool {
        guard case let .program(program) = creation else { return false }
        return missing.contains(program)
    }
    struct CreationGroup: Identifiable {
        let title: String
        let choices: [Creation]
        var id: String { title }
    }

    var creationGroups: [CreationGroup] {
        let groups = programs
        if context.agentsOnly {
            return [CreationGroup(title: "Agent", choices: groups[0].map(Creation.program)),
                    CreationGroup(title: "Agent TUI", choices: groups[1].map(Creation.program))]
        }
        return [
            CreationGroup(title: "Agent", choices: groups[0].map(Creation.program)),
            CreationGroup(title: "Agent TUI", choices: groups[1].map(Creation.program)),
            CreationGroup(title: "Terminals and Web", choices: groups[2].map(Creation.program) + [.web, .openFolder, .openTextFile]),
        ]
    }
    var creationChoices: [Creation] { creationGroups.flatMap(\.choices) + (context.agentsOnly ? [] : [.group]) }
    private func visibleChoices(matching text: String) -> [Creation] {
        let matches = creationChoices.filter {
            text.isEmpty ? ($0 != .group || creation == .group) : $0.matches(text)
        }
        let paired = Set(matches.compactMap(\.tui))
        return matches.filter { !paired.contains($0) }
    }

    @Published private(set) var shiftDown = false
    func setShiftDown(_ down: Bool) {
        if down != shiftDown { shiftDown = down }
    }

    var selectedTUI: Creation? {
        guard case let .create(choice) = selectedRow else { return nil }
        return choice.tui
    }
    var prefersTUI: Bool { !isSearching && selectedTUI == creation }

    private var machine: Machine {
        machines.first { $0.remote == remote }
            ?? Machine(remote: remote, label: remote ?? "This Mac", home: "", directory: "", isAvailable: remote == nil)
    }
    var directory: String {
        get { directories[remote ?? ""] ?? machine.directory }
        set { directories[remote ?? ""] = newValue }
    }
    var hasDirectoryOverride: Bool { directories[remote ?? ""] != nil }
    func resetDirectory() { directories.removeValue(forKey: remote ?? "") }
    func selectMachine(_ remote: String?) {
        guard machines.contains(where: { $0.remote == remote && $0.isAvailable }) else { return }
        self.remote = remote
        refreshMissing()
        if case .program = creation, let remembered = context.rememberedProgram(remote),
           creation != .program(remembered) {
            creation = .program(remembered)
        }
        warmIsolation()
        resetSelection()
    }
    var normalizedDirectory: String? {
        let value = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return nil }
        if value == "~" { return machine.home.isEmpty ? nil : machine.home }
        if value.hasPrefix("~/"), !machine.home.isEmpty {
            return (machine.home as NSString).appendingPathComponent(String(value.dropFirst(2)))
        }
        return value
    }
    var directoryIsValid: Bool {
        directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || normalizedDirectory?.hasPrefix("/") == true
    }
    var showsDirectory: Bool {
        if case .program = creation { return true }
        return false
    }
    var machineName: String { machine.label }
    var machineIsAvailable: Bool { machine.isAvailable }
    var locationName: String { context.locationName }
    var restorable: Int { context.restorable }
    var canOpenWeb: Bool { !context.agentsOnly && machine.isAvailable && machine.allowsWeb }
    var webUnavailableReason: String {
        machine.isAvailable ? "Remote web pages require signing in to the same account to connect" : "This machine is not connected yet; connect it in Settings first"
    }

    enum Row: Identifiable, Equatable {
        case open(url: String, display: String)
        case switchTo(Session)
        case create(Creation)
        case go(Destination)

        var id: String {
            switch self {
            case let .open(url, _): "open:\(url)"
            case let .switchTo(session): "session:\(session.id)"
            case let .create(creation): "create:\(creation.name)"
            case let .go(destination): "go:\(destination.rawValue)"
            }
        }
    }

    enum Destination: String, CaseIterable, Equatable {
        case inbox, scheduledTasks, fleet, controlPlane, restore, settings, newDocument, browseFolder

        func title(restorable: Int) -> String {
            switch self {
            case .inbox: "Waiting on Me"
            case .scheduledTasks: "Scheduled Tasks"
            case .fleet: "Machines and Quotas"
            case .controlPlane: "Tasks and Approvals"
            case .restore: "接回 \(restorable) 段已结束的对话"
            case .settings: "Settings…"
            case .newDocument: "New Markdown Document"
            case .browseFolder: "Browse Folder…"
            }
        }

        var icon: String {
            switch self {
            case .inbox: "tray"
            case .scheduledTasks: "clock"
            case .fleet: "server.rack"
            case .controlPlane: "checklist"
            case .restore: "arrow.clockwise"
            case .settings: "gearshape"
            case .newDocument: "doc.richtext"
            case .browseFolder: "folder"
            }
        }

        var shortcut: String? {
            switch self {
            case .inbox: "⌘J"
            case .settings: "⌘,"
            case .newDocument: "⌥⌘N"
            default: nil
            }
        }

        private var keywords: [String] {
            switch self {
            case .inbox: ["等我的", "dwd", "inbox", "attention", "待办"]
            case .scheduledTasks: ["定时任务", "dsrw", "schedule", "cron", "loop"]
            case .fleet: ["机器与额度", "jqyed", "额度", "机器", "quota", "fleet", "machines"]
            case .controlPlane: ["任务与审批", "rwysp", "审批", "approvals", "tasks"]
            case .restore: ["接回", "jh", "restore", "恢复", "重开"]
            case .settings: ["设置", "sz", "settings", "preferences"]
            case .newDocument: ["新建文档", "文档", "xjwd", "wd", "markdown", "md", "note", "document", "笔记"]
            case .browseFolder: ["浏览文件夹", "文件夹", "llwjj", "wjj", "folder", "browse", "目录", "浏览"]
            }
        }

        func matches(_ text: String, edition: BuildEdition = .current) -> Bool {
            guard self != .controlPlane || edition.showsTasksAndApprovals else { return false }
            let needle = text.lowercased()
            return keywords.contains { $0.lowercased().hasPrefix(needle) || ($0.count > 2 && $0.lowercased().contains(needle)) }
        }
    }

    enum Action: Equatable {
        case open(url: String, profile: ProfilePick)
        case switchTo(session: String)
        case create(program: WorkspaceModel.NewSessionProgram, cwd: String?)
        case openFolder
        case openTextFile
        case group
        case go(Destination)
    }

    ///
    /// See [`Layout.declaredWebProfile(of:)`].
    enum ProfilePick: Hashable {
        case inherit
        case explicit(String?)
    }

    ///
    ///
    struct Context {
        var sessions: [Session] = []
        var machines: [Machine] = [Machine(
            remote: nil, label: "This Mac", home: FileManager.default.homeDirectoryForCurrentUser.path,
            directory: FileManager.default.homeDirectoryForCurrentUser.path
        )]
        var locationName = "Current Workspace"
        var settings = AppSettings()
        var inherited: String?
        var favicon: (Session) -> FaviconStore.Icon? = { _ in nil }
        var warmIsolation: ((String, String?) -> Void)?
        var agentsOnly = false
        var restorable = 0
        var toolInstalled: @MainActor (String, String?) -> Bool? = { _, _ in nil }
        var rememberedProgram: @MainActor (String?) -> WorkspaceModel.NewSessionProgram? = { _ in nil }
    }

    @Published var query = "" { didSet { resetSelection() } }
    @Published private(set) var index = 0
    @Published private(set) var rows: [Row] = []
    @Published var profile: ProfilePick = .inherit

    private let context: Context

    init(context: Context, folder: String?, remote: String? = nil,
         creation: Creation = .web, prefill: Bool = true) {
        self.context = context
        self.folder = folder
        self.remote = remote
        self.creation = creation
        self.isolationMode = context.settings.isolationMode
        let initialMachine = context.machines.first { $0.remote == remote }
        let initialDir = (initialMachine?.directory ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let initialHome = (initialMachine?.home ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasBoundDir = !initialDir.isEmpty && initialDir != initialHome && initialDir != "~"
        self.useIsolation = context.settings.isolateNewSessionsByDefault && hasBoundDir
        refreshMissing()
        warmIsolation()
        if prefill, creation == .web, let home = context.settings.newTabURL {
            query = WebAddress.forDisplay(home)
        }
        resetSelection()
    }

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var selectedRow: Row? { rows.indices.contains(index) ? rows[index] : nil }

    private func resetSelection() {
        let projected = makeRows()
        if projected != rows { rows = projected }
        if !isSearching {
            index = creation == .web ? -1 : (rows.firstIndex { row in
                guard case let .create(choice) = row else { return false }
                return choice == creation || choice.tui == creation
            } ?? 0)
        } else {
            index = 0
        }
    }

    func beginWebEntry() {
        creation = .web
        queryFocusRequests += 1
    }


    private static let matchLimit = 6

    private func makeRows() -> [Row] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let choices = visibleChoices(matching: text).map(Row.create)
        guard !text.isEmpty else { return choices }
        let found = matched(text).map(Row.switchTo)
        let places = context.agentsOnly ? [] : Destination.allCases.filter {
            ($0 != .restore || context.restorable > 0) && $0.matches(text)
        }.map(Row.go)
        if Self.looksLikeAddress(text), canOpenWeb {
            return [.open(url: WebAddress.normalize(text), display: text)] + found + choices + places
        }
        if !choices.isEmpty { return choices + places + found }
        return places + found + (canOpenWeb ? [.open(url: WebAddress.normalize(text), display: text)] : [])
    }

    ///
    private func matched(_ text: String) -> [Session] {
        let needle = text.lowercased()
        let candidates = context.sessions.filter { !$0.archived }
        return candidates
            .compactMap { session -> (Session, Int)? in
                let name = session.displayName.lowercased()
                let url = session.url?.lowercased() ?? ""
                if name.hasPrefix(needle) { return (session, 0) }
                if name.contains(needle) { return (session, 1) }
                if url.contains(needle) { return (session, 2) }
                return nil
            }
            .sorted { ($0.1, $1.0.createdAt) < ($1.1, $0.0.createdAt) }
            .prefix(Self.matchLimit)
            .map(\.0)
    }

    ///
    static func looksLikeAddress(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return false }
        if text.contains("://") { return true }
        let authority = text.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
        let host = authority.split(separator: ":").first.map(String.init) ?? String(authority)
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        let port = authority.split(separator: ":", maxSplits: 1).dropFirst().first
        if let port, !port.isEmpty, port.allSatisfy(\.isNumber) { return true }
        if let dot = host.lastIndex(of: "."),
           dot > host.startIndex, host.index(after: dot) < host.endIndex { return true }
        return text.contains("/")
    }


    func move(_ delta: Int) {
        let count = rows.count
        guard count > 0 else { index = 0; return }
        index = min(max(index + delta, 0), count - 1)
    }

    func highlight(_ position: Int) {
        guard rows.indices.contains(position) else { return }
        index = position
    }

    func run(useTUI: Bool = false) -> Action? {
        if (useTUI || prefersTUI), let tui = selectedTUI { return action(for: tui) }
        if editingDirectory && showsDirectory {
            if case let .create(choice) = selectedRow { return action(for: choice) }
            return action(for: creation)
        }
        guard let row = selectedRow else { return nil }
        switch row {
        case let .open(url, _): return .open(url: url, profile: profile)
        case let .switchTo(session): return .switchTo(session: session.id)
        case let .create(creation): return action(for: creation)
        case let .go(destination): return .go(destination)
        }
    }

    func action(for creation: Creation) -> Action? {
        guard creationChoices.contains(creation) else { return nil }
        switch creation {
        case let .program(program):
            guard machine.isAvailable, directoryIsValid else { return nil }
            return .create(program: program, cwd: normalizedDirectory)
        case .openFolder: return .openFolder
        case .openTextFile: return .openTextFile
        case .group: return .group
        case .web: return nil  // Focus the address field first. Create the page once the user confirms the address.
        }
    }


    var profileName: String { context.settings.webProfileName(token: resolvedToken) }

    var profileColorIndex: Int { WebProfile.paletteIndex(token: resolvedToken) }

    var resolvedToken: String? {
        switch profile {
        case .inherit: return context.inherited
        case let .explicit(token): return token
        }
    }

    var availableProfiles: [WebProfile] { context.settings.webProfiles }
    var hasProfiles: Bool { !availableProfiles.isEmpty }

    func favicon(for session: Session) -> FaviconStore.Icon? { context.favicon(session) }

    var inheritedName: String { context.settings.webProfileName(token: context.inherited) }
}


///
///
///
/// See `windowDidResignKey`.
final class OmnibarPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    ///
    var onKey: ((Key) -> Void)?
    var editingDirectory: (() -> Bool)?

    var onShift: ((Bool) -> Void)?
    enum Key { case up, down, run, runTUI, cancel }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .flagsChanged { onShift?(event.modifierFlags.contains(.shift)) }
        if event.type == .keyDown, let key = Self.key(for: event),
           (firstResponder as? NSTextView)?.hasMarkedText() != true,
           !((key == .up || key == .down) && editingDirectory?() == true) {
            onKey?(key)
            return
        }
        super.sendEvent(event)
    }

    private static func key(for event: NSEvent) -> Key? {
        guard !event.modifierFlags.contains(.command) else { return nil }
        switch event.keyCode {
        case 126: return .up
        case 125: return .down
        case 36, 76: return event.modifierFlags.contains(.shift) ? .runTUI : .run  // Return and keypad Enter
        case 53: return .cancel
        default: return nil
        }
    }
}

///
@MainActor
final class OmnibarController: NSObject, NSWindowDelegate {
    private var panel: OmnibarPanel?
    private var state: Omnibar?
    private weak var model: WorkspaceModel?
    private var destination: WorkspaceModel.SessionCreationDestination?
    private var presentationRequest: UUID?

    var window: NSWindow? { panel }
    var current: Omnibar? { state }

    func show(
        model: WorkspaceModel, in folder: String?, on remote: String? = nil,
        at destination: WorkspaceModel.SessionCreationDestination? = nil,
        creation: Omnibar.Creation = .web, palette: Bool = false
    ) {
        dismiss()
        let destination = destination ?? model.creationDestination(in: folder)
        guard let window = destination.window else { return }
        let parent = model.windowCoordinator.host(for: window).window ?? Self.host()
        let hadParent = parent != nil
        let id = UUID()
        presentationRequest = id
        // Window creation and focus can synchronously contact AppKit services.
        // Return from the SwiftUI/menu event before building the hosting tree.
        RunLoop.main.perform(inModes: [.default]) { [weak self, weak model, weak parent] in
            MainActor.assumeIsolated {
                guard let self, self.presentationRequest == id, let model else { return }
                guard !hadParent || parent?.isVisible == true else {
                    self.presentationRequest = nil
                    return
                }
                self.present(model: model, folder: folder, remote: remote,
                             destination: destination, creation: creation, palette: palette,
                             parent: parent, request: id)
            }
        }
    }

    private func present(
        model: WorkspaceModel, folder: String?, remote: String?,
        destination: WorkspaceModel.SessionCreationDestination, creation: Omnibar.Creation,
        palette: Bool = false, parent: NSWindow?, request: UUID
    ) {
        guard let window = destination.window else { return }
        let workspace = model.workspaces[destination.workspace]
        let localHome = FileManager.default.homeDirectoryForCurrentUser.path
        let machines = [Omnibar.Machine(
            remote: nil, label: "This Mac", home: localHome,
            directory: workspace?.resolvedCwd(of: destination.folder) ?? localHome
        )] + model.remotes.filter { !$0.isSelf }.map { remote in
            let status: String?
            switch remote.state {
            case .up: status = nil
            case .down: status = "Not Connected"
            case .connecting: status = "Connecting"
            case .failed: status = "Connection Failed"
            }
            return Omnibar.Machine(
                remote: remote.name, label: model.remoteLabel(remote.name), home: remote.home ?? "",
                directory: workspace?.resolvedCwd(of: destination.folder, on: remote.name) ?? remote.home ?? "",
                allowsWeb: remote.isRelay, isAvailable: remote.state.isUp, status: status
            )
        }
        let state = Omnibar(
            context: Omnibar.Context(
                sessions: model.sessions(in: window),
                machines: machines,
                locationName: [workspace?.name, destination.folder.flatMap {
                    workspace?.layout.folder($0)?.name
                } ?? "Scratch"].compactMap { $0 }.joined(separator: " / "),
                settings: model.settings,
                inherited: model.workspaces[destination.workspace]?.resolvedWebProfile(of: destination.folder),
                favicon: { [weak model] session in
                    model?.favicons.icon(forSession: session.id, page: session.url)
                }, warmIsolation: { [weak model] path, remote in
                    model?.warmIsolatedWorkspace(source: path, on: remote)
                }, agentsOnly: destination.parentSession != nil,
                restorable: model.restorableAgentSessionCount,
                toolInstalled: { tool, remote in AgentTools.forRemote(remote).statuses[tool]?.installed },
                rememberedProgram: NewSessionMemory.program(on:)
            ),
            folder: destination.folder, remote: remote, creation: creation, prefill: !palette
        )
        let panel = OmnibarPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.onKey = { [weak self] key in self?.handle(key) }
        panel.onShift = { [weak state] in state?.setShiftDown($0) }
        panel.editingDirectory = { [weak state] in state?.editingDirectory == true }

        panel.contentView = NSHostingView(rootView: OmnibarView(
            state: state,
            onRun: { [weak self] in self?.handle(.run) },
            onDismiss: { [weak self] in self?.dismiss() },
            onCreate: { [weak self] in self?.create($0) },
            onCreateGroupFromDirectory: { [weak self] in
                guard let self, let destination = self.destination, let model = self.model else { return }
                let remote = self.state?.remote
                self.dismiss()
                let root = model.creationDestination(in: nil, window: destination.window)
                if let remote { model.openRemoteProject(on: remote, at: root) }
                else { model.openProject(at: root) }
            }
        ))

        guard presentationRequest == request else { panel.delegate = nil; return }
        guard parent == nil || parent?.isVisible == true else {
            presentationRequest = nil
            panel.delegate = nil
            return
        }
        presentationRequest = nil
        self.destination = destination
        self.state = state
        self.model = model
        self.panel = panel
        place(panel, over: parent)
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        presentationRequest = nil
        destination = nil
        guard let panel else { return }
        self.panel = nil
        state = nil
        panel.delegate = nil
        let parent = panel.parent
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        //
        parent?.makeKeyAndOrderFront(nil)
    }

    func handle(_ key: OmnibarPanel.Key) {
        guard let state else { return }
        switch key {
        case .up: state.move(-1)
        case .down: state.move(1)
        case .cancel: dismiss()
        case .run, .runTUI:
            if state.selectedRow == .create(.web), !state.editingDirectory {
                state.beginWebEntry()
                return
            }
            guard let action = state.run(useTUI: key == .runTUI) else { return }
            let destination = self.destination
            dismiss()
            if let destination { perform(action, from: state, at: destination) }
        }
    }

    func create(_ creation: Omnibar.Creation) {
        guard let state else { return }
        if creation == .web { state.beginWebEntry(); return }
        guard let destination, let action = state.action(for: creation) else { return }
        dismiss()
        perform(action, from: state, at: destination)
    }

    private func perform(
        _ action: Omnibar.Action, from state: Omnibar,
        at destination: WorkspaceModel.SessionCreationDestination
    ) {
        guard let model else { return }
        switch action {
        case let .open(url, profile):
            switch profile {
            case .inherit:
                Task {
                    await model.newWebSession(url: url, in: state.folder, on: state.remote, at: destination)
                }
            case let .explicit(token):
                Task {
                    await model.newWebSession(url: url, in: state.folder, profile: .some(token),
                                              on: state.remote, at: destination)
                }
            }
        case let .create(program, cwd):
            NewSessionMemory.remember(program, on: state.remote)
            let isolateSession = state.useIsolation
            let mode = state.isolationMode
            Task {
                await model.newSession(in: destination.folder, program: program, cwd: cwd,
                                       on: state.remote, at: destination,
                                       isolate: isolateSession, isolationMode: mode)
            }
        case .openFolder:
            let root = model.creationDestination(in: nil, window: destination.window)
            if let remote = state.remote { model.openRemoteProject(on: remote, at: root) }
            else { model.openProject(at: root) }
        case .openTextFile:
            let initialDirectory = (state.remote == nil && state.directoryIsValid ? state.normalizedDirectory : nil)
                ?? model.workspaces[destination.workspace]?.resolvedCwd(of: destination.folder)
            Task { @MainActor in
                model.openTextFileAsTab(in: destination.folder, directory: initialDirectory)
            }
        case .group:
            guard let window = destination.window else { return }
            model.activate(window)
            model.newFolder(under: destination.folder)
        case let .go(place):
            model.go(to: place, from: destination.window)
        case let .switchTo(id):
            guard let session = model.session(withID: id) else { return }
            guard let window = destination.window else { return }
            model.open(session, in: window)
            model.scrollTarget = DragPayload.session(id).text
        }
    }


    static let size: NSSize = {
        let margin = OmnibarView.shadowMargin
        return NSSize(width: OmnibarView.cardWidth + margin.leading + margin.trailing,
                      height: OmnibarView.cardMaxHeight + margin.top + margin.bottom)
    }()
    ///
    private static func host() -> NSWindow? {
        if let main = NSApp.mainWindow, !(main is NSPanel) { return main }
        if let key = NSApp.keyWindow, !(key is NSPanel) { return key }
        return NSApp.windows.first { $0.isVisible && !($0 is NSPanel) }
    }

    private func place(_ panel: OmnibarPanel, over parent: NSWindow?) {
        guard let parent else {
            panel.center()
            return
        }
        let frame = parent.frame
        let screen = parent.screen?.visibleFrame
        let width = min(Self.size.width, max(352, frame.width - 16), screen.map { $0.width - 16 } ?? Self.size.width)
        let height = min(Self.size.height, max(356, frame.height - 32), screen.map { $0.height - 32 } ?? Self.size.height)
        panel.setContentSize(NSSize(width: width, height: height))
        var origin = NSPoint(x: frame.midX - width / 2, y: frame.midY - height / 2 + 10)
        if let screen {
            origin.x = min(max(origin.x, screen.minX + 8), screen.maxX - width - 8)
            origin.y = min(max(origin.y, screen.minY + 8), screen.maxY - height - 8)
        }
        panel.setFrameOrigin(origin)
        parent.addChildWindow(panel, ordered: .above)
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === panel else { return }
        dismiss()
    }
}


struct OmnibarView: View {
    @ObservedObject var state: Omnibar
    var onRun: () -> Void
    var onDismiss: () -> Void
    var onCreate: (Omnibar.Creation) -> Void = { _ in }
    var onCreateGroupFromDirectory: () -> Void = {}

    @FocusState private var focused: Bool
    @FocusState private var directoryFocused: Bool
    @State private var hovered: String?
    @State private var hoveredMachine: String?
    @State private var isolationAnchor = MenuAnchor()
    @State private var groupAnchor = MenuAnchor()
    @State private var profileAnchor = MenuAnchor()

    private static let rowHeight: CGFloat = 36
    private static let corner: CGFloat = 14

    static let cardWidth: CGFloat = 752
    static let cardMaxHeight: CGFloat = 600
    static let shadowMargin = EdgeInsets(top: 28, leading: 40, bottom: 52, trailing: 40)

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                Color.clear.contentShape(Rectangle()).onTapGesture { onDismiss() }
                let margin = Self.shadowMargin
                let width = max(0, min(Self.cardWidth, geometry.size.width - margin.leading - margin.trailing))
                card
                    .frame(width: width,
                           height: max(0, min(width >= 692 ? 564 : Self.cardMaxHeight,
                                              geometry.size.height - margin.top - margin.bottom)))
                    .padding(.top, margin.top)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private var card: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                field
                hairline
                HStack(spacing: 0) {
                    machineSidebar.frame(width: geometry.size.width < 560 ? 136 : 156)
                    Rectangle().fill(AppTheme.hairline).frame(width: 1)
                    mainContent
                }
                hairline
                footer
            }
        }
        .modifier(OmnibarCardChrome(corner: Self.corner))
    }

    private var hairline: some View {
        Rectangle().fill(AppTheme.hairline).frame(height: 1)
    }

    private var field: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: MacType.body, weight: .regular))
                .foregroundStyle(AppTheme.mutedText)
            TextField("Search agents, tabs, or enter a URL", text: $state.query)
                .textFieldStyle(.plain)
                .font(.system(size: MacType.body))
                .foregroundStyle(AppTheme.text)
                .focused($focused)
                .asciiKeyboard(whenFocused: focused)
                .accessibilityLabel("Search agents, tabs, or enter a URL")
                .onAppear { DispatchQueue.main.async { focused = true } }
                .onChange(of: state.queryFocusRequests) { _, _ in focused = true }
            if state.remote == nil && state.hasProfiles
                && (state.creation == .web || Omnibar.looksLikeAddress(state.query)) { profileMenu }
            Button(action: onDismiss) {
                Text("esc").font(.system(size: MacType.footnote))
                    .foregroundStyle(AppTheme.mutedText)
                    .padding(.horizontal, DesignTokens.Space.tight).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: MacRadius.small).stroke(AppTheme.hairline))
            }
            .buttonStyle(.plain)
            .help("Close New Panel")
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private var machineSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                Text("Machine")
                    .font(.system(size: MacType.caption, weight: .medium))
                    .foregroundStyle(AppTheme.mutedText)
                    .padding(.horizontal, DesignTokens.Space.small).padding(.bottom, DesignTokens.Space.small)
                ForEach(state.machines, id: \.remote) { machine in
                    machineRow(machine)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 20)
        }
        .background(AppTheme.sidebar)
    }

    private func machineRow(_ machine: Omnibar.Machine) -> some View {
        let key = machine.remote ?? "local"
        let selected = state.remote == machine.remote
        return Button { state.selectMachine(machine.remote) } label: {
            HStack(spacing: 8) {
                Image(systemName: machine.remote == nil ? "desktopcomputer" : "server.rack")
                    .font(.system(size: MacType.list)).frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(machine.label).lineLimit(1).truncationMode(.tail)
                    if let status = machine.status {
                        Text(status).font(.system(size: MacType.footnote)).foregroundStyle(AppTheme.mutedText)
                    }
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").font(.system(size: MacType.footnote, weight: .medium))
                }
            }
            .font(.system(size: MacType.secondary))
            .foregroundStyle(selected ? AppTheme.text : AppTheme.mutedText)
            .padding(.horizontal, DesignTokens.Space.small)
            .frame(height: machine.status == nil ? 38 : 44)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: MacRadius.medium).fill(
                selected ? AppTheme.surfaceSelected : (hoveredMachine == key ? AppTheme.surfaceHover : .clear)
            ))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!machine.isAvailable)
        .onHover { hoveredMachine = $0 ? key : nil }
        .help(machine.status.map { L10n.tr("%@ · %@. Connect in Settings.", machine.label, $0) } ?? machine.label)
        .accessibilityLabel(L10n.tr("Execution machine: %@%@", machine.label, machine.status.map { L10n.tr(", ") + $0 } ?? ""))
        .accessibilityIdentifier("omnibar-machine-\(key)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var mainContent: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                directoryField
                ScrollViewReader { proxy in
                    ScrollView {
                        Group {
                            if state.isSearching { searchResults }
                            else { creationOptions(width: geometry.size.width) }
                        }
                        .padding(.vertical, 12)
                        .padding(.horizontal, geometry.size.width >= 420 ? 16 : DesignTokens.Space.treeIndent)
                    }
                    .onChange(of: state.index) { _, _ in
                        if let row = state.selectedRow { proxy.scrollTo(row.id) }
                    }
                    .onChange(of: state.query) { _, _ in
                        if let row = state.selectedRow { proxy.scrollTo(row.id) }
                    }
                }
            }
        }
    }

    private var directoryField: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.tight) {
            HStack(spacing: 8) {
                Image(systemName: "folder").font(.system(size: MacType.list)).foregroundStyle(AppTheme.mutedText)
                TextField("Working directory (leave empty for the default)", text: Binding(
                    get: { state.directory }, set: { state.directory = $0 }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: MacType.secondary))
                .foregroundStyle(AppTheme.text)
                .focused($directoryFocused)
                .accessibilityLabel("Working Directory")
                .onChange(of: directoryFocused) { _, value in state.editingDirectory = value }
                Button { state.resetDirectory() } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: MacType.secondary)).frame(width: 24, height: 26)
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.mutedText)
                .disabled(!state.hasDirectoryOverride)
                .help("Restore this machine's default directory")
                .accessibilityLabel("Restore Default Directory")
                Toggle(L10n.tr(state.isolationMode.toggleLabel), isOn: $state.useIsolation)
                    .toggleStyle(.checkbox)
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.mutedText)
                    .help(state.isolationMode == .cow
                          ? "Create a zero-copy CoW isolated copy for this new agent/terminal session (no Git branch)"
                          : "Create a separate Git worktree for this new agent/terminal session")
                if state.useIsolation {
                    Button {
                        isolationAnchor.popUp(SnapshotMenu(of: isolationMenu()))
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: MacIcon.small, weight: .semibold))
                            .foregroundStyle(AppTheme.mutedText)
                            .frame(width: 16, height: 22)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .background(MenuAnchorView(anchor: isolationAnchor))
                    .help("Change isolation for this session (the default is configurable in Settings)")
                }
            }
            .frame(minHeight: 28)
            if !state.directoryIsValid {
                Text("Enter an absolute path or one starting with ~/")
                    .font(.system(size: MacType.caption)).foregroundStyle(AppTheme.mutedText)
            }
            if state.creation == .web && !state.canOpenWeb {
                Text(state.webUnavailableReason)
                    .font(.system(size: MacType.caption)).foregroundStyle(AppTheme.mutedText)
            }
        }
        .padding(.vertical, MacSpace.x10).padding(.horizontal, 16)
        .overlay(alignment: .bottom) { hairline.padding(.horizontal, 16) }
        .onDisappear { state.editingDirectory = false }
    }

    @ViewBuilder
    private func creationOptions(width: CGFloat) -> some View {
        let groups = state.creationGroups
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle(groups[0].title)
            ForEach(groups[0].choices, id: \.self) { choice in
                creationRow(choice).id(Omnibar.Row.create(choice).id)
            }
            if let tools = groups.dropFirst(2).first {
                hairline.padding(.vertical, MacSpace.x10)
                let columns = width >= 544 ? 4 : (width >= 280 ? 2 : 1)
                ForEach(Array(stride(from: 0, to: tools.choices.count, by: columns)), id: \.self) { start in
                    HStack(spacing: 4) {
                        ForEach(tools.choices.dropFirst(start).prefix(columns), id: \.self) { choice in
                            creationRow(choice, compact: true).id(Omnibar.Row.create(choice).id)
                        }
                    }
                }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.system(size: MacType.caption, weight: .medium))
            .foregroundStyle(AppTheme.mutedText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Space.small).padding(.bottom, DesignTokens.Space.small)
    }

    private func creationRow(_ creation: Omnibar.Creation, compact: Bool = false) -> some View {
        let selected = state.selectedRow == .create(creation)
        let emphasizeTUI = selected && (state.shiftDown || state.prefersTUI)
        let enabled = creationEnabled(creation)
        return NativeControlMount(make: { OmnibarCreationRow(frame: .zero) }) { [onCreate] view in
            view.configure(choice: creation, compact: compact, selected: selected,
                           emphasizeTUI: emphasizeTUI, enabled: enabled, muted: state.isMissing(creation),
                           help: creationHelp(creation), tuiHelp: creation.tui.map(creationHelp),
                           create: onCreate)
        }
        .frame(maxWidth: .infinity)
        .frame(height: compact ? MacControl.regular : Self.rowHeight)
    }

    private func creationHelp(_ creation: Omnibar.Creation) -> String {
        switch creation {
        case .web: "Enter a URL and press Return to open"
        case .openFolder: "Choose the project folder: previously opened ones jump straight there; new ones get a project of the same name"
        case .openTextFile: "Choose a text or Markdown file on this Mac to open as a document tab"
        case .group: "Create a group not bound to a folder, for organizing by another dimension"
        case .program: L10n.tr("Create %@ on the current machine in this directory", creation.name)
        }
    }

    private func creationEnabled(_ creation: Omnibar.Creation) -> Bool {
        if case .program = creation { return state.machineIsAvailable && state.directoryIsValid }
        return true
    }

    private var searchResults: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("Results")
            ForEach(Array(state.rows.enumerated()), id: \.element.id) { position, row in
                if case let .create(creation) = row {
                    creationRow(creation).id(row.id)
                } else {
                    resultRow(row, position: position).id(row.id)
                }
            }
        }
    }

    private func resultRow(_ row: Omnibar.Row, position: Int) -> some View {
        let selected = position == state.index
        return Button {
            state.highlight(position)
            onRun()
        } label: {
            HStack(spacing: DesignTokens.Space.small) {
                resultIcon(row)
                Text(resultName(row)).font(.system(size: MacType.list)).foregroundStyle(AppTheme.text).lineLimit(1)
                if case let .switchTo(session) = row, let url = session.url {
                    Text(WebAddress.forDisplay(url)).font(.system(size: MacType.caption))
                        .foregroundStyle(AppTheme.mutedText).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if case let .go(place) = row, let key = place.shortcut {
                    Text(key).font(.system(size: MacType.caption)).foregroundStyle(AppTheme.faintText)
                }
                if selected { Text("↵").font(.system(size: MacType.secondary)).foregroundStyle(AppTheme.mutedText) }
            }
            .padding(.horizontal, DesignTokens.Space.small).frame(height: Self.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: MacRadius.medium).fill(rowBackground(selected, id: row.id)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? row.id : nil }
        .accessibilityLabel(resultName(row))
    }

    private func rowBackground(_ selected: Bool, id: String) -> Color {
        selected ? AppTheme.surfaceSelected : (hovered == id ? AppTheme.surfaceHover : .clear)
    }

    @ViewBuilder
    private func resultIcon(_ row: Omnibar.Row) -> some View {
        switch row {
        case .open:
            Image(systemName: "arrow.up.forward.app").font(.system(size: MacType.secondary))
                .foregroundStyle(AppTheme.mutedText).frame(width: 16, height: 16)
        case let .switchTo(session):
            SessionIcon(program: session.brandProgram, kind: session.kind, favicon: state.favicon(for: session))
        case let .create(choice):
            if let image = choice.icon.image { Image(nsImage: image).frame(width: 16, height: 16) }
        case let .go(place):
            Image(systemName: place.icon).font(.system(size: MacType.secondary))
                .foregroundStyle(AppTheme.mutedText).frame(width: 16, height: 16)
        }
    }

    private func resultName(_ row: Omnibar.Row) -> String {
        switch row {
        case let .open(_, display): L10n.tr("Open %@", display)
        case let .switchTo(session): session.displayName
        case let .create(choice): choice.name
        case let .go(place): place.title(restorable: state.restorable)
        }
    }

    private var footer: some View {
        GeometryReader { geometry in
            HStack(spacing: DesignTokens.Space.treeIndent) {
                if geometry.size.width >= 620 {
                    Text(state.locationName).lineLimit(1).truncationMode(.middle)
                        .layoutPriority(-1).help(state.locationName)
                }
                groupButton.fixedSize()
                Spacer(minLength: 4)
                if geometry.size.width >= 620 { Text(state.machineName).lineLimit(1) }
                footerKeys
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
        }
        .font(.system(size: MacType.caption)).foregroundStyle(AppTheme.mutedText)
        .frame(height: 40)
    }

    private var groupButton: some View {
        Button {
            groupAnchor.popUp(SnapshotMenu(of: groupMenu()))
        } label: {
            Text("Projects and Groups")
                .foregroundStyle(AppTheme.text)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .background(MenuAnchorView(anchor: groupAnchor))
        .accessibilityIdentifier("omnibar-create-新建分组")
    }

    private func groupMenu() -> NSMenu {
        let menu = TexoMenu.make()
        menu.addActionItem(title: "Open Project…") { onCreateGroupFromDirectory() }
        menu.addActionItem(title: "New Empty Group") { onCreate(.group) }
        return menu
    }

    private func isolationMenu() -> NSMenu {
        let menu = TexoMenu.make()
        for mode in IsolationMode.allCases {
            menu.addActionItem(title: L10n.tr(mode.label), checked: state.isolationMode == mode) {
                state.isolationMode = mode
            }
        }
        return menu
    }

    private var footerKeys: some View {
        HStack(spacing: DesignTokens.Space.small) {
            if state.selectedTUI != nil {
                Text(state.prefersTUI ? "↵ TUI" : "↵ UI    ⇧↵ TUI")
            } else {
                Text("↵ \(footerAction)")
                Text("esc to close")
            }
        }
        .fixedSize()
    }

    private var footerAction: String {
        switch state.selectedRow {
        case .open: "Open Web Page"
        case .switchTo: "Switch"
        case .go: "Go"
        case .create(.web), nil: "Enter URL"
        case .create(.openFolder), .create(.openTextFile): "Open"
        case .create: "Create"
        }
    }

    private var profileMenu: some View {
        Button {
            profileAnchor.popUp(SnapshotMenu(of: profileMenuItems()))
        } label: {
            HStack(spacing: DesignTokens.Space.tight) {
                Circle()
                    .fill(AppTheme.profileColor(state.profileColorIndex))
                    .frame(width: 7, height: 7)
                Text(state.profileName)
                    .font(.system(size: MacType.secondary, weight: .medium))
                    .foregroundStyle(AppTheme.mutedText)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: MacIcon.small, weight: .semibold))
                    .foregroundStyle(AppTheme.mutedText)
            }
            .frame(maxWidth: 140)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, DesignTokens.Space.small)
            .frame(height: 24)
            .background(Capsule().fill(AppTheme.surface))
            .overlay(Capsule().stroke(AppTheme.hairline, lineWidth: 1))
        }
        // Run with `TEXO_PROBE=omnishot`.
        .buttonStyle(.plain)
        .fixedSize()
        .background(MenuAnchorView(anchor: profileAnchor))
        .help("The profile this tab signs in with: cookies and sign-ins are isolated from other profiles")
    }

    private func profileMenuItems() -> NSMenu {
        let menu = TexoMenu.make()
        menu.addSection("Group")
        menu.addActionItem(title: L10n.tr("Follow group (%@)", state.inheritedName), checked: state.profile == .inherit) {
            state.profile = .inherit
        }
        menu.addSection("Profiles")
        menu.addActionItem(title: AppSettings.defaultWebProfileName, checked: state.profile == .explicit(nil)) {
            state.profile = .explicit(nil)
        }
        for profile in state.availableProfiles {
            menu.addActionItem(title: profile.name, checked: state.profile == .explicit(profile.token)) {
                state.profile = .explicit(profile.token)
            }
        }
        return menu
    }

}

private struct OmnibarCardChrome: ViewModifier {
    let corner: CGFloat

    static let veil: Double = 0.85

    func body(content: Content) -> some View {
        if MacShell.glass {
            content
                .background(AppTheme.canvas.opacity(Self.veil))
                .background(MacGlassBackground(radius: corner))
                .clipShape(RoundedRectangle(cornerRadius: corner))
                .shadow(MacElevation.floating)
        } else {
            content
                .background(AppTheme.canvas)
                .clipShape(RoundedRectangle(cornerRadius: corner))
                .overlay(RoundedRectangle(cornerRadius: corner).stroke(AppTheme.hairline, lineWidth: 1))
                .shadow(MacElevation.floating)
        }
    }
}

///
enum NewSessionMemory {
    private static let localKey = "local"

    private static var url: URL {
        URL(fileURLWithPath: Paths.root()).appendingPathComponent("new-session-recent.json")
    }

    private static func load() -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return value
    }

    static func program(on remote: String?) -> WorkspaceModel.NewSessionProgram? {
        load()[remote ?? localKey].flatMap(WorkspaceModel.NewSessionProgram.init(rawValue:))
    }

    static func remember(_ program: WorkspaceModel.NewSessionProgram, on remote: String?) {
        guard program != .shell else { return }
        var all = load()
        guard all[remote ?? localKey] != program.rawValue else { return }
        all[remote ?? localKey] = program.rawValue
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
