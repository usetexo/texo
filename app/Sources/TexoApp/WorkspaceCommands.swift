import TexoCore
import SwiftUI

/// Live menus are an independent presentation island, outside the scene graph.
struct WorkspaceCommands: Commands {
    @ObservedObject var model: WorkspaceModel

    private func newHere(_ program: WorkspaceModel.NewSessionProgram) -> some View {
        Button(L10n.tr("Create %@ here", program.creationLabel)) {
            Task { await model.newSession(in: model.projectDestinationFolder(), program: program) }
        }
    }

    var body: some Commands {
        FloatingTerminalCommands(tool: model.floatingTerminal, model: model)
        FloatingBrowserCommands(browser: model.floatingBrowser, model: model)
        UpdateMenuCommand(updater: model.appUpdate) {
            model.requestedSettingsPage = .about
            model.openSettingsWindow()
        }
        CommandGroup(replacing: .newItem) {
            Button(model.floatingBrowserIsKey ? "New Browser Tab" : model.floatingTerminalIsKey ? "New Terminal Tab" : "New Terminal") {
                if model.floatingBrowserIsKey { model.floatingBrowser.newTab() }
                else if model.floatingTerminalIsKey { model.floatingTerminal.newTab() }
                else { Task { await model.newSession(in: model.projectDestinationFolder()) } }
            }
            .keyboardShortcut("t")
            //
            Button("New Web Tab") {
                model.promptForWebSession(in: model.projectDestinationFolder())
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])

            //
            newHere(.claudePanel)
                .keyboardShortcut("t", modifiers: [.command, .option])
            newHere(.codexPanel)
            newHere(.ctxAgent)
            newHere(.opencodePanel)
            newHere(.deepseek)
            newHere(.kimi)
            newHere(.minimax)
            newHere(.grokPanel)
            newHere(.antigravityPanel)

            Menu("Agent TUI") {
                newHere(.claudeInteractive)
                newHere(.codex)
                newHere(.opencode)
                newHere(.antigravity)
                newHere(.ctxAgentTui)
                newHere(.kimiTui)
                newHere(.grokTui)
                newHere(.minimaxTui)
                newHere(.deepseekTui)
            }

            Button("Open Project…") { model.openProject() }
                .keyboardShortcut("o")
            Button("Browse Folder…") {
                Task { await model.openFolder(in: nil) }
            }

            Button("New Document") { model.newDocument() }
                .keyboardShortcut("n", modifiers: [.command, .option])

            Button("New Empty Group") {
                model.newFolder(under: model.focusedFolder)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Divider()

            //
            Button("New Window") { model.newWindow() }
                .keyboardShortcut("n")
        }

        CommandMenu("Session") {
            Button("Rename") {
                if let id = model.selectedSession?.id { model.renamingSession = id }
            }
            .keyboardShortcut("r")
            .disabled(model.selectedSession == nil)

            Button("Restore Automatic Name") {
                if let id = model.selectedSession?.id {
                    Task { await model.restoreAutomaticName(session: id) }
                }
            }
            .disabled(model.selectedSession?.renamed != true)

            Divider()

            //
            Button(selectedSuspended ? "Unsnooze" : "Snooze") {
                if let id = model.selectedSession?.id { model.toggleSuspended(id) }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(model.selectedSession == nil)

            //
            Button(selectedPriority.wrappedValue == .high ? "Clear High" : "Mark High") {
                if let id = model.selectedSession?.id { model.togglePriority(.high, for: id) }
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(model.selectedSession == nil)

            Button(selectedPriority.wrappedValue == .low ? "Clear Low" : "Mark Low") {
                if let id = model.selectedSession?.id { model.togglePriority(.low, for: id) }
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(model.selectedSession == nil)

            Picker("Priority", selection: selectedPriority) {
                ForEach(SidebarLayout.Priority.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .disabled(model.selectedSession == nil)

            Divider()

            //
            Button(rightColumnCommandTitle(model)) {
                if let session = model.selectedSession, session.id != model.rightSessionID {
                    model.pinToRightColumn(session)
                } else {
                    model.closeRightColumn()
                }
            }
            .keyboardShortcut("\\")
            .disabled(
                model.rightSession == nil
                    && model.selection.flatMap { model.pendingSessionTabs[$0] } == nil
                    && (model.selectedSession == nil
                        || model.selectedSession?.archived == true)
            )

            Button("Switch Pane") {
                model.focusColumn(model.focusedColumn == .left ? .right : .left)
            }
            .keyboardShortcut("\\", modifiers: [.command, .shift])
            .disabled(model.rightSession == nil)

            Divider()

            Button("Resume Last Conversation") {
                Task { await model.restoreAllAgentSessions() }
            }
            .disabled(model.restorableAgentSessions.isEmpty)

            Divider()

            Button(closeCommandTitle(model)) {
                if model.floatingTerminalIsKey {
                    model.floatingTerminal.closeSelectedTab()
                } else if model.floatingBrowserIsKey {
                    model.floatingBrowser.closeSelectedTab()
                } else if model.peekIsKey {
                    model.peek.close()
                } else if model.focusedColumn == .right, model.rightSession != nil {
                    model.closeRightColumn()
                } else if let id = model.selection, model.pendingSessionTabs[id] != nil {
                    model.closePendingTab(id)
                } else if let session = model.selectedSession {
                    if session.isAgentSession {
                        model.requestArchive(session)
                    } else {
                        model.requestClose(session)
                    }
                }
            }
            .keyboardShortcut("w")
            .disabled(
                !model.floatingTerminalIsKey && !model.floatingBrowserIsKey && !model.peekIsKey
                    && !(model.focusedColumn == .right && model.rightSession != nil)
                    && (model.selectedSession == nil
                        || model.selectedSession?.archived == true)
            )

            Divider()

            Button("Search") { model.focusSearch() }
                .keyboardShortcut("f")
            Button("Focus Sidebar") { model.focusSidebar() }
                .keyboardShortcut("0")
        }

        CommandMenu("Go") {
            Button("Command Palette…") { model.showCommandPalette() }
                .keyboardShortcut("k")
            Button("Waiting on Me") { model.toggleAttentionInbox() }
                .keyboardShortcut("j")
            Button("Next Waiting on Me") { model.jumpToNextAttention() }
                .keyboardShortcut("j", modifiers: [.command, .option])
                .disabled(model.currentAttentionQueue.isEmpty)
            Button("Previous Waiting on Me") { model.jumpToPreviousAttention() }
                .keyboardShortcut("j", modifiers: [.command, .option, .shift])
                .disabled(model.currentAttentionQueue.isEmpty)

            Divider()

            Button("Scheduled Tasks") { model.openScheduledTasks() }
            Button("Machines and Quotas") { model.openFleetQuota() }
            if BuildEdition.current.showsTasksAndApprovals {
                Button("Tasks and Approvals") { model.openControlPlane() }
            }
        }

        CommandGroup(before: .toolbar) {
            Picker("Appearance", selection: $model.settings.appearance) {
                ForEach(AppAppearance.allCases, id: \.self) { Text(L10n.tr($0.label)).tag($0) }
            }
            Divider()
            Toggle("Only Agents", isOn: $model.filter.onlyAgents)
                .keyboardShortcut("a", modifiers: [.command, .option])
            Toggle("Only Web", isOn: $model.filter.onlyWeb)
                .keyboardShortcut("b", modifiers: [.command, .option])
            Picker("Sort", selection: $model.sort) {
                ForEach(SortMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Divider()
        }

        CommandMenu("Workspace") {
            Button("Previous Workspace") { model.switchToNeighborWorkspace(-1) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                .disabled(model.workspaces.neighbor(-1) == nil)
            Button("Next Workspace") { model.switchToNeighborWorkspace(1) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                .disabled(model.workspaces.neighbor(1) == nil)

            Divider()

            ForEach(Array(model.workspaces.list.enumerated()), id: \.element.id) {
                index, workspace in
                if index < 9 {
                    Button(workspace.name) { model.switchTo(workspace: workspace.id) }
                        .keyboardShortcut(
                            KeyEquivalent(Character("\(index + 1)")),
                            modifiers: [.command, .option]
                        )
                } else {
                    Button(workspace.name) { model.switchTo(workspace: workspace.id) }
                }
            }

            Divider()

            Menu("Open in New Window") {
                ForEach(model.workspaces.list) { workspace in
                    Button(workspace.name) { model.openInNewWindow(workspace: workspace.id) }
                }
            }

            Divider()

            Button("New Workspace") { model.newWorkspace() }
            Button("Rename Workspace") { model.renamingWorkspace = model.workspaces.currentID }
        }

        CommandGroup(after: .help) {
            Button("Copy Sanitized Diagnostics") { model.copySanitizedDiagnostics() }
        }
    }

    private var selectedSuspended: Bool {
        model.selectedSession.map { model.isSuspended($0.id) } ?? false
    }

    private var selectedPriority: Binding<SidebarLayout.Priority> {
        Binding(
            get: { model.selectedSession.map { model.layout.priorityOf($0.id) } ?? .none },
            set: { value in
                if let id = model.selectedSession?.id { model.setPriority(value, for: id) }
            }
        )
    }
}

@MainActor
private func rightColumnCommandTitle(_ model: WorkspaceModel) -> String {
    guard let session = model.selectedSession, session.id != model.rightSessionID else {
        return "Collapse Right Pane"
    }
    return "Open in Right Pane"
}

///
@MainActor
private func closeCommandTitle(_ model: WorkspaceModel) -> String {
    if model.floatingTerminalIsKey { return "Close Terminal Tab" }
    if model.floatingBrowserIsKey { return "Close Web Tab" }
    if model.peekIsKey { return "Close Floating Window" }
    if model.focusedColumn == .right, model.rightSession != nil { return "Collapse Right Pane" }
    return model.selectedSession?.isAgentSession == true ? "Archive Session" : "End Session"
}

@MainActor
private struct UpdateMenuCommand: Commands {
    @ObservedObject var updater: MacAppUpdate
    let openAbout: () -> Void

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if updater.phase == .ready, let release = updater.release {
                Button(L10n.tr("Restart to Update (%@)…", release.versionName)) {
                    updater.install()
                }
            } else {
                Button(updater.phase == .downloading ? L10n.tr("Downloading Update…") : L10n.tr("Check for Updates…")) {
                    updater.check(automatic: false)
                    openAbout()
                }
                .disabled(!updater.enabled || updater.busy)
            }
        }
    }
}

