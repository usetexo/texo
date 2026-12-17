import AppKit
import Combine
import CryptoKit
import TexoCore
import Foundation

@MainActor
final class AgentStreamModel: ObservableObject, TranscriptScrollSubject {
    private var historyReplica: AgentHistoryReplica?
    private var historyIdentity: String?
    private var replicaSeeded = false
    private var replayingReplica = false
    private var replicaWrite: Task<Void, Never>?
    private var replicaReceipts: [AgentHistoryReplica.Receipt] = []
    private var connectionGeneration: UInt64 = 0
    private let nativeLiveRelay=NativeAgentLiveRelay()
    private var liveHistoryReceived = false
    private var replicaSnapshotTask: Task<Void, Never>?
    private var replicaSnapshotTimeout: Task<Void, Never>?
    private var replicaSnapshotConnection: (any AgentPanelConnection)?
    private var replicaSnapshotGeneration: UInt64 = 0
    private var replicaSnapshotBuffer = Data()
    private var replicaSnapshotDecoder = PanelSyncDecoder()
    func setHistoryAccess(_ access: AgentHistoryAccess?) {
        guard historyReplica !== access?.replica || historyIdentity != access?.identity else { return }
        replicaWrite?.cancel()
        finishReplicaSnapshot()
        replicaSnapshotTask?.cancel()
        replicaWrite = nil; replicaReceipts.removeAll()
        historyReplica = access?.replica; historyIdentity = access?.identity
        replicaSeeded = false
        bindComposerDraft()
        if let target, !detached, !readOnlyHistory {
            connectionGeneration &+= 1
            reconnectTask?.cancel(); connection?.detach(); connection = nil
            connect(target)
        }
    }
    @Published private(set) var readOnlyHistory = false
    @Published private(set) var historySyncStatus: String? {
        didSet { if historySyncStatus != oldValue { transcriptChanges.send() } }
    }
    private let transcript = AgentTranscriptModel()
    var messages: [AgentStreamMessage] { transcript.messages }
    var revision: UInt64 { transcript.revision &+ localPromptRevision }
    private var localPromptRevision: UInt64 = 0
    private(set) var displayRevision: UInt64 = 0
    private var holdsTranscript: Bool { scrollInteractionActive && jumpTicket == scrollInteractionJumpTicket }

    /// Committed binding values. Reading a ViewModel from a View never derives
    /// the transcript or reads mutable domain data.
    struct PresentationTailUpdate: Equatable {
        let serial: UInt64
        let prevSerial: UInt64
        let entryID: TranscriptListEntry.ID
    }
    private(set) var presentationSerial: UInt64 = 0
    private(set) var presentationTailUpdate: PresentationTailUpdate?
    private(set) var displayRows: [AgentTranscriptRow] = []
    private(set) var snapshots: [TranscriptRowSnapshot] = []
    private(set) var transcriptEntries: [TranscriptListEntry] = []

    private func captureDisplayRows() -> [AgentTranscriptRow] {
        if holdsTranscript, let displayRowsCache { return displayRowsCache.rows }
        let current = rows
        displayRowsCache = (revision, current)
        return current
    }
    private var displayRowsCache: (revision: UInt64, rows: [AgentTranscriptRow])?

    var rows: [AgentTranscriptRow] {
        if let cache = rowsCache, cache.revision == revision { return cache.rows }
        let computed = localPrompts.isEmpty ? transcript.rows : Self.group(messages + localPrompts.map(\.message))
        rowsCache = (revision, computed)
        return computed
    }

    private var rowsCache: (revision: UInt64, rows: [AgentTranscriptRow])?

    /// Local echoes are presentation only: never enter seq ordering, disk history,
    /// or the history replica. Keep them across reconnects, without resending input.
    private struct LocalPrompt {
        var message: AgentStreamMessage
        let afterSequence: UInt64
        let epoch: String?
        let payload: [String: Any]?
        let instance: String?
        var retransmitted = false
        var checkedGeneration: UInt64?
        var abandoned = false
    }
    private var localPrompts: [LocalPrompt] = [] {
        willSet { if !holdsTranscript { objectWillChange.send() } }
        didSet {
            localPromptRevision &+= 1
            if !holdsTranscript { displayRevision = revision }
        }
    }
    private var localPromptSerial: UInt64 = 0
    private var latestEventSequence: UInt64 = 0
    private struct LocalPromptReceipt: Hashable {
        let epoch: String?
        let sequence: UInt64
    }
    private var localPromptReceipts = Set<LocalPromptReceipt>()

    private func markLocalPromptsUnconfirmed() {
        for index in localPrompts.indices where localPrompts[index].message.deliveryStatus == .sending {
            localPrompts[index].message.deliveryStatus = .unconfirmed
        }
    }

    private func reconcileLocalPrompt(_ message: AgentStreamMessage, epoch: String?) {
        let receipt = LocalPromptReceipt(epoch: epoch, sequence: message.id)
        guard message.role == .user, !localPromptReceipts.contains(receipt),
              let index = localPrompts.firstIndex(where: { prompt in
                  (prompt.message.requestID != nil
                      ? prompt.message.requestID == message.requestID
                      : prompt.epoch == epoch && message.id > prompt.afterSequence && message.text == prompt.message.text)
                      && message.images.map(\.name) == prompt.message.images.map(\.name)
                      && message.images.map(\.mime) == prompt.message.images.map(\.mime)
                      && (message.files ?? []).map(\.name) == (prompt.message.files ?? []).map(\.name)
                      && (message.files ?? []).map(\.mime) == (prompt.message.files ?? []).map(\.mime)
              }) else { return }
        let local = localPrompts.remove(at: index).message
        localPromptReceipts.insert(receipt)
        if !localPrompts.contains(where: { !$0.abandoned }), connectionIssue == .deliveryUnconfirmed {
            connectionIssue = nil
            composer.presentConnectionError(nil)
        }
        for (remote, image) in zip(message.images, local.images) {
            if let preview = imageCache.removeValue(forKey: image.id) { imageCache[remote.id] = preview }
        }
    }

    ///
    private func captureSnapshots() -> [TranscriptRowSnapshot] {
        // Freeze incoming message content during any native scroll gesture, while
        // continuing to apply explicit expansion and attachment state to it.
        let visibleRows = captureDisplayRows()
        displayRows = visibleRows
        let key = SnapshotKey(content: displayRowsCache?.revision ?? revision, presentation: snapshotRevision)
        if let cache = snapshotCache, cache.key == key { return cache.rows }
        presentationDerivationCount += 1
        if !holdsTranscript,
           localPrompts.isEmpty,
           let prev = snapshotCache,
           let state = snapshotPrefixState,
           state.groupedPrefixVersion == transcript.groupedPrefixVersion,
           state.presentation == snapshotRevision,
           state.localRevision == localPromptRevision,
           !visibleRows.isEmpty,
           prev.rows.count == visibleRows.count,
           let lastRow = visibleRows.last,
           prev.rows.last?.id == lastRow.id {
            rowProjectionCount += 1
            let value = snapshot(of: lastRow)
            rowSnapshotCache[lastRow.id] = .init(source: lastRow, presentation: snapshotRevision, snapshot: value)
            var built = prev.rows
            built[built.count - 1] = value
            snapshotCache = (key, built)
            lastSingleTailRowSnapshot = (key, value.id)
            return built
        }
        let built = visibleRows.map { row -> TranscriptRowSnapshot in
            if let cached = rowSnapshotCache[row.id], cached.source == row,
               cached.presentation == snapshotRevision { return cached.snapshot }
            rowProjectionCount += 1
            let value = snapshot(of: row)
            rowSnapshotCache[row.id] = .init(source: row, presentation: snapshotRevision, snapshot: value)
            return value
        }
        let live = Set(visibleRows.map(\.id))
        rowSnapshotCache = rowSnapshotCache.filter { live.contains($0.key) }
        snapshotCache = (key, built)
        snapshotPrefixState = !holdsTranscript && localPrompts.isEmpty
            ? .init(groupedPrefixVersion: transcript.groupedPrefixVersion,
                    presentation: snapshotRevision,
                    localRevision: localPromptRevision)
            : nil
        lastSingleTailRowSnapshot = nil
        return built
    }

    private struct SnapshotKey: Equatable {
        let content: UInt64
        let presentation: UInt64
    }
    private struct SnapshotPrefixState: Equatable {
        let groupedPrefixVersion: UInt64
        let presentation: UInt64
        let localRevision: UInt64
    }
    private var snapshotCache: (key: SnapshotKey, rows: [TranscriptRowSnapshot])?
    private var snapshotPrefixState: SnapshotPrefixState?
    private var lastSingleTailRowSnapshot: (key: SnapshotKey, id: UInt64)?
    private struct RowSnapshotCache {
        let source: AgentTranscriptRow
        let presentation: UInt64
        let snapshot: TranscriptRowSnapshot
    }
    private var rowSnapshotCache: [UInt64: RowSnapshotCache] = [:]
    private(set) var presentationDerivationCount = 0
    private(set) var rowProjectionCount = 0
    private(set) var toolPreviewProjectionCount = 0
    private struct EntryKey: Equatable {
        let snapshot: SnapshotKey
        let earlier: Bool
        let loading: Bool
        let error: String?
        let empty: Bool
        let live: Bool
        let activity: String
        let started: Date?
    }
    private var entryKey: EntryKey?

    /// Called after source commits, before the scoped binding publisher fires.
    /// Hidden panes and a held gesture retain their existing document values.
    @discardableResult
    private func commitPresentation() -> Bool {
        snapshots = captureSnapshots()
        let key = EntryKey(snapshot: snapshotCache!.key,
            earlier: historyBefore != nil, loading: historyRequestLoading, error: historyError,
            empty: displayRows.isEmpty && pendingUserInput == nil, live: showsLiveActivity,
            activity: liveActivityLabel, started: turnStartedAt)
        guard key != entryKey else { return false }
        let prevSerial = presentationSerial
        if let oldKey = entryKey,
           oldKey.earlier == key.earlier,
           oldKey.loading == key.loading,
           oldKey.error == key.error,
           oldKey.empty == key.empty {
            if oldKey.live == key.live,
               oldKey.activity == key.activity,
               oldKey.started == key.started,
               let single = lastSingleTailRowSnapshot,
               single.key == key.snapshot,
               transcriptEntries.count >= 2,
               case .message(let prevMsg) = transcriptEntries[transcriptEntries.count - 2].content,
               prevMsg.id == single.id,
               let newSnap = snapshots.last,
               newSnap.id == single.id {
                transcriptEntries[transcriptEntries.count - 2] = .init(id: .message(single.id), content: .message(newSnap))
                presentationSerial &+= 1
                presentationTailUpdate = .init(serial: presentationSerial, prevSerial: prevSerial, entryID: .message(single.id))
                entryKey = key
                transcriptChanges.send()
                return true
            }
            if key.snapshot == oldKey.snapshot,
               !transcriptEntries.isEmpty,
               transcriptEntries[transcriptEntries.count - 1].id == .tail {
                transcriptEntries[transcriptEntries.count - 1] = .init(id: .tail, content: .tail(live: key.live, activity: key.activity, started: key.started))
                presentationSerial &+= 1
                presentationTailUpdate = .init(serial: presentationSerial, prevSerial: prevSerial, entryID: .tail)
                entryKey = key
                transcriptChanges.send()
                return true
            }
        }
        var entries: [TranscriptListEntry] = [.init(id: .top, content: .top)]
        if key.earlier { entries.append(.init(id: .history, content: .history(loading: key.loading, error: key.error))) }
        if key.empty { entries.append(.init(id: .empty, content: .empty)) }
        entries += snapshots.map { .init(id: .message($0.id), content: .message($0)) }
        entries.append(.init(id: .tail, content: .tail(live: key.live, activity: key.activity, started: key.started)))
        transcriptEntries = entries
        presentationSerial &+= 1
        presentationTailUpdate = nil
        entryKey = key
        transcriptChanges.send()
        return true
    }

    private func configurePresentation() {
        transcript.onChange = { [weak self] in
            guard let self, !self.holdsTranscript else { return }
            self.displayRevision = self.revision
            self.paneGate.relayPrepareOnly()
        }
        paneGate.watch(objectWillChange) { [weak self] in self?.commitPresentation() }
        commitPresentation()
        paneGate.watchTranscript(transcriptGate, subject: transcriptChanges)
    }

    /// The document renderer needs the same notification projection without
    /// materializing snapshots for every tool and assistant row.
    func notificationPresentations(for rows: [AgentTranscriptRow]) -> [UInt64: TranscriptRowSnapshot.Notification] {
        rows.reduce(into: [:]) { result, row in
            guard case .notice(let message) = row, let presentation = notificationPresentation(message) else { return }
            result[message.id] = presentation
        }
    }

    private func notificationPresentation(_ message: AgentStreamMessage) -> TranscriptRowSnapshot.Notification? {
        guard let value = message.notification else { return nil }
        return .init(value: value)
    }

    private func snapshot(of row: AgentTranscriptRow) -> TranscriptRowSnapshot {
        func message(_ m: AgentStreamMessage) -> TranscriptRowSnapshot.Message {
            .init(
                text: m.text,
                images: m.images.map {
                    .init(id: $0.id, name: $0.name, ready: imageCache[$0.id] != nil)
                },
                files: (m.files ?? []).map { file in
                    let url = m.deliveryStatus == nil && agentRemote == nil ? attachmentURL(file.id) : nil
                    let remote = m.deliveryStatus == nil && agentRemote != nil
                        ? TranscriptRowSnapshot.RemoteAttachment(
                            remote: agentRemote ?? "", session: sessionID, stored: file.id)
                        : nil
                    let reason = m.deliveryStatus != nil ? L10n.tr("Attachment delivery is unconfirmed; open or copy the path once confirmed")
                        : url == nil && remote == nil ? L10n.tr("Invalid attachment location; the file name can still be copied")
                        : nil
                    return .init(id: file.id, name: file.name, mime: file.mime, url: url,
                                 unavailableReason: reason, remote: remote)
                }, deliveryStatus: m.deliveryStatus
            )
        }
        switch row {
        case .user(let m):
            return .init(id: m.id, kind: .user(message(m)))
        case .assistant(let m):
            return .init(id: m.id, kind: .assistant(message(m)))
        case .notice(let m):
            if let title = m.browserActivity {
                return .init(id: m.id, kind: .browserActivity(title))
            }
            if let teamMessage = m.teamMessage {
                return .init(id: m.id, kind: .teamMessage(teamMessage))
            }
            if let notification = notificationPresentation(m) {
                return .init(id: m.id, kind: .notification(notification))
            }
            return .init(id: m.id, kind: .notice(m.text))
        case .plan(let m):
            return .init(id: m.id, kind: .plan(.init(value: m.plan!, expanded: expandedPlans[m.id] ?? m.plan!.defaultExpanded)))
        case .subtasks(let m):
            let batch = m.subtasks!
            return .init(id: m.id, kind: .subtasks(.init(
                value: batch, expanded: expandedSubtasks[m.id] ?? false,
                expandedTasks: Set(batch.tasks.filter { expandedSubtaskDetails[Self.subtaskKey(m.id, $0.id)] ?? false }.map(\.id)),
                expandedInstructions: Set(batch.tasks.filter { expandedSubtaskInstructions[Self.subtaskKey(m.id, $0.id)] ?? false }.map(\.id))
            )))
        case .error(let m):
            return .init(id: m.id, kind: .error(m.text))
        case .reasoning(let m):
            return .init(id: m.id, kind: .reasoning(
                .init(text: m.text, expanded: expandedReasoning[m.id] ?? false)
            ))
        case .tools(let group):
            let key = group.first?.id ?? 0
            var priorCalls: [UInt64: TranscriptRowSnapshot.ToolCall] = [:]
            if case .tools(let prior)? = rowSnapshotCache[key]?.snapshot.kind {
                for case .call(let call) in prior.entries { priorCalls[call.id] = call }
            }
            let entries = group.compactMap { m -> TranscriptRowSnapshot.Entry? in
                if m.role == .reasoning {
                    guard !Self.isBlankThought(m) else { return nil }
                    return .thought(.init(
                        id: m.id, text: m.text, expanded: expandedReasoning[m.id] ?? false
                    ))
                }
                guard let tool = m.tool else { return nil }
                let preview: String
                if let prior = priorCalls[m.id], prior.name == tool.name, prior.summary == tool.summary {
                    preview = prior.summaryPreview
                } else {
                    toolPreviewProjectionCount += 1
                    preview = ToolDisplayName.summary(TranscriptTextPreview.line(tool.summary), name: tool.name)
                }
                return .call(.init(
                    id: m.id, name: tool.name, summary: tool.summary,
                    summaryPreview: preview, phase: tool.phase,
                    output: tool.output,
                    expanded: expandedTools[m.id] ?? false,
                    images: m.images, rawArguments: tool.rawArguments
                ))
            }
            let calls = group.compactMap(\.tool)
            let current = calls.last { Self.isActive($0.phase) }
            return .init(id: key, kind: .tools(.init(
                key: key,
                expanded: expandedGroups[key] ?? false,
                headline: Self.headline(for: group),
                hasCommand: calls.contains { ToolFamily($0.name) == .command },
                failed: calls.filter { Self.isFailed($0.phase) }.count,
                active: current != nil,
                attention: Self.toolAttention(in: calls),
                waitingApproval: current?.phase == .waitingApproval && current?.reviewing != true,
                current: current.map(Self.currentStep),
                entries: entries
            )))
        }
    }

    enum ToolFamily {
        case command, edit, read, search, webSearch, web, other

        init(_ name: String) {
            switch name {
            case "shell", "Bash", "bash", "execute": self = .command
            case "edit_file", "write_file", "apply_refactor", "apply_patch", "Edit", "Write", "MultiEdit", "NotebookEdit",
                 "edit", "write", "delete", "move": self = .edit
            case "read_file", "Read", "read": self = .read
            case "search_text", "Grep", "Glob", "list_files", "ToolSearch", "search", "grep", "glob": self = .search
            case "web_search", "WebSearch": self = .webSearch
            case "web_fetch", "WebFetch", "fetch": self = .web
            default: self = .other
            }
        }
    }

    nonisolated static func headline(for group: [AgentStreamMessage]) -> String {
        var counts: [ToolFamily: Int] = [:]
        for m in group { if let tool = m.tool { counts[ToolFamily(tool.name), default: 0] += 1 } }
        let thoughts = group.filter { $0.role == .reasoning && !isBlankThought($0) }.count
        var bits: [String] = []
        if let n = counts[.command] { bits.append(L10n.tr("Commands run: %lld", n)) }
        if let n = counts[.edit] { bits.append(L10n.tr("File edits: %lld", n)) }
        if let n = counts[.read] { bits.append(L10n.tr("Files read: %lld", n)) }
        if let n = counts[.search] { bits.append(L10n.tr("Local searches: %lld", n)) }
        if let n = counts[.webSearch] { bits.append(L10n.tr("Web searches: %lld", n)) }
        if let n = counts[.web] { bits.append(L10n.tr("Web pages fetched: %lld", n)) }
        if let n = counts[.other] { bits.append(L10n.tr("Other tool calls: %lld", n)) }
        let work = bits.isEmpty ? "Made some changes" : bits.joined(separator: L10n.tr(", "))
        return thoughts > 0 ? L10n.tr("Reasoning steps: %lld · ", thoughts) + work : work
    }

    nonisolated static func currentStep(_ tool: AgentStreamMessage.ToolCall) -> String {
        let what = ToolDisplayName.summary(TranscriptTextPreview.line(tool.summary), name: tool.name)
        if tool.reviewing == true && isActive(tool.phase) { return "Auto review:" + (what.isEmpty ? ToolDisplayName.title(tool.name) : what) }
        let verb = switch ToolFamily(tool.name) {
        case .command: L10n.tr("Running")
        case .edit: "Editing"
        case .read: "Reading"
        case .search: "Searching"
        case .webSearch: "Searching the web"
        case .web: "Checking"
        case .other: "Using"
        }
        if tool.phase == .waitingApproval {
            let asking = Self.questionTools.contains(tool.name)
            return (asking ? "Waiting for your answer:" : L10n.tr("Waiting for your approval:")) + (what.isEmpty ? ToolDisplayName.title(tool.name) : what)
        }
        return verb + " " + (what.isEmpty ? ToolDisplayName.title(tool.name) : what)
    }

    nonisolated static func isBlankThought(_ m: AgentStreamMessage) -> Bool {
        m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated static func isActive(_ phase: AgentStreamMessage.ToolCall.Phase) -> Bool {
        switch phase {
        case .requested, .running, .waitingApproval, .approvedSession: true
        default: false
        }
    }

    private nonisolated static let questionTools: Set<String> = ["AskUserQuestion", "request_user_input", "Run ask_question", "ask_question"]

    nonisolated static func toolSignal(_ tool: AgentStreamMessage.ToolCall) -> CollapsedAttention.Kind? {
        if tool.phase == .waitingApproval && tool.reviewing != true {
            return questionTools.contains(tool.name) ? .question : .approval
        }
        return isFailed(tool.phase) ? .failed : nil
    }

    nonisolated static func toolAttention<S: Sequence>(in calls: S) -> CollapsedAttention
        where S.Element == AgentStreamMessage.ToolCall {
        calls.reduce(into: CollapsedAttention()) { $0.include(toolSignal($1)) }
    }

    nonisolated static func isFailed(_ phase: AgentStreamMessage.ToolCall.Phase) -> Bool {
        phase == .done(success: false) || phase == .denied
    }
    @Published private(set) var panelCapabilities = AgentPanelCapabilities()
    private(set) var panelActivity = AgentPanelActivity() {
        willSet {
            if !panelActivity.hasSamePresentation(as: newValue) { objectWillChange.send() }
        }
    }
    var activity: AgentPanelActivity.Phase? { panelActivity.phase }
    var turnStartedAt: Date? { panelActivity.startedAt }
    var activityLabel: String { panelActivity.label }
    var liveActivityLabel: String { panelActivity.liveLabel }
    var hasOngoingActivity: Bool { panelActivity.hasOngoingActivity }
    var ongoingActivityLabel: String? { panelActivity.ongoingLabel }
    /// A tool can still run in an earlier group, outside the visible transcript.
    /// Keep the turn indicator independent of individual tool rows; approval and
    /// question cards already explain when the agent is waiting for the user.
    var showsLiveActivity: Bool { (busy || panelActivity.hasBackgroundActivity) && pendingApproval == nil && blockingUserInput == nil }
    @Published private(set) var busy = false {
        didSet {
            if !busy {
                turnPendingControls.removeAll()
                applyingPendingSelections = false
            }
        }
    }
    @Published private(set) var configurationReady = false
    @Published private(set) var ctxAgentConfiguration: CtxAgentConfigurationInfo?
    @Published private(set) var ctxConfigurationPending = false
    @Published private(set) var ctxConfigurationStatus = ""
    private var supportsCtxConfigurationReload: Bool { panelCapabilities.supports(.reloadConfiguration) }
    private var pendingCtxConfigurationPath: String?
    @Published private(set) var pendingApproval: AgentStreamApproval? {
        didSet { if let id = workspaceTrustPendingID, pendingApproval?.id != id { workspaceTrustPendingID = nil } }
    }
    @Published var error: String? { didSet { workspaceTrustErrorID = nil; transportErrorType = nil; configurationError = false; composer.presentError(error) } }
    private var workspaceTrustErrorID: String?
    @Published private(set) var workspaceTrustPendingID: String?
    private var transportErrorType: String?
    private var configurationError = false
    @Published private(set) var modelName: String?
    @Published private(set) var cwd: String?
    @Published private(set) var models: [PanelModelOption] = []
    var supportsModelRefresh: Bool { panelCapabilities.supports(.refreshModels) }
    @Published private(set) var modelCatalogLoading = false
    @Published private(set) var modelCatalogMessage = ""
    @Published private(set) var selectedModel: String?
    @Published private(set) var selectedEffort: String?
    @Published private(set) var effortCosts: [String: Double] = [:]
    @Published private(set) var effortNotes: [String: String] = [:]
    var supportsImages: Bool { panelCapabilities.supports(.images) }
    var supportsFiles: Bool { panelCapabilities.supports(.files) }
    var supportsModelSelect: Bool { panelCapabilities.supports(.modelSelect) }
    var supportsUserInput: Bool { panelCapabilities.supports(.userInput) }
    var supportsPermissionMode: Bool { panelCapabilities.supports(.permissionMode) }
    var modeSelectionLabel: String {
        guard let mode = permissionModes.first(where: { $0.id == selectedPermissionMode }) else {
            return selectedPermissionMode ?? L10n.tr("Permissions")
        }
        return displayMode(mode).name
    }

    func displayMode(_ mode: PanelPermissionMode) -> PanelPermissionMode {
        (agentName ?? agentTool) == "texo-agent" ? mode.localizedForTexo : mode
    }
    private var selectionErrorControl:String?
    @Published private(set) var turnPendingControls: Set<AgentComposerControl> = []
    @Published private(set) var runtimePendingControls: Set<AgentComposerControl> = []
    @Published private(set) var applyingPendingSelections = false

    var pendingSelectionControls: Set<AgentComposerControl> {
        runtimePendingControls.union(busy ? turnPendingControls : [])
    }

    func isSelectionPending(_ control: AgentComposerControl) -> Bool {
        pendingSelectionControls.contains(control)
    }

    var canApplyPendingSelectionsNow: Bool {
        !pendingSelectionControls.isEmpty && (busy || hasOngoingActivity) && connected
    }

    var pendingSelectionsSummary: String? {
        let pending = AgentComposerControl.allCases.filter { pendingSelectionControls.contains($0) }
        guard !pending.isEmpty else { return nil }
        let names = pending.map { control -> String in
            if control == .permission && panelCapabilities.supports(.sessionMode) { return "Mode" }
            return control.label
        }.joined(separator: "、")
        if applyingPendingSelections {
            return L10n.tr("Stopping this turn to apply %@…", names)
        }
        if busy || hasOngoingActivity {
            return L10n.tr("%@ changed. Changes take effect after this turn.", names)
        }
        return L10n.tr("Applying %@…", names)
    }
    var supportsSteer: Bool { panelCapabilities.supports(.steer) }
    private(set) var activeTurnID: String?
    var supportsSteerExpectedTurn: Bool { panelCapabilities.supports(.steerExpectedTurn) }
    var supportsSessionApproval: Bool { !panelCapabilities.supports(.approvalOnceOnly) }
    @Published private(set) var agentName: String?
    @Published private(set) var reportedAgentSessionID: String?
    @Published private(set) var backgroundTasks: [AgentBackgroundTask] = [] {
        didSet { backgroundTaskControls.reconcile(backgroundTasks) }
    }
    /// Runtime-advertised slash commands / skills (`available_commands`).
    @Published private(set) var availableCommands: [AgentSlashCommand] = []
    let backgroundTaskControls = AgentBackgroundTasksViewModel()
    private var taskRuntimeEpoch:String?
    var remoteConfigurationRuntimeEpoch:String? {taskRuntimeEpoch}
    private var remoteConfigurationSessionID:String {
        guard let remote=agentRemote,sessionID.hasPrefix(remote+"/") else {return sessionID}
        return String(sessionID.dropFirst(remote.count+1))
    }
    var supportsConfigurationReceipts:Bool {panelCapabilities.values.contains("configuration_receipts_v1") && taskRuntimeEpoch != nil}
    @Published private(set) var configurationReceipts:[String:CtxAgentConfigurationReceipt]=[:]
    private var taskControlProvider:String?
    private var taskSourceCreated:UInt64?
    private var taskOwnerWindow:UUID?
    private var taskReceiptTimers:[String:Task<Void,Never>]=[:]
    var supportsBackgroundTasks: Bool { panelCapabilities.supports(.backgroundTasks) }
    @Published private var blockingUserInput: AgentStreamUserInput?
    @Published private(set) var asyncUserInputs: [AgentStreamUserInput] = []
    private var asyncInputSeqs: [String: UInt64] = [:]
    private(set) var pendingUserInput: AgentStreamUserInput? {
        get { blockingUserInput ?? asyncUserInputs.first }
        set { blockingUserInput = newValue }
    }
    @Published private(set) var navigatingTerminalMenu = false
    private var terminalNavigation: TerminalMenuNavigation?
    private var terminalNavigationTimeout: Task<Void, Never>?
    private var terminalInputForProbe: (([String: Any]) -> Void)?
    @Published private(set) var permissionModes: [PanelPermissionMode] = []
    @Published private(set) var selectedPermissionMode: String?
    @Published private(set) var usage = AgentUsage()
    private let quotaModel: SharedQuotaModel?
    private var quotaChanges: AnyCancellable?
    private var localContextUsage = AgentUsage()
    @Published private(set) var pendingImages: [PendingAttachment] = [] {didSet {if oldValue != pendingImages {advanceNativeAttachmentRevision()}}}
    @Published private(set) var pendingFiles: [PendingAttachment] = [] {didSet {if oldValue != pendingFiles {advanceNativeAttachmentRevision()}}}
    private let nativeAttachmentEpoch=UUID().uuidString.lowercased()
    private var nativeAttachmentRevision:UInt64=0
    private var nativeAttachmentRetired=false
    private var nativeAttachmentHashCache:(UInt64,String)?
    private func advanceNativeAttachmentRevision() {if nativeAttachmentRevision==UInt64.max {nativeAttachmentRetired=true}else {nativeAttachmentRevision+=1}}
    var hasPendingAttachments: Bool { !pendingImages.isEmpty || !pendingFiles.isEmpty }
    @Published private(set) var imageCache: [String: NSImage] = [:] {
        didSet { snapshotRevision &+= 1; commitPresentation() }
    }
    private let attachmentsDir: URL?
    private let attachmentFiles: any AgentAttachmentReading
    private let screenshots: any AgentScreenshotCapturing
    private let imageFiles: any AgentImageFiles = AgentImageFileService()
    private var attachmentTask: Task<Void, Never>?
    private var attachmentRequests = 0
    @Published private(set) var loadingAttachments = false
    @Published private(set) var capturingScreenshot = false
    private var screenshotTask: Task<Void, Never>?
    private var missingOnDisk = Set<String>()

    let composer = AgentComposerViewModel()

    private func bindComposerDraft() {
        composer.bindDraft(to: AgentTextDraftStore.identity(sessionID:sessionID,
            replicaScope:historyReplica?.scope,canonical:historyIdentity))
    }
    let scrollSession = TranscriptScrollSession()
    let layoutRequests = PassthroughSubject<AgentTranscriptLayoutRequest, Never>()
    private let directLayoutNotifier = DirectValueNotifier<AgentTranscriptLayoutRequest>()

    func observeLayoutRequests(_ owner: AnyObject, _ handler: @escaping @MainActor (AgentTranscriptLayoutRequest) -> Void) {
        directLayoutNotifier.observe(owner, handler)
    }

    func removeLayoutObserver(_ owner: AnyObject) {
        directLayoutNotifier.remove(owner)
    }

    private func emitLayoutRequest(_ request: AgentTranscriptLayoutRequest) {
        layoutRequests.send(request)
        directLayoutNotifier.notify(request)
    }

    ///
    private(set) var expandedGroups: [UInt64: Bool] = [:]
    private(set) var expandedTools: [UInt64: Bool] = [:]
    private(set) var expandedReasoning: [UInt64: Bool] = [:]
    private(set) var expandedPlans: [UInt64: Bool] = [:]
    private(set) var expandedSubtasks: [UInt64: Bool] = [:]
    private(set) var expandedSubtaskDetails: [String: Bool] = [:]
    private(set) var expandedSubtaskInstructions: [String: Bool] = [:]

    static func subtaskKey(_ row: UInt64, _ task: Int) -> String { "\(row)/\(task)" }

    func toggleSubtasks(_ id: UInt64) {
        emitLayoutRequest(.preserveReadingPosition)
        expandedSubtasks[id] = !(expandedSubtasks[id] ?? false)
        bumpSnapshots()
    }

    func toggleSubtask(_ id: UInt64, task: Int, instructions: Bool = false) {
        emitLayoutRequest(.preserveReadingPosition)
        let key = Self.subtaskKey(id, task)
        if instructions { expandedSubtaskInstructions[key] = !(expandedSubtaskInstructions[key] ?? false) }
        else { expandedSubtaskDetails[key] = !(expandedSubtaskDetails[key] ?? false) }
        bumpSnapshots()
    }

    func togglePlan(_ id: UInt64) {
        guard let row = rows.first(where: { $0.id == id }), case .plan(let message) = row, let plan = message.plan else { return }
        emitLayoutRequest(.preserveReadingPosition)
        expandedPlans[id] = !(expandedPlans[id] ?? plan.defaultExpanded)
        bumpSnapshots()
    }

    func toggleGroup(_ id: UInt64) {
        emitLayoutRequest(.preserveReadingPosition)
        expandedGroups[id] = !(expandedGroups[id] ?? false)
        bumpSnapshots()
    }

    func toggleTool(_ id: UInt64) {
        emitLayoutRequest(.preserveReadingPosition)
        expandedTools[id] = !(expandedTools[id] ?? false)
        bumpSnapshots()
    }

    func toggleReasoning(_ id: UInt64) {
        emitLayoutRequest(.preserveReadingPosition)
        expandedReasoning[id] = !(expandedReasoning[id] ?? false)
        bumpSnapshots()
    }

    private func bumpSnapshots() {
        snapshotRevision &+= 1
        commitPresentation()
        objectWillChange.send()
    }

    private var snapshotRevision: UInt64 = 0

    let markdownDetailsState = AgentMarkdownDetailsState()

    ///


    static func group(_ messages: [AgentStreamMessage]) -> [AgentTranscriptRow] {
        AgentTranscriptModel.group(messages)
    }

    let paneGate = AgentPaneGate()
    let transcriptGate = AgentPaneGate()
    private let transcriptChanges = ObservableObjectPublisher()

    ///
    var viewportAnchor: TranscriptViewportAnchor?

    var scrollOffset: CGFloat? {
        didSet { if scrollOffset == nil, !holdsTranscript { displayRevision = revision } }
    }

    @Published var awayFromBottom = false {
        didSet { if awayFromBottom != oldValue { transcriptChanges.send() } }
    }

    /// Explicit return-to-latest intent, consumed by the shared scroll controller.
    @Published var jumpTicket = 0 {
        // An explicit request for latest content overrides this gesture's hold.
        // Merely reaching the bottom with a wheel must not release it.
        didSet {
            if jumpTicket != oldValue {
                displayRevision = revision
                if !commitPresentation() {
                    transcriptChanges.send()
                }
            }
        }
    }

    ///
    @Published private(set) var unseen = TranscriptUnseen() {
        didSet { if unseen != oldValue { transcriptChanges.send() } }
    }

    func markSeen() {
        guard unseen.any else { return }
        unseen = TranscriptUnseen()
    }

    private struct TranscriptMark: Equatable {
        var tailID: UInt64?
        var tailBytes: Int
        var tailVisible: Bool
    }

    private func transcriptMark() -> TranscriptMark {
        let tail = messages.last
        return .init(tailID: tail?.id, tailBytes: tail?.text.utf8.count ?? 0,
                     tailVisible: tail.map(countsAsUnseen) ?? false)
    }

    private func countsAsUnseen(_ message: AgentStreamMessage) -> Bool {
        switch message.role {
        case .tool:
            guard expandedGroups.values.contains(true) else { return false }
        case .reasoning:
            guard expandedReasoning[message.id] == true else { return false }
        case .assistant:
            return message.text.contains { !$0.isWhitespace }
                || !message.images.isEmpty || !(message.files ?? []).isEmpty
        default:
            return true
        }
        // Only explicitly opened activity needs its containing row. Row IDs are
        // ordered; binary search avoids walking every historical tool output.
        let grouped = rows
        var low = 0
        var high = grouped.count
        while low < high {
            let mid = (low + high) / 2
            if grouped[mid].id <= message.id { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return false }
        switch grouped[low - 1] {
        case .tools(let group): return expandedGroups[group.first?.id ?? 0] == true
        case .reasoning: return true
        default: return false
        }
    }

    private func noteUnseen(since before: TranscriptMark) {
        guard scrollOffset != nil else { return }
        var next = unseen
        // Replay can insert older records at the front. Only records beyond the
        // previous tail can be new arrivals, including a batch from panel_delta.
        for message in messages.reversed() {
            if let boundary = before.tailID, message.id <= boundary { break }
            if countsAsUnseen(message) { next.count += 1 }
        }
        if let tail = messages.last, tail.id == before.tailID,
           tail.text.utf8.count > before.tailBytes, countsAsUnseen(tail) {
            if before.tailVisible { next.growing = true }
            else { next.count += 1 }
        }
        guard next != unseen else { return }
        unseen = next
    }

    let sessionID: String
    private let browserHost: (any AgentBrowserHosting)?
    private let computerHost: (any AgentComputerHosting)?
    private var computerHostSent = false
    private var computerHostID = UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
    private var browserHostID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private var browserHostSent = false
    var supportsBrowser: Bool { agentRemote == nil && browserHost?.isAvailable == true && panelCapabilities.values.contains("browser_host") }
    var browserTabIDs: [String] { browserHost?.tabIDs ?? [] }
    func closeBrowserTabs(_ ids: [String]) { browserHost?.closeTabs(ids) }
    func showBrowser() { browserHost?.show() }
    private func connectComputerIfReady() {
        guard agentRemote == nil, computerHost != nil, panelCapabilities.values.contains("computer_host"),
              receivedEvent, !applyingSnapshot, !computerHostSent, let connection else { return }
        computerHostSent = true
        computerHost?.hostID = computerHostID
        computerHost?.reply = { [weak self] response in
            guard let self, let connection = self.connection else { return }
            self.sendBrowserResult(response, through:connection)
        }
        sendJSON(["type":"computer_host","host_id":computerHostID,"enabled":true], through:connection)
    }
    private func disconnectComputer() {
        if computerHostSent, let connection {
            sendJSON(["type":"computer_host","host_id":computerHostID,"enabled":false], through:connection)
        }
        computerHost?.cancel()
        computerHostSent = false
        computerHostID = UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
    }
    private func connectBrowserIfReady() {
        connectComputerIfReady()
        guard supportsBrowser, receivedEvent, !applyingSnapshot, !browserHostSent, let connection else { return }
        browserHostSent = true
        browserHost?.hostID = browserHostID
        browserHost?.reply = { [weak self] response in
            guard let self, let connection = self.connection else { return }
            self.sendBrowserResult(response, through: connection)
        }
        let message = AgentBrowser.connectionMessage(
            hostID: browserHostID, supportedCapabilities: Array(panelCapabilities.values))
        sendJSON(message, through:connection)
    }
    private func disconnectBrowser() {
        disconnectComputer()
        if browserHostSent, let connection { sendJSON(["type":"browser_host","host_id":browserHostID,"enabled":false],through:connection) }
        browserHost?.connectionLost()
        browserHostSent = false
        browserHostID = UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()
    }
    let hostIdentity: String
    let agentTool: String?
    let agentRemote: String?
    let remoteFiles: any RemoteFileReading

    private let transport: any AgentPanelTransport
    private var connection: (any AgentPanelConnection)?
    @Published private(set) var connected = false {
        didSet { if !connected { workspaceTrustPendingID = nil } }
    }
    private enum ConnectionIssue: Equatable { case disconnected, deliveryUnconfirmed }
    private var connectionIssue: ConnectionIssue?
    private var connectionTimeout: Task<Void, Never>?
    private let connectionWait: Duration
    private let deliveryWait: Duration
    private var pending = Data()
    private var seen = Set<UInt64>()
    private var stateSeqs: [StateTrack: UInt64] = [:]
    ///
    ///
    private var toolSeqs: [String: UInt64] { transcript.toolSeqs }
    private var toolIndex: [String: UInt64] { transcript.toolIndex }
    private var assistantItems: [String: UInt64] { transcript.assistantItems }
    private var cancelledTurns: Set<UInt64> { transcript.cancelledTurns }
    private var assistantID: UInt64? { transcript.assistantID }
    private var receivedEvent = false
    private var replicaFloor: UInt64?
    private var replaySent = false
    private var syncEpoch: String?
    private var syncSequence: UInt64 = 0
    private var syncDecoder = PanelSyncDecoder()
    private var applyingSnapshot = false
    private var syncEnabled = true
    private var historyExpanded = false
    private var target: AttachTarget?
    private var hostPowerObserver: AgentHostPowerObserver?
    private var detached = false
    private var reconnectTask: Task<Void, Never>?
    private var historyConnection: (any AgentPanelConnection)?
    private var historyTimeout: Task<Void, Never>?
    private var pendingHistory: [String: Any]?
    private var scrollInteractionActive = false
    private var scrollInteractionJumpTicket = 0
    private var scrollInteractionGeneration: UInt64 = 0
    private var historyRequestID: UUID? { scrollSession.machine.historyRequestID }
    @Published private(set) var historyBefore: UInt64?
    var historyLoading: Bool { scrollSession.machine.historyLoading }
    var historyRequestLoading: Bool { historyLoading && !scrollSession.machine.historyCanRequest }
    @Published private(set) var historyError: String?
    @Published private(set) var historyPrependTicket = 0

    func setScrollInteraction(active: Bool) {
        guard active != scrollInteractionActive else { return }
        // Scrolling at the bottom has the same stable-document requirement as
        // reading above it: growth must not keep resetting AppKit's rubber band.
        if active, displayRowsCache == nil { _ = displayRows }
        if active { scrollInteractionJumpTicket = jumpTicket }
        scrollInteractionActive = active
        scrollInteractionGeneration &+= 1
        guard !active else { return }
        let snapshotKey = SnapshotKey(content: revision, presentation: snapshotRevision)
        let needsRefresh = displayRevision != revision
            || snapshotCache.map { $0.key != snapshotKey } == true
        displayRevision = revision
        let generation = scrollInteractionGeneration
        // Bounds notifications also arrive while LazyVStack is correcting its
        // estimated heights. Publishing here re-enters that same layout pass;
        // an unchanged gesture needs no SwiftUI transaction at all.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.detached, !self.scrollInteractionActive,
                  self.scrollInteractionGeneration == generation else { return }
            if needsRefresh { self.objectWillChange.send() }
        }
    }

    private func configureScrollSession() {
        scrollSession.ownershipChanged = { [weak self] in self?.setScrollInteraction(active: $0) }
        scrollSession.historyChanged = { [weak self] in self?.objectWillChange.send() }
        scrollSession.modelEffect = { [weak self] action in
            guard let self else { return }
            switch action {
            case .requestHistory(let request): self.requestEarlier(request)
            case .cancelHistoryTimeout: self.historyTimeout?.cancel()
            case .cancelHistoryRequest:
                self.historyTimeout?.cancel()
                self.historyConnection?.detach()
                self.historyConnection = nil
                self.pendingHistory = nil
                if self.scrollSession.machine.historyState != .failed { self.historyError = nil }
            case .applyHistory(let request): self.applyHistoryPage(request)
            default: break
            }
        }
    }

    private func failHistory(_ message: String, timedOut: Bool = false) {
        guard let request = historyRequestID, scrollSession.machine.historyCanFail else { return }
        historyError = message
        scrollSession.send(timedOut ? .historyTimedOut(request) : .historyFailed(request))
    }


    init(
        sessionID: String,
        hostIdentity: String,
        taskSessionCreated:UInt64? = nil,
        target: AttachTarget,
        agentTool: String? = nil,
        agentRemote: String? = nil,
        transport: any AgentPanelTransport = LiveAgentPanelTransport(),
        attachmentFiles: any AgentAttachmentReading = AgentAttachmentService(),
        screenshots: any AgentScreenshotCapturing = AgentScreenshotService.shared,
        panelCache: any AgentPanelCaching = AgentPanelCacheStore(),
        browserHost: (any AgentBrowserHosting)? = nil,
        computerHost: (any AgentComputerHosting)? = nil,
        historyReplica: AgentHistoryReplica? = nil,
        historyIdentity: String? = nil,
        remoteFiles: any RemoteFileReading = UnavailableRemoteFiles(),
        connectionWait: Duration = .seconds(10),
        deliveryWait: Duration = .seconds(20),
        quotaModel: SharedQuotaModel? = nil
    ) {
        self.connectionWait = connectionWait
        self.deliveryWait = deliveryWait
        self.quotaModel = quotaModel
        self.transport = transport
        self.panelCache = panelCache
        self.attachmentFiles = attachmentFiles
        self.screenshots = screenshots
        self.browserHost = browserHost
        self.computerHost = computerHost
        self.historyReplica = historyReplica
        self.historyIdentity = historyIdentity
        self.remoteFiles = remoteFiles
        self.sessionID = sessionID
        self.hostIdentity = hostIdentity
        if let created=taskSessionCreated,created>0 {
            taskSourceCreated=created
            let source=sessionID.contains("/") ? sessionID:"local/"+sessionID
            let scope=[historyReplica?.scope ?? Paths.root(),source,String(created)].joined(separator:"\u{1f}")
            backgroundTaskControls.configure(source:source,created:String(created),store:AgentTaskControlFile(root:Paths.root(),scope:scope))
        }
        self.agentTool = agentTool
        self.agentRemote = agentRemote
        attachmentsDir = agentRemote == nil ? AgentAttachmentService.directory(session: sessionID) : nil
        bindComposerDraft()
        if case .direct = target { syncEnabled = false }
        configurePresentation()
        configureScrollSession()
        bindQuotaModel()
        self.target = target
        if agentRemote == nil {
            hostPowerObserver = AgentHostPowerObserver { [weak self] sleeping in
                Task { @MainActor in
                    guard let self, self.agentRemote == nil, self.panelCapabilities.supports(.hostPower), let connection = self.connection else { return }
                    self.sendJSON(["type":"host_power", "sleeping":sleeping], through:connection)
                }
            }
        }
        if agentRemote == nil {
            // Local online sessions read directly from the local broker's plaintext
            // journal/checkpoint without decrypting the encrypted cross-device replica.
            connect(target)
        } else {
            Task { [weak self] in
                guard let self else { return }
                await self.loadCachedPanel()
                guard !self.detached else { return }
                self.connect(target)
            }
        }
    }

    init(probeSessionID: String, taskSessionCreated:UInt64? = nil, agentTool: String? = nil, agentRemote: String? = nil, connection: (any AgentPanelConnection)? = nil,
         screenshots: any AgentScreenshotCapturing = AgentScreenshotService.shared,
         remoteFiles: any RemoteFileReading = UnavailableRemoteFiles(),
         quotaModel: SharedQuotaModel? = nil) {
        connectionWait = .seconds(10)
        deliveryWait = .seconds(20)
        self.quotaModel = quotaModel
        self.remoteFiles = remoteFiles
        transport = LiveAgentPanelTransport()
        panelCache = AgentPanelCacheStore()
        attachmentFiles = AgentAttachmentService()
        self.screenshots = screenshots
        browserHost = nil
        computerHost = nil
        self.connection = connection
        connected = connection != nil
        sessionID = probeSessionID
        hostIdentity = "probe"
        if let created=taskSessionCreated,created>0 {
            taskSourceCreated=created
            let source=probeSessionID.contains("/") ? probeSessionID:"local/"+probeSessionID
            backgroundTaskControls.configure(source:source,created:String(created),store:AgentTaskControlFile(root:Paths.root(),scope:source+"#"+String(created)))
        }
        self.agentTool = agentTool
        self.agentRemote = agentRemote
        attachmentsDir = agentRemote == nil ? AgentAttachmentService.directory(session: probeSessionID) : nil
        configurePresentation()
        configureScrollSession()
        bindQuotaModel()
    }

    private func bindQuotaModel() {
        guard let quotaModel else { return }
        quotaChanges = quotaModel.changes.sink { [weak self] change in
            guard let self else { return }
            switch change {
            case .all:
                self.syncUsageFromQuotaModel()
            case .entry(let key):
                if let agent = self.effectiveQuotaAgent,
                   key == QuotaKey(machine: self.effectiveQuotaMachine, agent: agent) {
                    self.syncUsageFromQuotaModel()
                }
            }
        }
        syncUsageFromQuotaModel()
    }

    private var effectiveQuotaMachine: String {
        agentRemote ?? "local"
    }

    private var effectiveQuotaAgent: String? {
        let raw = (agentName ?? agentTool)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return raw?.isEmpty == false ? raw : nil
    }

    private func syncUsageFromQuotaModel() {
        guard let quotaModel, let agent = effectiveQuotaAgent else { return }
        let next = quotaModel.agentUsage(
            machine: effectiveQuotaMachine,
            agent: agent,
            context: localContextUsage.context,
            runtimeSupportsRefresh: panelCapabilities.supports(.refreshUsage)
        )
        if usage != next {
            usage = next
        }
    }

    private static func extractTurnTokens(_ object: [String: Any]) -> UInt64 {
        func uint(_ raw: Any?) -> UInt64? {
            guard let n = raw as? NSNumber, !(raw is Bool), n.doubleValue.isFinite, n.doubleValue > 0 else { return nil }
            return UInt64(n.doubleValue)
        }
        if let total = uint(object["total_tokens"]) { return total }
        if let usageMap = object["usage"] as? [String: Any] {
            if let total = uint(usageMap["total_tokens"]) { return total }
            let sum = (uint(usageMap["input_tokens"]) ?? 0) + (uint(usageMap["output_tokens"]) ?? 0)
            if sum > 0 { return sum }
        }
        return 0
    }

    func captureTerminalInputForProbe(_ sink: @escaping ([String: Any]) -> Void) {
        precondition(target == nil)
        terminalInputForProbe = sink
    }

    func ingestForProbe(_ line: String) {
        receive(Data((line + "\n").utf8))
        if paneGate.isVisible { commitPresentation() }
    }

    func cachedPanelForProbe() throws -> Data { try JSONEncoder().encode(capturedPanel()) }

    func restorePanelForProbe(_ data: Data) throws {
        installPanel(try JSONDecoder().decode(CachedPanel.self, from: data))
        commitPresentation()
    }

    func restoreReplicaForProbe(_ data: Data) throws {
        installReplica(try JSONDecoder().decode(AgentHistoryPage.self, from: data))
        commitPresentation()
    }

    private func capturedPanel() -> CachedPanel {
        CachedPanel(
            messages: messages,
            busy: busy,
            panelCapabilities: panelCapabilities,
            panelActivity: panelActivity,
            configurationReady: configurationReady,
            ctxAgentConfiguration: ctxAgentConfiguration,
            pendingApproval: pendingApproval,
            pendingUserInput: blockingUserInput,
            asyncUserInputs: asyncUserInputs,
            asyncInputSeqs: asyncInputSeqs,
            error: error,
            workspaceTrustErrorID: workspaceTrustErrorID,
            modelName: modelName,
            cwd: cwd,
            models: models,
            supportsModelRefresh: supportsModelRefresh,
            modelCatalogLoading: modelCatalogLoading,
            modelCatalogMessage: modelCatalogMessage,
            selectedModel: selectedModel,
            selectedEffort: selectedEffort,
            effortCosts: effortCosts,
            effortNotes: effortNotes,
            supportsFiles: supportsFiles,
            supportsImages: supportsImages,
            supportsModelSelect: supportsModelSelect,
            supportsUserInput: supportsUserInput,
            supportsPermissionMode: supportsPermissionMode,
            supportsSteer: supportsSteer,
            supportsSessionApproval: supportsSessionApproval,
            agentName: agentName,
            backgroundTasks: backgroundTasks,
            supportsBackgroundTasks: supportsBackgroundTasks,
            taskRuntimeEpoch:taskRuntimeEpoch,taskControlProvider:taskControlProvider,
            availableCommands: availableCommands,
            permissionModes: permissionModes,
            selectedPermissionMode: selectedPermissionMode,
            usage: usage,
            stateSeqs: stateSeqs,
            toolSeqs: toolSeqs,
            assistantID: assistantID,
            assistantItems: assistantItems,
            toolIndex: toolIndex,
            syncEpoch: syncEpoch,
            syncSequence: syncSequence,
            historyBefore: historyBefore,
            cancelledTurns: cancelledTurns, promptInstance: promptInstance,
            sessionRecoverySequence: transcript.sessionRecoverySequence,
            turnRecoverySequence: transcript.turnRecoverySequence,
            turnStartSequence: transcript.turnStartSequence,
            configurationRecoverySequence: transcript.configurationRecoverySequence)
    }

    nonisolated static let legacyCancelNotices: Set<String> = ["这一轮已停止", "This turn was stopped"]

    /// Session discovery waits in the background; old bridges and saved history may still send this diagnostic.
    nonisolated static let legacySessionDiscoveryNotices: Set<String> = [
        "尚未取得 Claude 的有效进程会话记录，后续消息将等待记录就绪。请完成终端初始化，或升级会话所在机器的 Claude Code 后重开会话。",
        "No valid Claude process session record yet; further messages wait for it. Finish terminal initialization, or upgrade Claude Code on the session's machine and reopen the session."
    ]

    private static let deferredAcpVendors: Set<String> = [
        "antigravity", "opencode", "grok", "minimax", "kimi", "deepseek",
    ]

    static func isConfirmedConfigurationApplied(_ object: [String: Any]) -> Bool {
        if object["provisional"] as? Bool == true { return false }
        if let source = object["source"] as? String,
           deferredAcpVendors.contains(source),
           object["model"] == nil {
            return false
        }
        return true
    }

    static func claudeNotification(_ message: AgentStreamMessage, agent: String?) -> AgentStreamMessage {
        guard agent == "claude", message.role == .user, message.requestID == nil, message.images.isEmpty,
              (message.files ?? []).isEmpty,
              let notice = ClaudeTaskNotification.notice(message.text)
                ?? (message.literalUserText == true ? nil : ClaudeContextCompaction.notice(message.text)) else { return message }
        return .init(id: message.id, role: .notice, text: notice)
    }

    private func installPanel(_ value: CachedPanel) {
        promptInstance = value.promptInstance
        let (restoredMessages, restoredCancelled) = Self.historyMessages(value)
        transcript.restoreIndexes(tools: value.toolIndex, phases: value.toolSeqs,
                                  assistants: value.assistantItems, activeAssistant: value.assistantID,
                                  cancelled: restoredCancelled,
                                  sessionRecovery: max(value.sessionRecoverySequence ?? 0, value.stateSeqs[.session] ?? 0),
                                  turnRecovery: value.turnRecoverySequence ?? 0,
                                  turnStart: value.turnStartSequence ?? (value.busy ? value.turnRecoverySequence ?? 0 : 0),
                                  configurationRecovery: value.configurationRecoverySequence ?? 0)
        transcript.replaceMessages(restoredMessages)
        transcript.settleCancelledTools()
        for message in messages { reconcileLocalPrompt(message, epoch: value.syncEpoch) }
        busy = value.busy
        panelActivity = value.panelActivity ?? AgentPanelActivity()
        var legacyFeatures: [String] = []
        configurationReady = value.configurationReady
        ctxAgentConfiguration = value.ctxAgentConfiguration
        pendingApproval = value.pendingApproval
        pendingUserInput = value.pendingUserInput
        asyncUserInputs = value.asyncUserInputs ?? []
        if value.agentName == "claude" {
            asyncUserInputs.removeAll { $0.terminalIsRunning }
            if pendingUserInput?.terminalIsRunning == true { pendingUserInput = nil }
        }
        asyncInputSeqs = value.asyncInputSeqs ?? [:]
        // Older caches may contain native terminal dialogs in the async queue.
        // Reclassify the latest recognized screen after decoding, without
        // disturbing unrelated asynchronous questions.
        if blockingUserInput == nil,
           let dialog = asyncUserInputs.filter(\.terminalRequiresResponse)
            .max(by: { (asyncInputSeqs[$0.id] ?? 0) < (asyncInputSeqs[$1.id] ?? 0) }) {
            pendingUserInput = dialog
        }
        asyncUserInputs.removeAll(where: \.terminalRequiresResponse)
        let restoredError = value.agentName == "claude" && value.error == ClaudeTerminalActivity.pageChangedMessage ? nil : value.error
        let isClearableRecoverable: (AgentStreamMessage) -> Bool = { message in
            guard let kind = AgentRecoverableError.classify(reason: message.errorReason, message: message.text) else { return false }
            return kind == .runtimeExited || kind == .authRequired || kind == .transientError || kind == .quotaExhausted
        }
        if let restoredError,
           restoredMessages.contains(where: { $0.role == .error && $0.text == restoredError && isClearableRecoverable($0) }),
           !transcript.rows.contains(where: {
               if case .error(let m) = $0 { return m.text == restoredError && isClearableRecoverable(m) }
               return false
           }) {
            error = nil
            errorClearsOnTurnCompletion = false
        } else {
            error = restoredError
            let restoredKind = restoredError.flatMap { text in
                restoredMessages.last(where: { $0.role == .error && $0.text == text })
                    .flatMap { AgentRecoverableError.classify(reason: $0.errorReason, message: $0.text) }
            }
            errorClearsOnTurnCompletion = restoredKind == .runtimeExited || restoredKind == .transientError || restoredKind == .authRequired
                || restoredKind == .quotaExhausted
            if restoredError != nil && (!value.configurationReady || restoredKind == .authRequired) {
                configurationError = true
            }
        }
        workspaceTrustErrorID = value.workspaceTrustErrorID == pendingApproval?.id ? value.workspaceTrustErrorID : nil
        modelName = value.modelName
        cwd = value.cwd
        models = value.models
        if value.supportsModelRefresh ?? false { legacyFeatures.append(AgentPanelCapabilities.Feature.refreshModels.rawValue) }
        modelCatalogLoading = value.modelCatalogLoading ?? false
        modelCatalogMessage = value.modelCatalogMessage ?? ""
        selectedModel = value.selectedModel
        selectedEffort = value.selectedEffort
        effortCosts = value.effortCosts
        effortNotes = value.effortNotes
        if value.supportsFiles ?? false { legacyFeatures.append(AgentPanelCapabilities.Feature.files.rawValue) }
        if value.supportsImages { legacyFeatures.append(AgentPanelCapabilities.Feature.images.rawValue) }
        if value.supportsModelSelect { legacyFeatures.append(AgentPanelCapabilities.Feature.modelSelect.rawValue) }
        if value.supportsUserInput { legacyFeatures.append(AgentPanelCapabilities.Feature.userInput.rawValue) }
        if value.supportsPermissionMode { legacyFeatures.append(AgentPanelCapabilities.Feature.permissionMode.rawValue) }
        if value.supportsSteer { legacyFeatures.append(AgentPanelCapabilities.Feature.steer.rawValue) }
        if !value.supportsSessionApproval { legacyFeatures.append("approval_once_only") }
        agentName = value.agentName
        backgroundTasks = value.backgroundTasks ?? []
        if value.supportsBackgroundTasks ?? false { legacyFeatures.append(AgentPanelCapabilities.Feature.backgroundTasks.rawValue) }
        panelCapabilities = value.panelCapabilities ?? AgentPanelCapabilities(session: ["agent": value.agentName ?? "", "capabilities": legacyFeatures])
        permissionModes = value.permissionModes
        availableCommands = value.availableCommands ?? []
        selectedPermissionMode = value.selectedPermissionMode
        usage = value.usage
        localContextUsage = AgentUsage(context: value.usage.context)
        if quotaModel != nil { syncUsageFromQuotaModel() }
        taskRuntimeEpoch=value.taskRuntimeEpoch;taskControlProvider=value.taskControlProvider
        projectTaskRuntime()
        stateSeqs = value.stateSeqs
        syncEpoch = value.syncEpoch
        syncSequence = value.syncSequence
        latestEventSequence = max(syncSequence, max(messages.last?.id ?? 0, stateSeqs.values.max() ?? 0))
        historyBefore = value.historyBefore
        scrollSession.send(.historyReset(hasEarlier: historyBefore != nil))
        seen.removeAll()
        if let seq = stateSeqs[.session] { resetSessionActivity(seq) }
        if let seq = stateSeqs[.turn] {
            transcript.settleSubtasks(seq, as: aborted(seq) ? .interrupted : .unavailable)
        }
        transcript.identifyTerminalActivities(agent: agentName, turnBoundary: stateSeqs[.turn])
    }

    /// Archive previews read the saved transcript without connecting to or restarting an agent.
    static func archivedMessages(sessionID: String, access: AgentHistoryAccess? = nil) async -> [AgentStreamMessage] {
        let target = AttachTarget.viaBroker(socket: Paths.brokerSocket(), session: sessionID)
        let prefix = access.map { $0.replica.scope + "/" } ?? ""
        let identity = "\(prefix)\(String(describing: target))/\(sessionID)"
        if let access, let page = try? await access.replica.cachedLatest(identity: access.identity) {
            let preview = AgentStreamModel(probeSessionID: sessionID)
            preview.readOnlyHistory = true; preview.installReplica(page)
            return preview.messages
        }
        guard let value = await AgentPanelCacheStore().load(identity: identity, as: CachedPanel.self),
              value.version == 1 else { return [] }
        return value.messages.map { Self.claudeNotification($0, agent: value.agentName) }
            .map { value.agentName == "codex" ? AgentTranscriptModel.legacyBrowserActivity($0) : $0 }
            .filter { !($0.role == .notice && (Self.legacyCancelNotices.contains($0.text) || Self.legacySessionDiscoveryNotices.contains($0.text))) }
            .map(AgentTranscriptModel.restoreTeamMessage)
    }

    private let panelCache: any AgentPanelCaching

    static func historyPreview(session: Session, access: AgentHistoryAccess?, reason: String = "Origin machine offline") -> AgentStreamModel {
        let model = AgentStreamModel(probeSessionID: session.id, agentTool: session.agentTool, agentRemote: session.origin?.name)
        model.readOnlyHistory = true
        model.target = .viaBroker(socket: session.origin?.socket ?? Paths.brokerSocket(), session: session.rawID)
        model.historyReplica = access?.replica; model.historyIdentity = access?.identity
        model.bindComposerDraft()
        Task { [weak model] in
            guard let model else { return }
            await model.loadCachedPanel()
            model.busy = false; model.pendingApproval = nil; model.pendingUserInput = nil
            guard let access else { model.historySyncStatus = L10n.tr("%@. Showing locally cached history.", reason); return }
            do {
                if let page = try await access.replica.refreshLatest(identity: access.identity) { model.installReplica(page) }
                model.historySyncStatus = model.messages.isEmpty ? "No synced history yet; available once the origin machine is reachable" : L10n.tr("Showing synced history · %@", reason)
                try await access.replica.flush(identity: access.identity)
            } catch { model.historySyncStatus = "Sync unavailable; showing cached data" }
        }
        return model
    }
    private func installReplica(_ page: AgentHistoryPage) {
        if syncEpoch == page.epoch, page.sequence <= syncSequence { return }
        if let syncEpoch, syncEpoch != page.epoch, !AgentHistoryPage.isNewerEpoch(page.epoch, than: syncEpoch) { return }
        // Replay an older base and all of its deltas away from the visible
        // model. Only the complete page may replace the current projection.
        let staged = AgentStreamModel(probeSessionID: sessionID)
        staged.replayingReplica = true
        for frame in page.frames { staged.consume(Data(frame.utf8)) }
        guard staged.syncEpoch == page.epoch, staged.syncSequence == page.sequence else { return }
        replicaFloor = max(replicaFloor ?? 0, page.upper)
        replicaSeeded = true
        installGoPoolPanel(staged)
        historyExpanded = false; pendingHistory = nil; historyError = nil
        historyConnection?.detach(); historyConnection = nil
        historyTimeout?.cancel()
        receivedEvent = true
        reconnectDelay = 1
        sendConfigurationIfReady()
        connectBrowserIfReady()
        if !replayingReplica { verifyPendingDelivery() }
        if readOnlyHistory { busy = false; pendingApproval = nil; pendingUserInput = nil; asyncUserInputs = [] }
    }
    private func installGoPoolPanel(_ staged: AgentStreamModel) {
        if taskRuntimeEpoch != staged.taskRuntimeEpoch {
            if profileRequest != nil { configurationConnectionLost() }
            lastProfileID = nil
            goPoolSequence = 0
            goPool = nil
        }
        installPanel(staged.capturedPanel())
        if staged.goPoolSequence >= goPoolSequence {
            goPool = staged.goPool
            goPoolSequence = staged.goPoolSequence
        }
    }

    private func recordReplica(_ object: [String: Any], rawData: Data? = nil, after: UInt64? = nil, before: UInt64? = nil, refreshWindow: Bool = true) {
        guard !replayingReplica, !readOnlyHistory, object["cached_upper"] == nil,
              let replica = historyReplica, let identity = historyIdentity,
              let data = rawData ?? (try? JSONSerialization.data(withJSONObject: object)) else { return }
        replicaReceipts.append(.init(envelope: data, after: after, before: before))
        if refreshWindow, object["type"] as? String == "panel_delta",
           (object["events"] as? [[String: Any]] ?? []).contains(where: { ["turn_completed", "turn_cancelled", "turn_failed"].contains($0["type"] as? String ?? "") }) {
            replicaSnapshotTask?.cancel()
            replicaSnapshotTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                self?.refreshReplicaWindow()
            }
        }
        if replicaWrite == nil {
            replicaWrite = Task { [weak self] in
                guard let self else { return }
                while !self.replicaReceipts.isEmpty {
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled, self.historyReplica === replica else { return }
                    let batch = self.replicaReceipts; self.replicaReceipts.removeAll()
                    do {
                        try await replica.recordBatch(identity: identity, receipts: batch)
                        await replica.scheduleFlush(identity: identity)
                        guard self.historyReplica === replica, self.historyIdentity == identity else { return }
                        self.historySyncStatus = nil
                    } catch {
                        guard self.historyReplica === replica, self.historyIdentity == identity else { return }
                        self.historySyncStatus = "Couldn't save the history copy; reopen the session to retry"
                    }
                }
                self.replicaWrite = nil
            }
        }
    }

    /// Ask the source for its bounded recent window after a turn. Older cached
    /// ranges stay in the index; a long open tab must not turn the first download
    /// on another device into its entire accumulated transcript.
    private func refreshReplicaWindow() {
        guard let target, !detached, let replica = historyReplica, replicaSnapshotConnection == nil else { return }
        replicaSnapshotGeneration &+= 1
        let generation = replicaSnapshotGeneration
        replicaSnapshotBuffer = Data(); replicaSnapshotDecoder = PanelSyncDecoder()
        do {
            replicaSnapshotConnection = try transport.connect(target: target, agentSync: AgentSyncRequest(),
                onOutput: { [weak self] data, _ in
                    Task { @MainActor in
                        guard let self, self.replicaSnapshotGeneration == generation, self.historyReplica === replica else { return }
                        self.replicaSnapshotBuffer.append(data)
                        while let end = self.replicaSnapshotBuffer.firstIndex(of: 0x0A) {
                            let line = self.replicaSnapshotBuffer.subdata(in: self.replicaSnapshotBuffer.startIndex..<end)
                            self.replicaSnapshotBuffer.removeSubrange(self.replicaSnapshotBuffer.startIndex...end)
                            do {
                                if let decoded = try self.replicaSnapshotDecoder.acceptParsed(line) {
                                    if decoded.object["type"] as? String == "panel_snapshot" {
                                        self.recordReplica(decoded.object, rawData: decoded.data, refreshWindow: false)
                                    }
                                    self.finishReplicaSnapshot(); return
                                }
                            } catch { self.finishReplicaSnapshot(); return }
                        }
                    }
                }, onExit: { [weak self] _ in
                    Task { @MainActor in if self?.replicaSnapshotGeneration == generation { self?.finishReplicaSnapshot() } }
                }, onClose: { [weak self] in
                    Task { @MainActor in if self?.replicaSnapshotGeneration == generation { self?.finishReplicaSnapshot() } }
                }, onError: { [weak self] _ in
                    Task { @MainActor in if self?.replicaSnapshotGeneration == generation { self?.finishReplicaSnapshot() } }
                })
            replicaSnapshotTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, self?.replicaSnapshotGeneration == generation else { return }
                self?.finishReplicaSnapshot()
            }
        } catch { finishReplicaSnapshot() }
    }
    private func finishReplicaSnapshot() {
        replicaSnapshotGeneration &+= 1
        replicaSnapshotTimeout?.cancel(); replicaSnapshotTimeout = nil
        replicaSnapshotConnection?.detach(); replicaSnapshotConnection = nil
        replicaSnapshotBuffer = Data()
    }
    private var panelCacheIdentity: String {
        "\(historyReplica.map { $0.scope + "/" } ?? "")\(target.map { String(describing: $0) } ?? "probe")/\(sessionID)"
    }
    private func loadCachedPanel() async {
        if let replica = historyReplica, let identity = historyIdentity {
            let page = await Task.detached(priority: .userInitiated) {
                try? replica.cachedLatestSnapshot(identity: identity)
            }.value
            if let page, !page.frames.isEmpty, !detached {
                installReplica(page)
                return
            }
        }
        if let value = await panelCache.load(identity: panelCacheIdentity, as: CachedPanel.self),
           value.version == 1, !detached { installPanel(value) }
    }

    private var cacheSaveTask: Task<Void, Never>?
    private func saveCachedPanel() {
        cacheSaveTask?.cancel()
        cacheSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.persistCachedPanel()
        }
    }
    private func persistCachedPanel() {
        guard historyReplica == nil else { return }
        guard syncEpoch != nil, !historyExpanded else { return }
        panelCache.save(capturedPanel(), identity: panelCacheIdentity)
    }

    private func applyPanelSync(_ object: [String: Any], rawData: Data? = nil, historyRequest: UUID? = nil) {
        let previousReplicaSequence = syncSequence
        guard object["version"] as? Int == 1,
              let epoch = object["epoch"] as? String,
              let sequence = (object["sequence"] as? NSNumber)?.uint64Value,
              let events = object["events"] as? [[String: Any]] else {
            error = "Session snapshot format not supported"; return
        }
        let type = object["type"] as? String
        if type == "panel_history" {
            guard epoch == syncEpoch else {
                if let historyRequest, historyRequestID == historyRequest {
                    failHistory("Session history updated; reload")
                }
                return
            }
            let machine = scrollSession.machine
            if let historyRequest {
                guard machine.acceptsHistoryPage(historyRequest) else { return }
            } else {
                guard machine.acceptsOfferedHistory else { return }
            }
            recordReplica(object, rawData: rawData, before: historyBefore)
            pendingHistory = object
            let request = historyRequest ?? UUID()
            let ready = sequence <= syncSequence
            scrollSession.send(historyRequest == nil
                ? .historyPageOffered(request, sequenceReady: ready)
                : .historyPageReceived(request, sequenceReady: ready))
            return
        }
        if type == "panel_snapshot" {
            if epoch == syncEpoch, sequence < syncSequence { return }
            if let syncEpoch, syncEpoch != epoch {
                workspaceTrustPendingID = nil
                stopTerminalNavigation()
                markLocalPromptsUnconfirmed()
            }
            let staged = AgentStreamModel(probeSessionID: sessionID)
            staged.applyingSnapshot = true
            if let identity = (object["state"] as? [[String:Any]])?.first(where: { $0["type"] as? String == "session_started" }) {
                staged.agentName = identity["agent"] as? String
            }
            for event in events {
                staged.consume(event)
            }
            let rows = staged.messages
            staged.pendingApproval = nil; staged.pendingUserInput = nil
            staged.asyncUserInputs = []; staged.asyncInputSeqs = [:]
            staged.seen.removeAll()
            staged.stateSeqs.removeValue(forKey: .approval)
            staged.stateSeqs.removeValue(forKey: .userInput)
            for event in object["state"] as? [[String: Any]] ?? [] {
                staged.consume(event)
            }
            // Snapshot rows precede session capabilities in the separate state section.
            if let latest = events.last(where: { $0["type"] as? String == "go_pool_snapshot" }),
               let seq = (latest["seq"] as? NSNumber)?.uint64Value {
                staged.receiveGoPool(latest, seq: seq)
            }
            staged.transcript.replaceMessages(rows)
            staged.syncEpoch = epoch; staged.syncSequence = sequence
            staged.historyBefore = (object["before"] as? NSNumber)?.uint64Value
            installGoPoolPanel(staged)
            for event in events+(object["state"] as? [[String:Any]] ?? []) {backgroundTaskControls.ingest(event)}
            historyExpanded = false; pendingHistory = nil
            historyError = nil
            historyConnection?.detach(); historyConnection = nil
            historyTimeout?.cancel()
            if historyReplica != nil { replicaSeeded = true }
        } else {
            guard epoch == syncEpoch else { error = "Session delta doesn't match the cache"; return }
            guard sequence >= syncSequence else { return }
            applyingSnapshot = true
            for event in events where ((event["seq"] as? NSNumber)?.uint64Value ?? 0) > syncSequence {
                consume(event)
            }
            applyingSnapshot = false
            syncSequence = sequence
            seen.removeAll()
        }
        let isNoOpDelta = type == "panel_delta" && events.isEmpty && sequence == previousReplicaSequence
        if !isNoOpDelta {
            recordReplica(object, rawData: rawData, after: type == "panel_delta" ? previousReplicaSequence : nil)
        }
        if !replayingReplica {
            liveHistoryReceived = true

        }
        // A delta can contain several old screens followed by the current one.
        // Only act on the fully applied live state, never on an intermediate row.
        if let input = pendingUserInput { advanceTerminalNavigation(input) }
        else if navigatingTerminalMenu { stopTerminalNavigation() }
        receivedEvent = true
        reconnectDelay = 1
        sendConfigurationIfReady()
        connectBrowserIfReady()
        if !busy { saveCachedPanel() }
        if let page = pendingHistory, let request = historyRequestID,
           ((page["sequence"] as? NSNumber)?.uint64Value ?? .max) <= syncSequence {
            scrollSession.send(.historySequenceReady(request))
        }
    }

    private func refreshApprovalArguments(from source: AgentTranscriptModel) {
        guard let approval = pendingApproval, approval.rawInput == nil,
              let input = source.rawToolArguments(callID: approval.callID, name: approval.name) else { return }
        pendingApproval?.rawInput = input
    }

    private func applyHistoryPage(_ request: UUID) {
        guard historyRequestID == request, let page = pendingHistory,
              let events = page["events"] as? [[String: Any]] else { return }
        let older = AgentStreamModel(probeSessionID: sessionID)
        older.applyingSnapshot = true
        older.agentName = agentName
        for event in events {
            older.consume(event)
        }
        let upper = (page["cached_upper"] as? NSNumber)?.uint64Value ?? .max
        transcript.mergeHistory(from: older.transcript, before: upper)
        refreshApprovalArguments(from: older.transcript)
        transcript.identifyTerminalActivities(agent: agentName, turnBoundary: stateSeqs[.turn])
        if let seq = stateSeqs[.session] { resetSessionActivity(seq) }
        historyBefore = (page["before"] as? NSNumber)?.uint64Value
        historyPrependTicket &+= 1
        historyError = nil
        historyExpanded = true
        pendingHistory = nil
        historyTimeout?.cancel()
        scrollSession.send(.historyApplied(request, hasEarlier: historyBefore != nil, revision: revision))
    }

    func loadEarlier() {
        guard historyBefore != nil, syncEpoch != nil, target != nil else { return }
        // The controller already records the reading position on navigation.
        // Do not manufacture a top anchor while following a short transcript,
        // or when a cache miss returns after a jump back to the end.
        scrollSession.send(.historyRequested(UUID()))
    }

    // Decode cached frames off the UI thread. Transfer the fresh dictionary once.
    private nonisolated static func cachedHistory(
        _ replica: AgentHistoryReplica, identity: String, epoch: String, before: UInt64,
        sequence: UInt64, readOnly: Bool
    ) async -> sending [String: Any]? {
        if let page = try? await replica.page(identity: identity, epoch: epoch, before: before,
                                              sequence: sequence, refresh: readOnly),
           let object = try? page.historyObject(before: before, at: sequence) {
            return object
        }
        guard readOnly, let older = try? await replica.previousPage(identity: identity, epoch: epoch,
                                                                    before: before, sequence: sequence) else { return nil }
        return try? older.historyObject(before: before, at: sequence, gapUntil: before)
    }

    private func requestEarlier(_ requestID: UUID) {
        guard let before = historyBefore, let epoch = syncEpoch, target != nil else {
            failHistory("Session not ready yet; retry")
            return
        }
        if let replica = historyReplica, let identity = historyIdentity {
            Task { [weak self, syncSequence, readOnlyHistory] in
                let object = await Self.cachedHistory(replica, identity: identity, epoch: epoch, before: before,
                                                      sequence: syncSequence, readOnly: readOnlyHistory)
                guard let self, self.historyRequestID == requestID, self.syncEpoch == epoch,
                      self.historyBefore == before else { return }
                if let object, self.historyReplica === replica, self.historyIdentity == identity {
                    self.applyPanelSync(object, historyRequest: requestID)
                } else if self.readOnlyHistory {
                    self.failHistory("Unsynced history here; connect the origin machine to keep loading")
                } else {
                    self.requestEarlierFromHost(requestID)
                }
            }
            return
        }
        if readOnlyHistory { failHistory("Earlier history isn't cached; connect the origin machine to read it"); return }
        requestEarlierFromHost(requestID)
    }
    private func requestEarlierFromHost(_ requestID: UUID) {
        guard let before = historyBefore, let epoch = syncEpoch, let target else { return }
        historyConnection?.detach()
        historyError = nil
        // Decode fragmented pages on the connection's read queue, just like live
        // output. A retired request cannot contribute fragments to its successor.
        let reader = StreamEnvelopeReader()
        historyTimeout?.cancel()
        historyTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self, self.historyRequestID == requestID, self.historyLoading else { return }
            self.failHistory("Loading earlier messages timed out; retry", timedOut: true)
        }
        do {
            historyConnection = try transport.connect(target: target,
                agentSync: AgentSyncRequest(epoch: epoch, before: before),
                onOutput: { [weak self] data, _ in
                    let items = reader.feed(data).items
                    guard !items.isEmpty else { return }
                    let decoded = UncheckedSendableBox(items)
                    Task { @MainActor in
                        guard let self, self.historyRequestID == requestID, self.syncEpoch == epoch, self.historyBefore == before else { return }
                        for item in decoded.value {
                            switch item {
                            case .decodeError(let message):
                                self.failHistory(L10n.tr("Could not load history: %@", message))
                                return
                            case .message(let data, let object):
                                if object["type"] as? String == "panel_error" {
                                    self.failHistory(object["message"] as? String ?? "Failed to load history")
                                    return
                                }
                                self.applyPanelSync(object, rawData: data, historyRequest: requestID)
                            }
                        }
                    }
                }, onExit: { _ in }, onClose: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.historyRequestID == requestID, self.syncEpoch == epoch, self.historyBefore == before else { return }
                        if self.historyLoading && self.pendingHistory == nil {
                            self.failHistory("Connection dropped while loading earlier messages")
                        }
                        self.historyConnection = nil
                    }
                }, onError: { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.historyRequestID == requestID, self.syncEpoch == epoch,
                              self.historyBefore == before, self.pendingHistory == nil else { return }
                        self.failHistory(message)
                    }
                })
        } catch { failHistory(L10n.tr("Could not load history: %@", error.localizedDescription)) }
    }

    private var reconnectDelay: Double = 1
    private var promptInstance: String?
    @Published private(set) var recoveryLabel: String?
    private var recoverySerial: UInt64 = 0
    private var recoveryFailure: String?
    private var errorClearsOnTurnCompletion = false
    private var deliveryVerification: Task<Void, Never>?
    private var deliveryVerificationID: UUID?

    private func verifyPendingDelivery() {
        guard !localPrompts.isEmpty, !detached, connected, recoveryLabel == nil,
              deliveryVerification == nil,
              panelCapabilities.values.contains("prompt_receipts_v1") else { return }
        let generation = connectionGeneration
        let ids = localPrompts.filter { !$0.abandoned && $0.checkedGeneration != generation }.compactMap { $0.message.requestID }
        guard !ids.isEmpty else { return }
        for index in localPrompts.indices where ids.contains(localPrompts[index].message.requestID ?? "") {
            localPrompts[index].checkedGeneration = generation
        }
        let verificationID = UUID()
        deliveryVerificationID = verificationID
        deliveryVerification = Task { [weak self] in
            defer {
                if self?.deliveryVerificationID == verificationID {
                    self?.deliveryVerification = nil; self?.deliveryVerificationID = nil
                    self?.verifyPendingDelivery()
                }
            }
            var delay: Double = 0
            while true {
                if delay > 0 { do { try await Task.sleep(for: .seconds(delay)) } catch { return } }
                guard let self, !Task.isCancelled, !self.detached, self.connected,
                      self.connectionGeneration == generation,
                      self.recoveryLabel == nil, !self.localPrompts.isEmpty,
                      self.localPrompts.contains(where: { !$0.abandoned && ids.contains($0.message.requestID ?? "") }),
                      let connection = self.connection else { return }
                for prompt in self.localPrompts {
                    if !prompt.abandoned, let id = prompt.message.requestID, ids.contains(id) {
                        var query: [String: Any] = ["type": "prompt_status", "request_id": id]
                        if let instance = prompt.instance { query["instance"] = instance }
                        self.sendJSON(query, through: connection)
                    }
                }
                delay = delay == 0 ? 1 : min(30, delay * 2)
            }
        }
    }

    private func acceptDeliveryStatus(_ object: [String: Any]) {
        guard let id = object["request_id"] as? String,
              let index = localPrompts.firstIndex(where: { $0.message.requestID == id }) else { return }
        if object["status"] as? String == "accepted",
           let event = object["event"] as? [String: Any],
           event["request_id"] as? String == id,
           let data = try? JSONSerialization.data(withJSONObject: event) {
            consume(data)
        } else if object["status"] as? String == "not_received",
                  connected, configurationReady, recoveryLabel == nil,
                  let instance = localPrompts[index].instance,
                  !localPrompts[index].abandoned,
                  object["instance"] as? String == instance, promptInstance == instance,
                  panelCapabilities.values.contains("prompt_receipts_v1"),
                  !localPrompts[index].retransmitted,
                  let payload = localPrompts[index].payload, let connection {
            // Only an authoritative negative receipt permits retransmission.
            // The runtime durably deduplicates this exact ID and payload.
            localPrompts[index].retransmitted = true
            sendJSON(payload, through: connection)
        }
    }

    var canEndDeliveryWait: Bool {
        recoveryLabel == nil && localPrompts.contains { !$0.abandoned && $0.message.deliveryStatus == .unconfirmed }
    }

    func endDeliveryWait() {
        for index in localPrompts.indices where localPrompts[index].message.deliveryStatus == .unconfirmed {
            localPrompts[index].abandoned = true
        }
        if connectionIssue == .deliveryUnconfirmed { connectionIssue = nil; composer.presentConnectionError(nil) }
    }

    private func reportConnectionLoss(_ summary: String, details: String? = nil) {
        connected = false
        connectionTimeout?.cancel()
        markLocalPromptsUnconfirmed()
        // EOF following a specific rejection must not replace its diagnostic.
        if connectionIssue == .disconnected, details == nil { return }
        connectionIssue = .disconnected
        let next = localPrompts.isEmpty
            ? "Draft and attachments are kept; send once the connection returns."
            : "Reconnecting automatically and verifying delivery; the original message and draft are kept."
        composer.presentConnectionError(summary + next + (details.map { "：\n" + $0 } ?? ""))
    }

    private func connectionResponded() {
        guard !detached, target != nil, connection != nil else { return }
        if !connected { connected = true }
        connectionTimeout?.cancel()
        connectionTimeout = nil
        reconnectDelay = 1
        if connectionIssue == .disconnected {
            connectionIssue = nil
            composer.presentConnectionError(nil)
            if localPrompts.contains(where: { !$0.abandoned }) { reportUnconfirmedDelivery() }
        }
    }

    private func reportUnconfirmedDelivery() {
        // A missing runtime receipt is not proof that the remote machine is offline.
        guard connectionIssue != .disconnected, localPrompts.contains(where: { !$0.abandoned }) else { return }
        connectionIssue = .deliveryUnconfirmed
        composer.presentConnectionError("Verifying delivery automatically; the original message and draft are kept.")
    }

    /// Reconnect the original session; execution input is never replayed here.
    func reconnect() {
        guard !detached, let target else { return }
        reconnectTask?.cancel()
        connectionTimeout?.cancel()
        deliveryVerification?.cancel(); deliveryVerification = nil
        connectionGeneration &+= 1
        disconnectBrowser()
        connection?.detach()
        connection = nil
        connected = false
        markLocalPromptsUnconfirmed()
        connect(target)
    }

    private func scheduleReconnect() {
        guard !detached else { return }
        reconnectTask?.cancel()
        let delay = reconnectDelay
        reconnectDelay = min(30, reconnectDelay * 2)
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.detached, let target = self.target else { return }
            self.connect(target)
        }
    }

    private final class StreamEnvelopeReader: @unchecked Sendable {
        enum Item {
            case message(data: Data, object: [String: Any])
            case decodeError(String)
        }

        private let lock = NSLock()
        private var pending = Data()
        private var decoder = PanelSyncDecoder()
        private var lastWatchdogBump: ContinuousClock.Instant?

        func feed(_ data: Data) -> (items: [Item], hadActivity: Bool, bumpWatchdog: Bool) {
            lock.lock()
            defer { lock.unlock() }
            guard !data.isEmpty else { return ([], false, false) }
            pending.append(data)
            var cursor = pending.startIndex
            var items: [Item] = []
            while let newline = pending[cursor...].firstIndex(of: 0x0A) {
                let line = pending.subdata(in: cursor ..< newline)
                cursor = pending.index(after: newline)
                do {
                    if let decoded = try decoder.acceptParsed(line) {
                        items.append(.message(data: decoded.data, object: decoded.object))
                    }
                } catch {
                    items.append(.decodeError(error.localizedDescription))
                }
            }
            if cursor > pending.startIndex {
                pending.removeSubrange(pending.startIndex ..< cursor)
            }
            let now = ContinuousClock.now
            let bump: Bool
            if !items.isEmpty {
                lastWatchdogBump = now
                bump = true
            } else if let last = lastWatchdogBump, now - last < .milliseconds(500) {
                bump = false
            } else {
                lastWatchdogBump = now
                bump = true
            }
            return (items, true, bump)
        }
    }

    private func connect(_ target: AttachTarget) {
        liveHistoryReceived = false
        connected = false
        connectionTimeout?.cancel()
        connectionGeneration &+= 1
        let generation = connectionGeneration
        nativeLiveRelay.begin(generation:generation)
        let envelopeReader = StreamEnvelopeReader()
        let relay = nativeLiveRelay
        do {
            let canResume = syncEpoch != nil && (historyReplica == nil || replicaSeeded)
            connection = try transport.connect(
                target: target,
                agentSync: syncEnabled ? AgentSyncRequest(after: canResume ? syncSequence : nil, epoch: syncEpoch) : nil,
                onOutput: { [weak self] data, _ in
                    let parsed = envelopeReader.feed(data)
                    let relayData = relay.hasObservers ? data : nil
                    guard !parsed.items.isEmpty || relayData != nil || parsed.bumpWatchdog else { return }
                    let boxed = UncheckedSendableBox(parsed.items)
                    Task { @MainActor in
                        guard let self, self.connectionGeneration == generation else { return }
                        if let relayData {
                            self.nativeLiveRelay.append(relayData, generation: generation)
                        }
                        self.receiveDecoded(boxed.value, hadActivity: parsed.hadActivity)
                    }
                },
                onExit: { [weak self] code in
                    Task { @MainActor in
                        guard self?.connectionGeneration == generation else { return }
                        self?.nativeLiveRelay.end(generation:generation)
                        self?.stopTerminalNavigation()
                        self?.connected = false
                        self?.connectionTimeout?.cancel()
                        self?.backgroundTaskControls.unknown(detail:"Connection lost and the original control is unconfirmed; verify the original request only")
                        self?.markLocalPromptsUnconfirmed()
                        self?.disconnectBrowser()
                        self?.configurationConnectionLost()
                        self?.busy = false
                        self?.pendingApproval = nil
                        self?.pendingUserInput = nil
                        self?.recoveryLabel = nil
                        self?.detached = true
                        self?.saveCachedPanel()
                        if code != 0 { self?.error = self?.recoveryFailure ?? self?.error ?? L10n.tr("Agent exited (%lld)", Int64(code)) }
                    }
                },
                onClose: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.connectionGeneration == generation, !self.detached else { return }
                        self.nativeLiveRelay.end(generation:generation)
                        self.stopTerminalNavigation()
                        self.reportConnectionLoss(self.agentRemote == nil ? "Session connection lost; reconnecting." : "Remote session connection lost; reconnecting.")
                        self.backgroundTaskControls.unknown(detail:"Connection lost and the original control is unconfirmed; verify the original request only")
                        self.disconnectBrowser()
                        self.configurationConnectionLost()
                        self.scheduleReconnect()
                    }
                },
                onError: { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.connectionGeneration == generation else { return }
                        self.markLocalPromptsUnconfirmed()
                        if message.contains("unknown variant") && message.contains("attach_agent") {
                            self.syncEnabled = false
                            self.installPanel(AgentStreamModel(probeSessionID: self.sessionID).capturedPanel())
                        } else {
                            self.reportConnectionLoss(self.agentRemote == nil ? "Can't connect to the session; reconnecting." : "Can't connect to the remote session; reconnecting.", details: message)
                        }
                    }
                }
            )
            pending = Data()
            syncDecoder = PanelSyncDecoder()
            replaySent = syncEnabled
            scheduleConnectionTimeout(generation: generation)
        } catch {
            reportConnectionLoss(agentRemote == nil ? "Can't connect to the session; reconnecting." : "Can't connect to the remote session; reconnecting.", details: error.localizedDescription)
            scheduleReconnect()
        }
    }

    private func scheduleConnectionTimeout(generation: UInt64) {
        connectionTimeout?.cancel()
        connectionTimeout = Task { [weak self, connectionWait] in
            do { try await Task.sleep(for: connectionWait) } catch { return }
            guard let self, !self.detached, self.connectionGeneration == generation, !self.connected else { return }
            self.reportConnectionLoss(self.agentRemote == nil ? "Session connection timed out; reconnecting." : "Remote session not responding; connection timed out; reconnecting.")
            self.connectionGeneration &+= 1
            self.connection?.detach()
            self.connection = nil
            self.scheduleReconnect()
        }
    }

    func detach() {
        quotaChanges?.cancel(); quotaChanges = nil
        deliveryVerification?.cancel(); deliveryVerification = nil
        nativeLiveRelay.end(generation:connectionGeneration)
        connectionGeneration &+= 1
        replicaSnapshotTask?.cancel()
        finishReplicaSnapshot()
        hostPowerObserver = nil
        disconnectBrowser()
        browserHost?.dispose()
        computerHost?.dispose()
        stopTerminalNavigation()
        detached = true
        scrollSession.send(.historyReset(hasEarlier: false))
        reconnectTask?.cancel()
        connectionTimeout?.cancel()
        attachmentTask?.cancel()
        screenshotTask?.cancel()
        historyTimeout?.cancel()
        historyConnection?.detach()
        historyConnection = nil
        if let request = originRequestID { finishOrigin(request: request) }
        cacheSaveTask?.cancel()
        persistCachedPanel()
        connection?.detach()
        connection = nil
        connected = false
        backgroundTaskControls.unknown(detail:"The original connection closed; the request and draft are kept")
    }

    var canAcceptPrompt: Bool {
        recoveryLabel == nil && !ctxConfigurationPending
            && ((!busy && !localPrompts.contains { $0.message.deliveryStatus == .sending }) || supportsSteer)
            && pendingApproval == nil && blockingUserInput == nil
    }

    var canEditDraft: Bool { !ctxConfigurationPending }

    func canSubmit(_ text: String) -> Bool {
        (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasPendingAttachments)
            && connected && configurationReady && canAcceptPrompt && !loadingAttachments && !capturingScreenshot
    }

    /// Strong references pin the actual original Model and wire against ABA.
    struct NativeConnectionWitness {
        fileprivate let model:AgentStreamModel
        fileprivate let wire:any AgentPanelConnection
        let generation:UInt64
        var modelToken:String {String(describing:ObjectIdentifier(model))}
        var connectionToken:String {String(describing:ObjectIdentifier(wire))}
    }
    func nativeConnectionWitness()->NativeConnectionWitness? {
        guard connected,!detached,!readOnlyHistory,liveHistoryReceived,connectionGeneration>0,let connection else {return nil}
        return .init(model:self,wire:connection,generation:connectionGeneration)
    }
    func matchesNativeConnection(_ witness:NativeConnectionWitness)->Bool {
        guard let current=nativeConnectionWitness() else {return false}
        return witness.model === self && current.generation==witness.generation && current.wire === witness.wire
    }
    func nativeApproval(witness:NativeConnectionWitness)->NativeAgentApproval.Offer? {
        guard matchesNativeConnection(witness),recoveryLabel==nil,let approval=pendingApproval,
              let epoch=syncEpoch,let sequence=stateSeqs[.approval],sequence>0 else {return nil}
        let supported=["allow_once","allow_session","deny"]
        var decisions=(approval.allowedDecisions ?? (supportsSessionApproval ? supported:["allow_once","deny"])).filter {supported.contains($0)}
        if approval.name=="workspace_trust" {decisions=decisions.filter {$0 != "allow_session"}}
        let offer=NativeAgentApproval.Offer(approvalID:approval.id,sequence:sequence,epoch:epoch,name:approval.name,decisions:decisions,requiresTerminal:approval.requiresTerminal==true)
        return offer.valid ? offer:nil
    }
    func decideNativeApproval(_ request:NativeAgentApproval.Request,witness:NativeConnectionWitness)->Bool {
        guard let offer=nativeApproval(witness:witness),request.matches(offer) else {return false}
        return decide(request.decision,approvalID:request.approvalID)
    }
    /// Exactly the original composer visibility gate; connection authority is
    /// checked separately by the finite Native wrapper.
    var showsStop:Bool {pendingUserInput?.isAsync != false && (busy || hasOngoingActivity)}
    func nativeStop(witness:NativeConnectionWitness)->NativeAgentStop.Offer? {
        guard matchesNativeConnection(witness),recoveryLabel==nil,showsStop,let epoch=syncEpoch else {return nil}
        let offer=NativeAgentStop.Offer(epoch:epoch,turnSequence:stateSeqs[.turn] ?? 0,ongoingSequence:hasOngoingActivity ? panelActivity.ongoingSequence ?? 0:0,busy:busy,ongoing:hasOngoingActivity)
        return offer.valid ? offer:nil
    }
    func stopNative(_ request:NativeAgentStop.Request,witness:NativeConnectionWitness)->Bool {
        guard request.valid,let offer=nativeStop(witness:witness),request.basis==offer else {return false}
        // Original Void semantics, including hosts and ongoing work. Reaching
        // this invocation is not evidence that its underlying write succeeded.
        cancel();return true
    }
    func nativeQuestion(witness:NativeConnectionWitness)->NativeAgentQuestion.Offer? {
        guard matchesNativeConnection(witness),recoveryLabel==nil,supportsUserInput,!navigatingTerminalMenu,
              let input=pendingUserInput,input.terminalInteraction==nil,input.terminalMenu==nil,input.terminalCard==nil,input.terminalQuestionnaire==nil,
              input.delivery==nil || input.delivery=="async",let epoch=syncEpoch,
              let sequence=input.isAsync ? asyncInputSeqs[input.id]:stateSeqs[.userInput],sequence>0 else {return nil}
        let offer=NativeAgentQuestion.Offer(questionID:input.id,sequence:sequence,epoch:epoch,delivery:input.isAsync ? "async":"sync",questions:input.questions.map {q in
            .init(id:q.id,header:q.header,question:q.question,options:q.options.map {.init(label:$0.label,description:$0.description)},multiSelect:q.multiSelect)
        })
        return offer.valid ? offer:nil
    }
    func answerNativeQuestion(_ request:NativeAgentQuestion.Request,witness:NativeConnectionWitness)->Bool {
        guard let offer=nativeQuestion(witness:witness),request.matches(offer) else {return false}
        return answer(request.answers,requestID:request.questionID,menuIdentity:nil)
    }
    func observeNativeConnection(cursor:NativeAgentLiveRelay.Cursor?,observer:String,witness:NativeConnectionWitness)->NativeAgentLiveRelay.Batch {
        guard connected,!detached,!readOnlyHistory,liveHistoryReceived,witness.model === self,
              witness.generation==connectionGeneration,let connection,witness.wire === connection else {return .unavailable("connection")}
        return nativeLiveRelay.observe(cursor:cursor,generation:witness.generation,observer:observer)
    }
    func retireNativeConnectionObserver(_ observer:String,witness:NativeConnectionWitness) {
        guard witness.model === self,witness.generation==connectionGeneration,let connection,witness.wire === connection else {return}
        nativeLiveRelay.removeObserver(observer)
    }
    func nativeSelectionState(witness:NativeConnectionWitness)->NativeAgentSelection.State? {
        guard matchesNativeConnection(witness),recoveryLabel==nil,let epoch=syncEpoch else {return nil}
        let enabled:[String]=[("model",canSelect(.model)),("effort",canSelect(.effort)),("permission",canSelect(.permission)),("models",canRefreshModels)].compactMap {$0.1 ? $0.0:nil}
        let view=NativeAgentSelection.State(epoch:epoch,model:selectedModel,effort:selectedEffort,permission:selectedPermissionMode,
            models:models.map(\.id),efforts:effortMenuLevels,permissions:permissionModes.map(\.id),enabled:enabled,
            turnPending:AgentComposerControl.allCases.filter {turnPendingControls.contains($0)}.map {Self.nativeSelectionName($0)},
            runtimePending:AgentComposerControl.allCases.filter {runtimePendingControls.contains($0)}.map {Self.nativeSelectionName($0)},
            busy:busy,ongoing:hasOngoingActivity,configuring:ctxConfigurationPending,catalogLoading:modelCatalogLoading,
            modelSequence:stateSeqs[.modelSelection] ?? 0,permissionSequence:stateSeqs[.permissionSelection] ?? 0,errorSequence:stateSeqs[.selectionError] ?? 0,catalogSequence:stateSeqs[.modelCatalog] ?? 0,errorControl:selectionErrorControl)
        return view.valid ? view:nil
    }
    private static func nativeSelectionName(_ control:AgentComposerControl)->String {switch control {case .model:"model";case .effort:"effort";case .permission:"permission"}}
    func selectNative(_ request:NativeAgentSelection.Request,witness:NativeConnectionWitness) {
        guard request.valid,let view=nativeSelectionState(witness:witness),view==request.basis else {return}
        switch request.operation {
        case "model":select(model:request.value)
        case "effort":select(effort:request.value)
        case "permission":if let value=request.value {select(permissionMode:value)}
        case "models":refreshModels()
        default:break
        }
    }
    var canNativePreparedPrompt:Bool {
        // This is the original live wire's capability, never a Web projection.
        // Existing texo-agent journals already support the exact UUID proof;
        // external adapters must explicitly opt into that delivery contract.
        nativeConnectionWitness() != nil && (agentName=="texo-agent" || panelCapabilities.values.contains("prompt_receipts_v1")) && panelCapabilities.values.contains("prompt") && !busy && pendingImages.isEmpty && pendingFiles.isEmpty && canSubmit("x")
    }
    func sendNativePreparedPrompt(_ exactText:String,requestID:String,witness:NativeConnectionWitness)throws {
        guard UUID(uuidString:requestID) != nil,!exactText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              canNativePreparedPrompt,witness.model === self,witness.generation==connectionGeneration,
              let connection,witness.wire === connection else {throw CocoaError(.fileReadUnknown)}
        guard sendPrompt(exactText,nativeRequestID:requestID) else {throw CocoaError(.fileWriteUnknown)}
    }

    /// Independent finite authority for the original Prompt-style busy path.
    /// The runtime still owns its serial queue and actual UUID consumption.
    func nativePreparedSteer(witness:NativeConnectionWitness)->NativeAgentConnection.SteerBasis? {
        guard matchesNativeConnection(witness),busy,panelCapabilities.values.contains("prompt_receipts_v1"),
              panelCapabilities.values.contains("prompt"),panelCapabilities.values.contains("steer"),
              !panelCapabilities.values.contains("steer_expected_turn"),pendingImages.isEmpty,pendingFiles.isEmpty,
              canSubmit("x"),let epoch=syncEpoch else {return nil}
        let basis=NativeAgentConnection.SteerBasis(epoch:epoch,sessionSequence:stateSeqs[.session] ?? 0,turnSequence:stateSeqs[.turn] ?? 0)
        return basis.valid ? basis:nil
    }
    func sendNativePreparedSteer(_ exactText:String,requestID:String,basis:NativeAgentConnection.SteerBasis,witness:NativeConnectionWitness)throws {
        guard nativePreparedSteer(witness:witness)==basis,UUID(uuidString:requestID) != nil,
              !exactText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !exactText.trimmingCharacters(in:.whitespacesAndNewlines).hasPrefix("/"),exactText.utf8.count<=65536,
              sendPrompt(exactText,nativeRequestID:requestID) else {throw CocoaError(.fileWriteUnknown)}
    }

    @discardableResult
    func send(_ raw: String) -> Bool {
        sendPrompt(raw.trimmingCharacters(in:.whitespacesAndNewlines))
    }
    @discardableResult
    private func sendPrompt(_ text:String,nativeRequestID:String?=nil,nativeAttachmentIDs:[UUID]?=nil)->Bool {
        guard connected else { return false }
        guard !text.isEmpty || hasPendingAttachments, canAcceptPrompt, !loadingAttachments, !capturingScreenshot else { return false }
        guard configurationReady else {
            error = "This agent isn't ready yet"
            return false
        }
        guard connected, let connection else {
            error = "Agent isn't connected; can't send"
            return false
        }
        guard pendingFiles.isEmpty || supportsFiles, pendingImages.isEmpty || supportsImages else {
            error = "This agent doesn't support these attachments; remove them and retry"
            return false
        }
        let sentImages=nativeAttachmentIDs.map {_ in pendingImages},sentFiles=nativeAttachmentIDs.map {_ in pendingFiles}
        var payload: [String: Any] = ["type": "prompt", "text": text]
        let requestID = nativeRequestID ?? (panelCapabilities.values.contains("prompt_receipts_v1") ? UUID().uuidString : nil)
        if let requestID { payload["request_id"] = requestID }
        if busy, supportsSteerExpectedTurn, let turnID = activeTurnID {
            payload["type"] = "steer"
            payload["expected_turn_id"] = turnID
        }
        if !pendingImages.isEmpty {
            payload["images"] = pendingImages.map {
                ["name": $0.name, "mime": $0.mime, "base64": $0.data.base64EncodedString()]
            }
        }
        if !pendingFiles.isEmpty {
            payload["files"] = pendingFiles.map {
                ["name": $0.name, "mime": $0.mime, "base64": $0.data.base64EncodedString()]
            }
        }
        guard sendJSON(payload, through: connection) else { return false }
        localPromptSerial &+= 1
        let images = (sentImages ?? pendingImages).map { image -> AgentStreamMessage.AttachmentRef in
            let id = "local-prompt-\(image.id)"
            if let preview = image.preview { imageCache[id] = preview }
            return .init(id: id, name: image.name, mime: image.mime)
        }
        let files = (sentFiles ?? pendingFiles).map { AgentStreamMessage.AttachmentRef(id: "local-prompt-\($0.id)", name: $0.name, mime: $0.mime) }
        localPrompts.append(.init(message: .init(id: UInt64.max / 2 + localPromptSerial,
            role: .user, text: text, images: images, files: files, deliveryStatus: .sending),
            afterSequence: max(latestEventSequence, syncSequence), epoch: syncEpoch,
            payload: requestID == nil ? nil : payload, instance: promptInstance))
        localPrompts[localPrompts.count - 1].message.requestID = requestID
        let localID = localPrompts.last!.message.id
        Task { [weak self] in
            do { try await Task.sleep(for: self?.deliveryWait ?? .seconds(20)) } catch { return }
            guard let self, !self.detached,
                  let index = self.localPrompts.firstIndex(where: { $0.message.id == localID }),
                  self.localPrompts[index].message.deliveryStatus == .sending else { return }
            self.localPrompts[index].message.deliveryStatus = .unconfirmed
            self.reportUnconfirmedDelivery()
            self.verifyPendingDelivery()
        }
        if let nativeAttachmentIDs {for id in nativeAttachmentIDs {removePending(id)}}else {pendingImages = [];pendingFiles = []}
        // Commit the local echo immediately without forcing a jump to the bottom:
        // reading above preserves the current scroll offset, while following at
        // the bottom naturally shows the new message.
        if !commitPresentation() {
            transcriptChanges.send()
        }
        return true
    }

    func select(model: String? = nil, effort: String? = nil) {
        guard model != nil || effort != nil, let connection else { return }
        guard model == nil || canSelect(.model), effort == nil || canSelect(.effort) else { return }
        var payload: [String: Any] = ["type": "select_model"]
        if let model { payload["model"] = model }
        if let effort { payload["effort"] = effort }
        guard sendJSON(payload, through: connection) else { return }
        if busy {
            if let model, model != selectedModel, panelCapabilities.timing(for: .model) == .nextTurn {
                turnPendingControls.insert(.model)
            }
            if let effort, effort != selectedEffort, panelCapabilities.timing(for: .effort) == .nextTurn {
                turnPendingControls.insert(.effort)
            }
        }
    }

    func refreshUsage() {
        if connected, panelCapabilities.supports(.refreshUsage), usage.supported != false, usage.loading != true, let connection {
            if let quotaModel, let agent = effectiveQuotaAgent {
                quotaModel.setLoading(machine: effectiveQuotaMachine, agent: agent, loading: true)
                syncUsageFromQuotaModel()
            }
            sendJSON(["type": "refresh_usage"], through: connection)
            return
        }
        if let quotaModel, let agent = effectiveQuotaAgent,
           QuotaStoreState.supportsNativeProbe(agent), usage.loading != true {
            Task { [weak self] in
                guard let self else { return }
                await quotaModel.refresh(machine: self.effectiveQuotaMachine, agent: agent, force: true)
            }
            return
        }
        guard connected, usage.supported == true, usage.loading != true, let connection else { return }
        sendJSON(["type": "refresh_usage"], through: connection)
    }

    var canRefreshModels: Bool {
        supportsModelRefresh && connected && configurationReady && !modelCatalogLoading && !ctxConfigurationPending
    }

    func refreshModels() {
        guard canRefreshModels, let connection else { return }
        modelCatalogLoading = true
        modelCatalogMessage = "Fetching available models from the machine…"
        sendJSON(["type": "refresh_models"], through: connection)
    }

    ///
    ///
    ///
    ///
    ///
    var effortsForSelectedModel: [String] {
        if let matched = models.first(where: { $0.id == selectedModel }) {
            return matched.efforts
        }
        if let selectedModel,
           let base = models.first(where: { $0.id == Self.baseModel(selectedModel) }) {
            return base.efforts
        }
        if selectedModel == nil,
           let machineDefault = models.first(where: { $0.isDefault && !$0.efforts.isEmpty }) {
            return machineDefault.efforts
        }
        let ladders = Set(models.map(\.efforts).filter { !$0.isEmpty })
        return ladders.count == 1 ? (ladders.first ?? []) : []
    }

    var displayedEffort: String? {
        guard agentName == "texo-agent" else { return selectedEffort }
        if let selectedEffort, selectedEffort != "default" { return selectedEffort }
        let option = models.first { $0.id == selectedModel }
            ?? selectedModel.flatMap { selected in models.first { $0.id == Self.baseModel(selected) } }
            ?? (selectedModel == nil ? models.first { $0.isDefault } : nil)
        guard let option, let effort = option.defaultEffort,
              effort != "default", option.efforts.contains(effort) else { return nil }
        return effort
    }

    var selectedThinkingOptions: PanelThinkingOptions? {
        guard let selectedModel else { return nil }
        return models.first { $0.id == selectedModel }?.thinkingOptions
    }

    var effortMenuLevels: [String] {
        if let options = selectedThinkingOptions, options.off == selectedModel { return [] }
        let levels = effortsForSelectedModel
        return agentName == "texo-agent" ? levels.filter { $0 != "default" } : levels
    }

    ///
    var firstUserPrompt: (text: String?, images: [AgentStreamMessage.AttachmentRef], partial: Bool)? {
        let loaded = Self.firstUserInput(in: transcript.messages)
        guard historyBefore != nil else { return loaded.map { ($0.text, $0.images, false) } }
        if let origin = originPrompt, origin.epoch == syncEpoch, origin.complete {
            guard origin.text != nil || !origin.images.isEmpty else { return nil }
            return (origin.text, origin.images, false)
        }
        return loaded.map { ($0.text, $0.images, true) }
    }

    private static func firstUserInput(in messages: [AgentStreamMessage]) -> AgentStreamMessage? {
        messages.first { $0.role == .user && (!$0.text.isEmpty || !$0.images.isEmpty) }
    }

    var hasUnloadedHistory: Bool { historyBefore != nil }

    ///
    var inspectorFirstPrompt: (text: String?, images: [AgentStreamMessage.AttachmentRef], partial: Bool) {
        if historyBefore != nil, let origin = originPrompt, origin.epoch == syncEpoch, origin.complete {
            return (origin.text, origin.images, false)
        }
        let loaded = Self.firstUserInput(in: transcript.messages)
        return (loaded?.text, loaded?.images ?? [], historyBefore != nil)
    }

    struct OriginPrompt: Equatable {
        let epoch: String
        let text: String?
        let images: [AgentStreamMessage.AttachmentRef]
        let complete: Bool
    }
    @Published private(set) var originPrompt: OriginPrompt?
    private var originAttemptedEpoch: String?
    private var originRequestID: UUID?
    private var originConnection: (any AgentPanelConnection)?
    private var originTimeout: Task<Void, Never>?
    private var originBuffer = Data()
    private var originDecoder = PanelSyncDecoder()

    func loadOriginPromptIfNeeded() {
        guard historyBefore != nil, !detached, !readOnlyHistory, originRequestID == nil,
              let target, let epoch = syncEpoch, originAttemptedEpoch != epoch else { return }
        originAttemptedEpoch = epoch
        originBuffer = Data(); originDecoder = PanelSyncDecoder()
        let request = UUID()
        originRequestID = request
        do {
            originConnection = try transport.connect(
                target: target, agentSync: AgentSyncRequest(epoch: epoch, first: true),
                onOutput: { [weak self] data, _ in
                    Task { @MainActor in self?.receiveOrigin(data, epoch: epoch, request: request) }
                },
                onExit: { _ in },
                onClose: { [weak self] in
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        self?.finishOrigin(request: request)
                    }
                },
                onError: { [weak self] _ in Task { @MainActor in self?.finishOrigin(request: request) } })
        } catch {
            finishOrigin(request: request)
            return
        }
        originTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.finishOrigin(request: request)
        }
    }

    private func receiveOrigin(_ data: Data, epoch: String, request: UUID) {
        guard originRequestID == request else { return }
        originBuffer.append(data)
        while let end = originBuffer.firstIndex(of: 0x0A) {
            let line = originBuffer.subdata(in: originBuffer.startIndex..<end)
            originBuffer.removeSubrange(originBuffer.startIndex...end)
            guard let decoded = try? originDecoder.acceptParsed(line) else { continue }
            let object = decoded.object
            guard object["type"] as? String == "panel_origin", object["version"] as? Int == 1,
                  object["epoch"] as? String == epoch,
                  let events = object["events"] as? [[String: Any]] else { return finishOrigin(request: request) }
            let staged = AgentStreamModel(probeSessionID: sessionID)
            staged.applyingSnapshot = true
            if let identity = (object["state"] as? [[String: Any]])?.first(where: { $0["type"] as? String == "session_started" }) {
                staged.agentName = identity["agent"] as? String
            }
            for event in events { staged.consume(event) }
            let first = Self.firstUserInput(in: staged.messages)
            originPrompt = OriginPrompt(
                epoch: epoch,
                text: first?.text,
                images: first?.images ?? [],
                complete: object["origin_complete"] as? Bool ?? false)
            finishOrigin(request: request)
        }
    }

    private func finishOrigin(request: UUID) {
        guard originRequestID == request else { return }
        originRequestID = nil
        originTimeout?.cancel(); originTimeout = nil
        originConnection?.detach(); originConnection = nil
        originBuffer.removeAll()
    }

    var inspectorModelLine: String? {
        guard let name = modelName ?? selectedModel.map({ displayName(of: $0) }), !name.isEmpty else { return nil }
        guard let effort = displayedEffort, !effort.isEmpty else { return name }
        return "\(name) · \(AgentPresentation.effortLabel(effort))"
    }

    var inspectorContextLine: String? {
        NativeUsagePopoverController.contextValue(localContextUsage.context)
    }

    var effortChipValue: String {
        if let options = selectedThinkingOptions, selectedModel == options.off { return L10n.tr("Off") }
        if selectedThinkingOptions != nil, effortMenuLevels.isEmpty { return L10n.tr("On") }
        if let displayedEffort { return L10n.tr(AgentPresentation.effortLabel(displayedEffort)) }
        return L10n.tr(agentName == "texo-agent" ? "Not Set" : "Default")
    }

    var effortChipTitle: String {
        if let options = selectedThinkingOptions {
            if selectedModel == options.off { return L10n.tr("Thinking Off") }
            if effortMenuLevels.isEmpty { return L10n.tr("Thinking On") }
        }
        return L10n.tr("Thinking %@", effortChipValue)
    }

    ///
    private func fillCostsFromCtx() {
        guard !applyingSnapshot else { return }
        if let table = Self.ctxCosts {
            effortCosts = Self.row(table, for: selectedModel ?? Self.ctxDefaultModel)
            return
        }
        guard !Self.ctxCostsLoading else { return }
        Self.ctxCostsLoading = true
        Task { [weak self] in
            let (table, fallbackModel) = await Self.readCtxCosts()
            Self.ctxCosts = table
            Self.ctxDefaultModel = fallbackModel
            Self.ctxCostsLoading = false
            guard let self, self.effortCosts.isEmpty else { return }
            self.effortCosts = Self.row(table, for: self.selectedModel ?? fallbackModel)
        }
    }

    static func row(_ table: [String: [String: Double]], for model: String?) -> [String: Double] {
        guard let model else { return [:] }
        return table[baseModel(model)] ?? [:]
    }

    func displayName(of id: String) -> String {
        if let exact = models.first(where: { $0.id == id }) { return exact.name }
        let base = Self.baseModel(id)
        guard base != id, let matched = models.first(where: { $0.id == base }) else { return id }
        let variant = id.dropFirst(base.count).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return variant.isEmpty ? matched.name : "\(matched.name) · \(variant.uppercased())"
    }

    static func baseModel(_ id: String) -> String {
        id.split(separator: "[", maxSplits: 1).first.map(String.init) ?? id
    }

    private static var ctxCosts: [String: [String: Double]]?
    private static var ctxDefaultModel: String?
    private static var ctxCostsLoading = false

    static func readCtxCosts() async -> ([String: [String: Double]], String?) {
        await AgentEffortCostService.read()
    }

    func captureScreenshot() {
        guard connected, !detached, supportsImages || supportsFiles, !capturingScreenshot else { return }
        guard pendingImages.count + pendingFiles.count < 8 else {
            error = "Up to 8 attachments at a time"
            return
        }
        capturingScreenshot = true
        screenshotTask = Task { [weak self] in
            guard let self else { return }
            defer { self.capturingScreenshot = false; self.screenshotTask = nil }
            do {
                guard let file = try await self.screenshots.capture(), !Task.isCancelled, !self.detached else { return }
                self.attach(data: file.data, name: file.name, mime: file.mime)
            } catch is CancellationError {
                // Closing the session cancels its picker and leaves the draft untouched.
            } catch {
                guard !Task.isCancelled, !self.detached else { return }
                self.error = error.localizedDescription
            }
        }
    }

    @discardableResult
    func attach(data: Data, name: String, mime: String) -> UUID? {
        let limit = panelCapabilities.attachmentBytes
        guard data.count <= limit else {
            error = L10n.tr("Maximum size per attachment: %lld MB", limit / 1024 / 1024); return nil
        }
        if let total = panelCapabilities.attachmentsTotalBytes,
           pendingImages.reduce(0, { $0 + $1.data.count }) + pendingFiles.reduce(0, { $0 + $1.data.count }) + data.count > total {
            error = L10n.tr("Maximum total attachment size: %lld MB", total / 1024 / 1024); return nil
        }
        let isImage = mime.hasPrefix("image/") && supportsImages
        guard isImage || supportsFiles else {
            error = "This agent supports image attachments only; update texo on the machine"
            return nil
        }
        guard data.count <= 20 * 1024 * 1024 else {
            error = L10n.tr("%@ is %lld MB, exceeding the 20 MB limit", name, data.count / 1024 / 1024)
            return nil
        }
        guard pendingImages.count + pendingFiles.count < 8 else {
            error = "Up to 8 attachments at a time"
            return nil
        }
        let item:PendingAttachment
        if isImage {
            guard let preview = NSImage(data: data) else {
                error = L10n.tr("%@ is not a supported image", name)
                return nil
            }
            item=PendingAttachment(name: name, mime: mime, data: data, preview: preview)
            pendingImages.append(item)
        } else {
            item=PendingAttachment(name: name, mime: mime, data: data, preview: nil)
            pendingFiles.append(item)
        }
        error = nil
        return item.id
    }

    func attach(urls: [URL]) {enqueueAttachments(urls:urls,admission:nil,completion:{_ in})}
    /// Same serial loader for GUI and finite Web imports. Only the latter adds
    /// owner/source admission before and after each original async file read.
    private func enqueueAttachments(urls:[URL],admission:(@MainActor () async throws->Void)?,completion:@escaping @MainActor (NativeAgentAttachments.ImportResult)->Void) {
        guard !urls.isEmpty else {completion(.init(addedIDs:[],complete:true));return}
        let previous=attachmentTask
        attachmentRequests+=1;loadingAttachments=true
        attachmentTask=Task {[weak self] in
            await previous?.value
            guard let self else {completion(.init(addedIDs:[],complete:false));return}
            var added:[String]=[],complete=true
            defer {self.attachmentRequests-=1;self.loadingAttachments=self.attachmentRequests>0;completion(.init(addedIDs:added,complete:complete))}
            for url in urls {
                guard !Task.isCancelled,!self.detached else {complete=false;return}
                if let admission {do {try await admission()}catch {complete=false;return}}
                do {
                    let file=try await self.attachmentFiles.read(url)
                    guard !Task.isCancelled,!self.detached else {complete=false;return}
                    if let admission {do {try await admission()}catch {complete=false;return}}
                    if let id=self.attach(data:file.data,name:file.name,mime:file.mime) {added.append(id.uuidString.lowercased())}else {complete=false}
                }catch {
                    if let admission {guard !Task.isCancelled,!self.detached else {complete=false;return};do {try await admission()}catch {complete=false;return}}
                    complete=false;self.error=L10n.tr("Could not read %@: %@", url.lastPathComponent, error.localizedDescription)
                }
            }
        }
    }
    func nativeAttachmentQueue(witness:NativeConnectionWitness)->NativeAgentAttachments.Queue? {
        guard matchesNativeConnection(witness),!nativeAttachmentRetired else {return nil}
        let items=pendingImages.map {NativeAgentAttachments.Item(id:$0.id.uuidString.lowercased(),name:$0.name,mime:$0.mime,channel:"images",bytes:$0.data.count)}+pendingFiles.map {NativeAgentAttachments.Item(id:$0.id.uuidString.lowercased(),name:$0.name,mime:$0.mime,channel:"files",bytes:$0.data.count)}
        let queue=NativeAgentAttachments.Queue(epoch:nativeAttachmentEpoch,revision:nativeAttachmentRevision,items:items,images:supportsImages,files:supportsFiles,loading:loadingAttachments,perFileBytes:panelCapabilities.attachmentBytes,totalBytes:panelCapabilities.attachmentsTotalBytes)
        return queue.valid ? queue:nil
    }
    func importNativeAttachments(urls:[URL],witness:NativeConnectionWitness,admission:@escaping @MainActor () async throws->Void,completion:@escaping @MainActor (NativeAgentAttachments.ImportResult)->Void) {
        guard let queue=nativeAttachmentQueue(witness:witness),queue.canPick else {completion(.init(addedIDs:[],complete:false));return}
        enqueueAttachments(urls:urls,admission:{[weak self] in
            try await admission();guard let self,self.matchesNativeConnection(witness) else {throw CocoaError(.fileReadUnknown)}
        },completion:completion)
    }
    func nativeAttachmentSubmission(witness:NativeConnectionWitness)->NativeAttachmentSubmission.Basis? {
        guard let basis=nativeLocalSubmissionBasis(witness:witness),basis.valid else {return nil};return basis
    }
    func nativeCommandSubmission(witness:NativeConnectionWitness)->NativeCommandSubmission.Basis? {
        nativeLocalSubmissionBasis(witness:witness)
    }
    private func nativeLocalSubmissionBasis(witness:NativeConnectionWitness)->NativeAttachmentSubmission.Basis? {
        guard matchesNativeConnection(witness),panelCapabilities.values.contains("prompt"),canSubmit("x"),let queue=nativeAttachmentQueue(witness:witness),!queue.loading,let epoch=syncEpoch,
              pendingImages.isEmpty || supportsImages,pendingFiles.isEmpty || supportsFiles,
              !busy || !supportsSteerExpectedTurn || activeTurnID != nil else {return nil}
        let digest:String
        if let cached=nativeAttachmentHashCache,cached.0==nativeAttachmentRevision {digest=cached.1}else {
            let hashes=(pendingImages+pendingFiles).map {SHA256.hash(data:$0.data).map {String(format:"%02x",$0)}.joined()}
            var parts:[String]=[]
            parts.reserveCapacity(queue.items.count*6)
            for (item,hash) in zip(queue.items,hashes) {
                parts.append(item.id);parts.append(item.name);parts.append(item.mime)
                parts.append(item.channel);parts.append(String(item.bytes));parts.append(hash)
            }
            digest=RuntimeDraftRead.lengthPrefixedHash(parts);nativeAttachmentHashCache=(nativeAttachmentRevision,digest)
        }
        let basis=NativeAttachmentSubmission.Basis(queue:queue,contentHash:digest,epoch:epoch,sessionSequence:stateSeqs[.session] ?? 0,turnSequence:stateSeqs[.turn] ?? 0,busy:busy,expectedTurn:busy && supportsSteerExpectedTurn ? activeTurnID:nil)
        return basis.commandValid ? basis:nil
    }
    func sendNativeAttachments(_ text:String,requestID:String,basis:NativeAttachmentSubmission.Basis,witness:NativeConnectionWitness)->Bool {
        guard UUID(uuidString:requestID) != nil,text.utf8.count<=65536,!text.hasPrefix("/"),nativeAttachmentSubmission(witness:witness)==basis else {return false}
        return sendPrompt(text,nativeRequestID:panelCapabilities.values.contains("prompt_receipts_v1") ? requestID:nil,nativeAttachmentIDs:basis.ids.compactMap {UUID(uuidString:$0)})
    }
    func sendNativeCommand(_ text:String,requestID:String,basis:NativeCommandSubmission.Basis,witness:NativeConnectionWitness)->Bool {
        guard UUID(uuidString:requestID) != nil,text.utf8.count<=65536,text.hasPrefix("/"),nativeCommandSubmission(witness:witness)==basis else {return false}
        // Preserve original runtime slash parsing and receipt capability. This
        // Bool is the original full-frame transport write, not command success.
        return sendPrompt(text,nativeRequestID:panelCapabilities.values.contains("prompt_receipts_v1") ? requestID:nil,nativeAttachmentIDs:basis.ids.compactMap {UUID(uuidString:$0)})
    }
    func removeNativeAttachment(_ id:String,witness:NativeConnectionWitness)->Bool {
        guard let queue=nativeAttachmentQueue(witness:witness),queue.items.contains(where:{$0.id==id}),let uuid=UUID(uuidString:id) else {return false}
        removePending(uuid);return true
    }

    func removePending(_ id: PendingAttachment.ID) {
        pendingImages.removeAll { $0.id == id }
        pendingFiles.removeAll { $0.id == id }
    }


    private func attachmentURL(_ id: String) -> URL? {
        guard let attachmentsDir, !id.isEmpty, !id.contains("/"), !id.utf8.contains(0), id != ".", id != ".." else { return nil }
        return attachmentsDir.appendingPathComponent(id)
    }

    ///
    func loadImageFromDisk(id: String, name: String) async {
        guard imageCache[id] == nil, !missingOnDisk.contains(id),
              let url = attachmentURL(id)
        else { return }
        let loaded = await Task.detached(priority: .utility) {
            UncheckedSendableBox(AgentAttachmentService.thumbnail(at: url, maxPixel: 480))
        }.value.value
        if let loaded {
            imageCache[id] = loaded
        } else {
            missingOnDisk.insert(id)
        }
    }

    func fullSizeImage(id: String, name: String) async -> NSImage? {
        guard let url = attachmentURL(id) else { return nil }
        return await imageFiles.original(at: url)
    }

    func cancel() {
        browserHost?.cancel()
        computerHost?.cancel()
        guard busy || hasOngoingActivity, let connection else { return }
        sendJSON(["type": "cancel"], through: connection)
    }

    @discardableResult
    func decide(_ decision: String, approvalID: String? = nil) -> Bool {
        guard recoveryLabel == nil else { return false }
        guard let approval = pendingApproval, approvalID == nil || approvalID == approval.id else { return false }
        if approval.name == "workspace_trust", approval.requiresTerminal == true, decision == "allow_once" {
            error = "This runtime version can't confirm folder trust in the panel yet."
            workspaceTrustErrorID = approval.id
            return false
        }
        guard decision != "allow_once" || workspaceTrustPendingID != approval.id,
              connected, let connection,
              sendJSON(["type": "approval", "approval_id": approval.id, "decision": decision], through: connection) else { return false }
        if approval.name == "workspace_trust", decision == "allow_once" {
            workspaceTrustPendingID = approval.id
        } else {
            workspaceTrustPendingID = nil
            pendingApproval = nil
        }
        return true
    }

    func respond(_ response: AgentUserInputResponse, requestID: String, menuIdentity: String?) {
        guard recoveryLabel == nil else { return }
        switch response {
        case .answers(let values): answer(values, requestID: requestID, menuIdentity: menuIdentity)
        case .terminal(let action):
            switch action {
            case .adjust(let target, let direction):
                guard let input = pendingUserInput, input.id == requestID,
                      input.terminalMenu?.identity == menuIdentity, let menu = input.terminalMenu,
                      menu.autoModeSetup, (0...2).contains(target), direction == .left || direction == .right else { return }
                let key = direction == .left ? "向左（←）" : "向右（→）"
                beginTerminalNavigation(.init(menu: menu, target: target, text: key), input: input)
            case .chooseMany(let selected):
                guard let input = pendingUserInput, input.id == requestID,
                      input.terminalMenu?.identity == menuIdentity,
                      let menu = input.terminalMenu, menu.questionnaire?.multiSelect == true,
                      !selected.isEmpty, selected.allSatisfy({ menu.options.indices.contains($0) && menu.options[$0].checked != nil }) else { return }
                beginTerminalNavigation(.init(menu: menu, selected: selected), input: input)
            case .answerText(let target, let text, let selected):
                guard let input = pendingUserInput, input.id == requestID,
                      input.terminalMenu?.identity == menuIdentity, let menu = input.terminalMenu,
                      menu.questionnaire?.inputIndex == target, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      selected == nil || menu.questionnaire?.submitIndex == nil || input.terminalInteraction?.controls?.contains("paste") == true,
                      selected.map({ values in menu.questionnaire?.multiSelect == true && values.allSatisfy {
                          menu.options.indices.contains($0) && $0 != target && menu.options[$0].checked != nil
                      } }) ?? true else { return }
                beginTerminalNavigation(.init(menu: menu, target: target, text: text, selected: selected,
                    canPaste: input.terminalInteraction?.controls?.contains("paste") == true), input: input)
            case .key(.left), .key(.right):
                if let input = pendingUserInput, input.id == requestID,
                   input.terminalMenu?.identity == menuIdentity, let menu = input.terminalMenu,
                   let question = menu.questionnaire, menu.selected == question.inputIndex,
                   let target = menu.options.indices.first(where: { $0 != question.inputIndex && $0 != question.chatIndex }) {
                    // Left/Right edits the caret while Other has focus. Leave
                    // the text row and observe focus before switching tabs.
                    beginTerminalNavigation(.init(menu: menu, target: target, text: action.answer), input: input)
                } else {
                    answer([AgentTerminalQuestionnaire.questionID: action.answer], requestID: requestID, menuIdentity: menuIdentity)
                }
            default: answer([AgentTerminalQuestionnaire.questionID: action.answer], requestID: requestID, menuIdentity: menuIdentity)
            }
        case .cancel: answer(nil, requestID: requestID, menuIdentity: menuIdentity)
        }
    }

    @discardableResult
    func answer(_ answers: [String: String]?, requestID: String? = nil, menuIdentity: String? = nil) -> Bool {
        guard recoveryLabel == nil else { return false }
        guard let input = pendingUserInput, (connected && connection != nil) || terminalInputForProbe != nil,
              !navigatingTerminalMenu,
              requestID == nil || requestID == input.id,
              menuIdentity == nil || menuIdentity == input.terminalMenu?.identity else { return false }
        if let answer = answers?[AgentTerminalQuestionnaire.questionID], answer.hasPrefix("menu:"),
           let target = Int(answer.dropFirst(5)), let menu = input.terminalMenu,
           menu.options.indices.contains(target) {
            beginTerminalNavigation(.init(menu: menu, target: target), input: input)
            return true
        }
        var payload: [String: Any] = ["type": "user_input", "request_id": input.id]
        if let answers {
            payload["answers"] = answers
        } else {
            payload["cancel"] = true
        }
        guard sendTerminalInput(payload) else { return false }
        if input.isAsync { asyncUserInputs.removeAll { $0.id == input.id } }
        else { pendingUserInput = nil }
        return true
    }

    private func beginTerminalNavigation(_ navigation: TerminalMenuNavigation, input: AgentStreamUserInput) {
        guard !navigatingTerminalMenu, (connected && connection != nil) || terminalInputForProbe != nil else { return }
        terminalNavigation = navigation
        navigatingTerminalMenu = true
        advanceTerminalNavigation(input)
    }

    @discardableResult
    private func sendTerminalInput(_ payload: [String: Any]) -> Bool {
        if let terminalInputForProbe { terminalInputForProbe(payload); return true }
        guard connected, let connection else { return false }
        return sendJSON(payload, through: connection)
    }

    private func stopTerminalNavigation(_ message: String? = nil) {
        terminalNavigationTimeout?.cancel()
        terminalNavigationTimeout = nil
        terminalNavigation = nil
        navigatingTerminalMenu = false
        if let message { error = message }
    }

    private func advanceTerminalNavigation(_ input: AgentStreamUserInput) {
        guard var navigation = terminalNavigation else { return }
        let step = navigation.next(menu: input.terminalMenu, requestID: input.id)
        terminalNavigation = navigation
        switch step {
        case .wait: return
        case .changed:
            stopTerminalNavigation("The terminal page or options changed; choose again")
        case .paste(let text):
            guard sendTerminalInput(["type": "user_input", "request_id": input.id,
                "answers": [AgentTerminalQuestionnaire.questionID: ["text": text, "submit": false]]]) else {
                stopTerminalNavigation("Failed to send terminal input; retry")
                return
            }
            terminalNavigationTimeout?.cancel()
            terminalNavigationTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                self?.stopTerminalNavigation("No terminal input confirmation; retry")
            }
        case .replaceAndSubmit(let text):
            guard sendTerminalInput(["type": "user_input", "request_id": input.id,
                "answers": [AgentTerminalQuestionnaire.questionID: ["text": text, "submit": true]]]) else {
                stopTerminalNavigation("Failed to send terminal input; retry")
                return
            }
            stopTerminalNavigation()
            pendingUserInput = nil
        case .key(let key, let finished):
            guard sendTerminalInput(["type": "user_input", "request_id": input.id,
                                     "answers": [AgentTerminalQuestionnaire.questionID: key]]) else {
                stopTerminalNavigation("Failed to send terminal input; retry")
                return
            }
            terminalNavigationTimeout?.cancel()
            if finished {
                stopTerminalNavigation()
                pendingUserInput = nil
            } else {
                terminalNavigationTimeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    self?.stopTerminalNavigation("No terminal selection confirmation; retry")
                }
            }

        }
    }

    func select(permissionMode: String) {
        guard canSelect(.permission), permissionModes.contains(where: { $0.id == permissionMode }), let connection else { return }
        guard sendJSON(["type": "select_permission_mode", "mode": permissionMode], through: connection) else { return }
        if busy, permissionMode != selectedPermissionMode, panelCapabilities.timing(for: .permission) == .nextTurn {
            turnPendingControls.insert(.permission)
        }
    }

    func applyPendingSelectionsNow() {
        guard canApplyPendingSelectionsNow, !applyingPendingSelections else { return }
        applyingPendingSelections = true
        cancel()
    }

    func canSelect(_ control: AgentComposerControl) -> Bool {
        panelCapabilities.canSelect(control, connected: connected, ready: configurationReady,
                                    busy: busy, configuring: ctxConfigurationPending)
    }

    func selectionHelp(_ control: AgentComposerControl) -> String {
        let label = control == .permission && panelCapabilities.supports(.sessionMode) ? "Mode" : control.label
        if !connected { return L10n.tr("Connect to switch %@", label) }
        if isSelectionPending(control) {
            return pendingSelectionsSummary ?? L10n.tr("%@: pending", label)
        }
        return "\(label)：\(panelCapabilities.timing(for: control)?.hint ?? "暂不支持切换")"
    }

    private var boundBackgroundTaskWindowID: String?
    private var hasBoundBackgroundTaskWindow = false
    func bindBackgroundTaskWindow(_ window:UUID?) {
        let next = paneGate.isVisible ? window?.uuidString : nil
        if taskOwnerWindow == window && hasBoundBackgroundTaskWindow && boundBackgroundTaskWindowID == next {
            return
        }
        taskOwnerWindow=window
        hasBoundBackgroundTaskWindow = true
        boundBackgroundTaskWindowID = next
        backgroundTaskControls.bind(window:next)
    }
    private var reliableTaskRuntime:Bool {
        agentName=="texo-agent" && taskControlProvider=="texo-agent" && taskRuntimeEpoch != nil && panelCapabilities.values.contains("task_control_v1") && panelCapabilities.values.contains("task_control_consumption_v1")
    }
    private func projectTaskRuntime() {
        backgroundTaskControls.runtime(epoch:taskRuntimeEpoch,enabled:reliableTaskRuntime && taskSourceCreated != nil && !readOnlyHistory)
    }
    /// Bool means only that the original intent was reserved and dispatch tried.
    /// The input Model alone clears a draft after a matching v2 runtime receipt.
    @discardableResult
    func controlBackgroundTask(_ action:AgentBackgroundTaskAction)->Bool {
        guard connected,reliableTaskRuntime,!readOnlyHistory,paneGate.isVisible,let connection else{return false}
        if case .query(let request)=action {
            guard backgroundTaskControls.canQuery(request) else{return false}
            do {try connection.send(request.query);return true}
            catch {backgroundTaskControls.unknown(request.request_id,detail:L10n.tr("Could not verify the original control request: %@", String(describing: error)));return false}
        }
        let target:AgentTaskControlTarget
        switch action {case .approve(let t),.deny(let t),.stop(let t),.send(let t,_):target=t;case .query:return false}
        guard target.origin.window==taskOwnerWindow?.uuidString,let task=backgroundTasks.first(where:{$0.id==target.task.id}),let request=backgroundTaskControls.reserve(action,current:task) else{return false}
        do {
            try connection.send(request.wire())
            taskReceiptTimers[request.request_id]=Task { [weak self] in
                try? await Task.sleep(for:.seconds(20));guard !Task.isCancelled else{return}
                self?.backgroundTaskControls.unknown(request.request_id,detail:"The original input isn't confirmed as consumed; verify the original request only")
                self?.taskReceiptTimers.removeValue(forKey:request.request_id)
            }
            return true
        } catch {backgroundTaskControls.unknown(request.request_id,detail:L10n.tr("Control delivery is unconfirmed: %@", String(describing: error)));return false}
    }

    /// Stops a read-only background task (e.g. Claude `TaskStop`) that opts into `can_stop`.
    @discardableResult
    func stopReadOnlyBackgroundTask(_ taskID: String) -> Bool {
        guard connected, !readOnlyHistory, paneGate.isVisible, let connection,
              panelCapabilities.supports(.backgroundTasks),
              let task = backgroundTasks.first(where: { $0.id == taskID }),
              task.supportsStopOnly else { return false }
        return sendJSON(["type": "task", "action": "task_stop", "arguments": ["task_id": taskID]], through: connection)
    }
    var canControlBackgroundTasks:Bool {connected && reliableTaskRuntime && taskSourceCreated != nil && taskOwnerWindow != nil && !readOnlyHistory && paneGate.isVisible}

    @Published private(set) var goPool: GoPoolSnapshot?
    private var goPoolSequence: UInt64 = 0
    private var lastProfileID: String?
    private var profileRequest: (id: String, save: Bool)?
    var supportsGoPool: Bool { panelCapabilities.values.contains("go_pool_snapshot_v1") }
    var canChooseProfile: Bool {
        supportsGoPool && supportsConfigurationReceipts && panelCapabilities.values.contains("configure_profile_v1")
    }

    private func receiveGoPool(_ event: [String: Any], seq: UInt64) {
        guard supportsGoPool, seq > goPoolSequence, seq > (stateSeqs[.session] ?? 0),
              let snapshot = GoPoolSnapshot(event: event) else { return }
        goPoolSequence = seq
        goPool = snapshot
    }

    func queryGoPool() {
        guard supportsGoPool, connected, !readOnlyHistory, let connection else { return }
        _ = sendJSON(["type": "go_pool_query", "request_id": UUID().uuidString.lowercased()], through: connection)
    }

    func chooseGoProfile(_ selector: String, save: Bool) {
        guard canChooseProfile, canConfigureCtxAgent, !readOnlyHistory,
              let config = ctxAgentConfiguration, config.provider == "opencode-go",
              goPool?.accepts(selector) == true, let epoch = taskRuntimeEpoch else { return }
        let id = UUID().uuidString.lowercased()
        lastProfileID = id
        profileRequest = (id, save)
        if !configureCtxAgent(provider: config.provider, baseURL: config.baseURL, model: config.model,
                              apiKey: "", requestID: id, runtimeEpoch: epoch, profileID: selector, save: save) {
            profileRequest = nil
        }
    }

    var canConfigureCtxAgent: Bool {
        panelCapabilities.supports(.configureModel) && ctxAgentConfiguration != nil && connected && !busy && !ctxConfigurationPending
    }

    private func configurationConnectionLost() {
        if modelCatalogLoading {
            modelCatalogLoading = false
            modelCatalogMessage = "Connection lost; reconnect to refresh the model list."
        }
        if ctxConfigurationPending {
            ctxConfigurationPending = false
            profileRequest = nil
            ctxConfigurationStatus = "Connection lost and the save is unconfirmed; check the current configuration after reconnecting."
        }
    }

    @discardableResult
    func configureCtxAgent(provider: String, baseURL: String, model: String, apiKey: String, permissionReview: CtxAgentReviewSettings? = nil, globalPermissionReview: CtxAgentReviewSettings? = nil, requestID:String? = nil, runtimeEpoch:String? = nil, profileID: String? = nil, save: Bool = true) -> Bool {
        guard canConfigureCtxAgent, let connection else { return false }
        if requestID != nil || runtimeEpoch != nil {
            guard let requestID,UUID(uuidString:requestID) != nil,supportsConfigurationReceipts,runtimeEpoch==taskRuntimeEpoch else {return false}
        }
        ctxConfigurationPending = true
        ctxConfigurationStatus = save ? "Saving to the machine…" : "Applying to this session…"
        var payload: [String: Any] = ["type": "configure", "provider": provider, "base_url": baseURL,
                  "model": model, "api_key": apiKey, "save": save]
        payload["profile_id"] = profileID
        if let requestID,let runtimeEpoch {payload["request_id"]=requestID;payload["runtime_epoch"]=runtimeEpoch}
        if let permissionReview, let data = try? JSONEncoder().encode(permissionReview),
           let value = try? JSONSerialization.jsonObject(with: data) { payload["permission_review"] = value }
        if let globalPermissionReview, let data = try? JSONEncoder().encode(globalPermissionReview),
           let value = try? JSONSerialization.jsonObject(with: data) { payload["global_permission_review"] = value }
        let accepted = sendJSON(payload, through: connection)
        if !accepted { ctxConfigurationPending = false; ctxConfigurationStatus = error ?? "Save failed" }
        return accepted
    }
    @discardableResult func queryCtxAgentConfiguration(requestID:String,runtimeEpoch:String,witness:NativeConnectionWitness)->Bool {
        guard UUID(uuidString:requestID) != nil,supportsConfigurationReceipts,taskRuntimeEpoch==runtimeEpoch,
              matchesNativeConnection(witness),let connection else {return false}
        return sendJSON(["type":"configuration_query","request_id":requestID,"runtime_epoch":runtimeEpoch],through:connection)
    }

    func reloadCtxAgentConfiguration(path: String) {
        guard agentRemote == nil, supportsCtxConfigurationReload,
              ctxAgentConfiguration?.path == path else { return }
        pendingCtxConfigurationPath = path
        ctxConfigurationStatus = "Settings saved; will apply when the session is idle…"
        sendConfigurationIfReady()
    }

    private func sendBrowserResult(_ object: [String: Any], through connection: any AgentPanelConnection) {
        guard let result = object["result"], let data = try? JSONSerialization.data(withJSONObject: result), data.count > 2 * 1024 * 1024 else {
            sendJSON(object, through: connection); return
        }
        // Every part is a complete input message below attach's 4 MiB frame
        // limit. Cancellation or another client's prompt cannot split its JSON.
        let size = 256 * 1024
        let total = (data.count + size - 1) / size
        for index in 0..<total {
            let part = data.subdata(in: index * size..<min(data.count, (index + 1) * size))
            sendJSON(["type":object["type"] as? String == "computer_result" ? "computer_result_chunk" : "browser_result_chunk", "host_id":object["host_id"] ?? "",
                      "request_id":object["request_id"] ?? "", "index":index, "total":total,
                      "data":part.base64EncodedString()], through: connection)
        }
    }

    @discardableResult
    private func sendJSON(_ object: [String: Any], through connection: any AgentPanelConnection) -> Bool {
        do {
            try connection.send(object)
            if let type = transportErrorType, type == object["type"] as? String { error = nil }
            return true
        } catch {
            guard !FeedbackText.isCancellation(error) else { return false }
            self.error = L10n.tr("Could not send: %@", error.localizedDescription)
            transportErrorType = object["type"] as? String
            return false
        }
    }

    private func requestReplayOnce() {
        guard !applyingSnapshot, receivedEvent, !replaySent, let connection else { return }
        replaySent = true
        var request: [String: Any] = ["type": "replay"]
        if let floor = replicaFloor, floor > 0 { request["after"] = floor }
        sendJSON(request, through: connection)
    }

    private func sendConfigurationIfReady() {
        if !applyingSnapshot, receivedEvent, !busy, !ctxConfigurationPending,
           let path = pendingCtxConfigurationPath, let connection {
            pendingCtxConfigurationPath = nil
            ctxConfigurationPending = true
            sendJSON(["type": "reload_configuration", "config_path": path], through: connection)
        }
    }

    private func receiveDecoded(_ items: [StreamEnvelopeReader.Item], hadActivity: Bool) {
        if !connected, hadActivity, connectionTimeout != nil {
            // Keep the watchdog alive while snapshot chunks or large lines are still arriving.
            scheduleConnectionTimeout(generation: connectionGeneration)
        }
        for item in items {
            let before = scrollOffset == nil ? nil : transcriptMark()
            switch item {
            case let .message(data, object):
                if !connected, let type = object["type"] as? String, type != "panel_error",
                   type == "panel_snapshot" || type == "panel_delta" || object["seq"] is NSNumber {
                    connectionResponded()
                }
                consumeDecoded(object, rawData: data)
            case let .decodeError(message):
                self.error = L10n.tr("Could not decode the session snapshot: %@", message)
            }
            if let before { noteUnseen(since: before) }
        }
    }

    private func receive(_ data: Data) {
        if !connected, !data.isEmpty, connectionTimeout != nil {
            // Keep the watchdog alive while snapshot chunks or large lines are still arriving.
            scheduleConnectionTimeout(generation: connectionGeneration)
        }
        pending.append(data)
        var cursor = pending.startIndex
        while let newline = pending[cursor...].firstIndex(of: 0x0A) {
            let line = pending.subdata(in: cursor ..< newline)
            cursor = pending.index(after: newline)
            let before = scrollOffset == nil ? nil : transcriptMark()
            do {
                if let decoded = try syncDecoder.acceptParsed(line) {
                    if !connected, let type = decoded.object["type"] as? String, type != "panel_error",
                       type == "panel_snapshot" || type == "panel_delta" || decoded.object["seq"] is NSNumber {
                        connectionResponded()
                    }
                    consumeDecoded(decoded.object, rawData: decoded.data)
                }
            } catch { self.error = L10n.tr("Could not decode the session snapshot: %@", error.localizedDescription) }
            if let before { noteUnseen(since: before) }
        }
        if cursor > pending.startIndex {
            pending.removeSubrange(pending.startIndex ..< cursor)
        }
    }

    enum StateTrack: String, Codable, Sendable {
        case turn
        case approval
        case userInput
        case stream
        case session
        case backgroundTasks
        case availableCommands
        case modelCatalog
        case modelSelection
        ///
        case modelName
        case permissionModes
        case permissionSelection
        case selectionError
        case configuration
    }

    ///
    ///
    private func isFresh(_ track: StateTrack, _ seq: UInt64) -> Bool {
        seq > (stateSeqs[track] ?? 0)
    }

    private func claims(_ track: StateTrack, _ seq: UInt64) -> Bool {
        guard isFresh(track, seq) else { return false }
        stateSeqs[track] = seq
        return true
    }

    ///
    private func aborted(_ seq: UInt64) -> Bool {
        transcript.aborted(seq)
    }

    ///
    private func settle(_ seq: UInt64) {
        if claims(.approval, seq) { pendingApproval = nil }
        if claims(.userInput, seq) {
            stopTerminalNavigation()
            pendingUserInput = nil
        }
    }

    private func resetSessionActivity(_ seq: UInt64) {
        if claims(.backgroundTasks, seq) { backgroundTasks = [] }
        if claims(.availableCommands, seq) { availableCommands = [] }
        transcript.settleSubtasks(seq, as: .interrupted)
        streaming(nil, at: seq)
        settle(seq)
        asyncUserInputs.removeAll { (asyncInputSeqs[$0.id] ?? 0) < seq }
        if claims(.turn, seq) {
            busy = false
            if !configurationError { error = nil }
            errorClearsOnTurnCompletion = false
        }
        transcript.markSessionRecovered(at: seq)
        transcript.resetToolActivity(before: seq)
    }

    ///
    ///
    func syncAuthority(isBusy: Bool) {
        guard pendingApproval == nil, blockingUserInput == nil,
              !panelActivity.hasBackgroundActivity
        else { return }
        if isBusy {
            if !busy, !detached, !readOnlyHistory { busy = true }
            return
        }
        guard busy else { return }
        busy = false
        transcript.setActiveAssistant(nil)
    }

    private func streaming(_ id: UInt64?, at seq: UInt64) {
        guard claims(.stream, seq) else { return }
        transcript.setActiveAssistant(id)
    }

    private func consume(_ data: Data) {
        autoreleasepool {
            guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            consumeDecoded(event, rawData: data)
        }
    }

    private func consume(_ event: [String: Any]) {
        autoreleasepool { consumeDecoded(event) }
    }

    private func consumeDecoded(_ object: [String: Any], rawData: Data? = nil) {
        guard let rawType = object["type"] as? String else { return }
        let type = rawType == "turn_completed" && object["cancelled"] as? Bool == true ? "turn_cancelled" : rawType

        if type == "prompt_delivery" { acceptDeliveryStatus(object); return }
        if type == "runtime_recovery" {
            guard let serial = (object["serial"] as? NSNumber)?.uint64Value, serial > recoverySerial else { return }
            recoverySerial = serial
            switch object["phase"] as? String {
            case "retrying":
                recoveryLabel = object["message"] as? String ?? "Restoring session…"
                configurationReady = false
                stopTerminalNavigation()
                disconnectBrowser()
                configurationConnectionLost()
                markLocalPromptsUnconfirmed()
                reportUnconfirmedDelivery()
                for index in localPrompts.indices { localPrompts[index].checkedGeneration = nil }
                deliveryVerification?.cancel(); deliveryVerification = nil
            case "restored":
                if let failure = recoveryFailure, error == failure { error = nil }
                recoveryLabel = nil; recoveryFailure = nil; verifyPendingDelivery()
            case "failed": recoveryLabel = nil; recoveryFailure = object["message"] as? String; error = recoveryFailure
            default: break
            }
            return
        }

        if type == "panel_error" {
            markLocalPromptsUnconfirmed()
            error = object["message"] as? String ?? "Session sync failed"; return
        }
        if type == "panel_snapshot" || type == "panel_delta" || type == "panel_history" {
            applyPanelSync(object, rawData: rawData)
            return
        }
        backgroundTaskControls.ingest(object)
        guard let seq = (object["seq"] as? NSNumber)?.uint64Value,
              seen.insert(seq).inserted
        else { return }

        latestEventSequence = max(latestEventSequence, seq)

        receivedEvent = true
        requestReplayOnce()
        sendConfigurationIfReady()

        if transcript.isTerminalPageRecovery(object, agent: agentName, running: busy) {
            stopTerminalNavigation()
            return
        }
        panelActivity.apply(object)
        switch type {
        case "go_pool_snapshot":
            receiveGoPool(object, seq: seq)
        case "configuration_receipt":
            if let receipt=CtxAgentConfigurationReceipt(object),receipt.runtimeEpoch==taskRuntimeEpoch,receipt.sessionID==remoteConfigurationSessionID {
                if let pending = profileRequest, receipt.requestID == pending.id, receipt.outcome != "pending" {
                    profileRequest = nil
                    ctxConfigurationPending = false
                    switch receipt.outcome {
                    case "applied": ctxConfigurationStatus = pending.save ? "Saved as machine default" : "Applied to this session"
                    case "rejected": ctxConfigurationStatus = "The runtime rejected this account switch"
                    default: ctxConfigurationStatus = "The machine hasn't confirmed the configuration result"
                    }
                    queryGoPool()
                }
                let old=configurationReceipts[receipt.requestID]
                if old?.outcome != "applied" && old?.outcome != "rejected" {configurationReceipts[receipt.requestID]=receipt}
            }
        case "recovery_blocked":
            if claims(.turn, seq) { error = object["message"] as? String; busy = false }
        case "turn_metrics":
            break
        case "computer_requested", "computer_finished":
            if agentRemote == nil && computerHostSent { computerHost?.receive(object) }
        case "browser_requested", "browser_finished":
            if supportsBrowser && browserHostSent { browserHost?.receive(object) }
        case "agent_message":
            if object["origin"] as? String != "texo_recovery" {
                transcript.appendTeamMessage(seq, raw: object["text"] as? String ?? "")
            }
        case "user_message":
            // Old bridge processes and their replay logs still send these as
            // user messages. Preserve the current assistant stream and turn.
            if agentName == "claude", object["request_id"] as? String == nil, object["tmux_source"] is String,
               (object["images"] as? [Any] ?? []).isEmpty,
               (object["files"] as? [Any] ?? []).isEmpty,
               let notice = ClaudeTaskNotification.notice(object["text"] as? String ?? "")
                    ?? ClaudeContextCompaction.notice(object["text"] as? String ?? "") {
                transcript.append(seq, .notice, notice)
                break
            }
            streaming(nil, at: seq)
            let refs = (object["images"] as? [[String: Any]] ?? []).compactMap { ref -> AgentStreamMessage.AttachmentRef? in
                guard let id = ref["id"] as? String else { return nil }
                return .init(id: id, name: ref["name"] as? String ?? id, mime: ref["mime"] as? String ?? "")
            }
            let files = (object["files"] as? [[String: Any]] ?? []).compactMap { ref -> AgentStreamMessage.AttachmentRef? in
                guard let id = ref["id"] as? String else { return nil }
                return .init(id: id, name: ref["name"] as? String ?? id, mime: ref["mime"] as? String ?? "")
            }
            let text = object["text"] as? String ?? ""
            if !text.isEmpty || !refs.isEmpty || !files.isEmpty {
                let message = AgentStreamMessage(id: seq, role: .user, text: text, images: refs, files: files,
                    literalUserText: ClaudeContextCompaction.notice(text) != nil
                        && (!(object["tmux_source"] is String) || !refs.isEmpty || !files.isEmpty) ? true : nil,
                    requestID: object["request_id"] as? String)
                reconcileLocalPrompt(message, epoch: syncEpoch)
                transcript.insert(message)
            }
        case "assistant_delta":
            if transcript.captureTerminalRedraw(object, agent: agentName, turnBoundary: stateSeqs[.turn]) { break }
            let delta = object["text"] as? String ?? ""
            guard !delta.isEmpty else { break }
            if let item = object["item"] as? String {
                if let index = transcript.index(of: assistantItems[item]) {
                    if messages[index].browserActivity != nil { break }
                    transcript.appendText(delta, at: index)
                } else {
                    transcript.insert(.init(id: seq, role: .assistant, text: delta))
                    transcript.registerAssistant(item, message: seq)
                }
                let activity = transcript.classifyTerminalActivity(object, agent: agentName, turnBoundary: stateSeqs[.turn])
                streaming(activity ? nil : assistantItems[item], at: seq)
            } else if isFresh(.stream, seq), let index = transcript.index(of: assistantID) {
                transcript.appendText(delta, at: index)
                streaming(messages[index].id, at: seq)
            } else {
                transcript.insert(.init(id: seq, role: .assistant, text: delta))
                streaming(seq, at: seq)
            }
        case "assistant_message":
            if transcript.captureTerminalRedraw(object, agent: agentName, turnBoundary: stateSeqs[.turn]) { break }
            let text = object["text"] as? String ?? ""
            let item = object["item"] as? String
            if let title = CodexBrowserActivity.title(event: object, agent: agentName) {
                let index = item.flatMap { transcript.index(of: assistantItems[$0]) }
                transcript.placeBrowserActivity(seq, raw: text, title: title, replacing: index)
                if let item, index == nil { transcript.registerAssistant(item, message: seq) }
                streaming(nil, at: seq)
                break
            }
            if let item, let index = transcript.index(of: assistantItems[item]) {
                transcript.replaceText(text, at: index)
                transcript.setPhase(object["phase"] as? String, at: index)
            } else if !text.isEmpty {
                transcript.insert(.init(id: seq, role: .assistant, text: text, phase: object["phase"] as? String))
                if let item { transcript.registerAssistant(item, message: seq) }
            }
            let activity = transcript.classifyTerminalActivity(object, agent: agentName, turnBoundary: stateSeqs[.turn])
            streaming(!activity && object["streaming"] as? Bool == true ? (item.flatMap { assistantItems[$0] } ?? seq) : nil, at: seq)
        case "turn_started":
            transcript.markTurnRecovered(at: seq)
            guard claims(.turn, seq) else { break }
            busy = true
            activeTurnID = object["turn_id"] as? String
            error = nil
            errorClearsOnTurnCompletion = false
        case "turn_completed":
            transcript.markTurnRecovered(at: seq, completed: true)
            transcript.settleSubtasks(seq, as: .unavailable)
            streaming(nil, at: seq)
            settle(seq)
            guard claims(.turn, seq) else { break }
            busy = false
            activeTurnID = nil
            if errorClearsOnTurnCompletion {
                // StopFailure also closes the turn. Keep the composer in sync with its banner.
                let stillLimited = error.map(AgentRecoverableError.isClaudeLimit) == true && transcript.rows.contains {
                    if case .error(let message) = $0 { return message.text == error }
                    return false
                }
                if !stillLimited { error = nil; errorClearsOnTurnCompletion = false }
            }
            if !applyingSnapshot, !replayingReplica, let quotaModel, let agent = effectiveQuotaAgent {
                let tokens = Self.extractTurnTokens(object)
                quotaModel.noteTurnCompleted(machine: effectiveQuotaMachine, agent: agent, tokens: tokens)
            }
        case "background_started":
            transcript.markTurnRecovered(at: seq)
            guard claims(.turn, seq) else { break }
            busy = false
            activeTurnID = nil
            error = nil
            errorClearsOnTurnCompletion = false
        case "background_cleared":
            if agentName == "antigravity" { transcript.completeRunningTools(before: seq) }
            guard claims(.turn, seq) else { break }
            busy = false
            activeTurnID = nil
        case "turn_cancelled":
            transcript.settleSubtasks(seq, as: .interrupted)
            streaming(nil, at: seq)
            transcript.cancelTurn(seq)
            settle(seq)
            guard claims(.turn, seq) else { break }
            busy = false
            activeTurnID = nil
        case "protocol_error"
            where (object["message"] as? String ?? "").contains("replay"):
            break
        case "configuration_error":
            if let epoch = object["runtime_epoch"] as? String, epoch != taskRuntimeEpoch { break }
            if let pending = profileRequest {
                guard object["request_id"] as? String == pending.id,
                      object["runtime_epoch"] as? String == taskRuntimeEpoch else { break }
                profileRequest = nil
            }
            guard claims(.configuration, seq) else { break }
            let raw = object["message"] as? String ?? "Model configuration failed"
            let reason = object["reason"] as? String
            let profileFailure = lastProfileID != nil && object["request_id"] as? String == lastProfileID
            let message = profileFailure ? GoPoolSnapshot.failure(raw) : raw
            configurationReady = object["ready"] as? Bool ?? false
            ctxConfigurationPending = false
            ctxConfigurationStatus = message
            error = message
            configurationError = true
            transcript.append(seq, .error, message, errorReason: reason)
        case "model_selection_error", "permission_mode_error":
            // Errors do not supersede the last successful selection during replay.
            guard claims(.selectionError, seq) else { break }
            selectionErrorControl = type == "permission_mode_error" ? "permission":"model"
            if type == "model_selection_error" {
                turnPendingControls.remove(.model)
                turnPendingControls.remove(.effort)
                runtimePendingControls.remove(.model)
                runtimePendingControls.remove(.effort)
            } else {
                turnPendingControls.remove(.permission)
                runtimePendingControls.remove(.permission)
            }
            let message = object["message"] as? String ?? "Model selection failed"
            error = message
            transcript.append(seq, .error, message)
        case "protocol_error" where object["operation"] as? String == "workspace_trust":
            let id = object["approval_id"] as? String
            guard let id, claims(.approval, seq) else { break }
            if workspaceTrustPendingID == id { workspaceTrustPendingID = nil }
            error = object["message"] as? String ?? "Folder trust wasn't saved; retry"
            workspaceTrustErrorID = id
        case "turn_failed", "protocol_error":
            if localPrompts.contains(where: { seq > $0.afterSequence }) { markLocalPromptsUnconfirmed() }
            transcript.settleSubtasks(seq, as: .interrupted)
            streaming(nil, at: seq)
            let message = object["message"] as? String ?? "Agent error"
            let reason = object["reason"] as? String
            let code = object["code"] as? String
            let errorReason = AgentRecoverableError.resolveReason(code: code, reason: reason)
            transcript.append(seq, .error, message, errorReason: errorReason)
            settle(seq)
            guard claims(.turn, seq) else { break }
            busy = false
            activeTurnID = nil
            error = message
            let recoverableKind = AgentRecoverableError.classify(reason: errorReason, message: message)
            errorClearsOnTurnCompletion = recoverableKind == .runtimeExited
                || recoverableKind == .transientError
                || recoverableKind == .quotaExhausted
                || recoverableKind == .authRequired
            if (code == "quota_exhausted" || reason == "quota_exhausted"), let quotaModel, let agent = effectiveQuotaAgent {
                if quotaModel.ingestSessionEvent(
                    sessionID: sessionID,
                    machine: effectiveQuotaMachine,
                    agent: agent,
                    model: selectedModel ?? modelName,
                    object: object,
                    seq: seq,
                    isReplaying: applyingSnapshot || replayingReplica
                ) {
                    syncUsageFromQuotaModel()
                }
            }
        case "steer_rejected":
            let message = object["message"] as? String ?? "This message couldn't be appended to the current turn"
            error = message
            transcript.append(seq, .error, message)
        case "configuration_required":
            guard claims(.configuration, seq) else { break }
            configurationReady = false
            if object["ui_configuration"] as? Bool == true {
                ctxAgentConfiguration = CtxAgentConfigurationInfo(event: object)
            }
            let message = object["message"] as? String ?? "This agent isn't ready yet"
            error = message
            configurationError = true
        case "configuration_applied":
            let confirmed = Self.isConfirmedConfigurationApplied(object)
            if confirmed {
                transcript.markConfigurationRecovered(at: seq)
            }
            if confirmed ? claims(.configuration, seq) : (!configurationError && isFresh(.configuration, seq)) {
                configurationReady = true
                if confirmed && configurationError { error = nil }
                if object["ui_configuration"] as? Bool == true {
                    ctxAgentConfiguration = CtxAgentConfigurationInfo(event: object)
                    if ctxConfigurationPending && profileRequest == nil {
                        ctxConfigurationPending = false
                        ctxConfigurationStatus = "Saved and applied. Send a message to verify the connection."
                    }
                }
            }
            if let model = object["model"] as? String, !model.isEmpty, claims(.modelName, seq) {
                modelName = displayName(of: model)
            }
            if let sid = (object["session_id"] as? String) ?? (object["thread_id"] as? String), !sid.isEmpty {
                reportedAgentSessionID = sid
            }
        case "tool_requested":
            streaming(nil, at: seq)
            transcript.requestTool(object, sequence: seq, sessionBoundary: stateSeqs[.session] ?? 0)
            refreshApprovalArguments(from: transcript)
        case "approval_review_started":
            transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0) { $0.reviewing = true }
        case "approval_reviewed":
            transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0) { $0.reviewing = false }
        case "tool_started":
            transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0) { $0.phase = .running; $0.reviewing = false }
        case "tool_reused":
            transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0) { $0.phase = .reused }
        case "tool_completed":
            let success = object["success"] as? Bool ?? false
            let output = (object["display"] as? String) ?? (object["output"] as? String ?? "")
            transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0) {
                $0.phase = .done(success: success)
                $0.output = String(output.prefix(2_000))
            }
        case "approval_required":
            let callID = object["call_id"] as? String ?? ""
            let name = object["name"] as? String ?? "tool"
            let approval = AgentStreamApproval(
                id: object["approval_id"] as? String ?? "",
                callID: callID, name: name,
                summary: object["summary"] as? String ?? "Approval Required",
                rawInput: AgentStreamApproval.inputDescription(object["input"])
                    ?? transcript.rawToolArguments(callID: callID, name: name),
                allowedDecisions: object["allowed_decisions"] as? [String],
                workspacePath: object["workspace_path"] as? String,
                requiresTerminal: object["requires_terminal"] as? Bool,
                trustScope: object["trust_scope"] as? String
            )
            if !approval.id.isEmpty, claims(.approval, seq) {
                if approval.name == "workspace_trust", let previous = pendingApproval,
                   previous.id != approval.id, workspaceTrustErrorID == previous.id { error = nil }
                pendingApproval = approval
            }
            if approval.name != "workspace_trust" {
                transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0,
                                      origin: .approval) { $0.phase = .waitingApproval }
            }
        case "workspace_trust_terminal":
            if workspaceTrustPendingID == object["approval_id"] as? String {
                workspaceTrustPendingID = nil
                error = "This runtime version can't confirm folder trust in the panel yet."
                workspaceTrustErrorID = object["approval_id"] as? String
            }
        case "approval_resolved":
            if claims(.approval, seq) {
                if workspaceTrustPendingID == object["approval_id"] as? String { workspaceTrustPendingID = nil }
                if object["name"] as? String == "workspace_trust",
                   workspaceTrustErrorID == object["approval_id"] as? String { error = nil }
                pendingApproval = nil
            }
            let decision = object["decision"] as? String ?? "deny"
            if object["name"] as? String != "workspace_trust" {
                if decision == "deny" {
                    transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0,
                                          origin: .existing) { $0.phase = .denied }
                } else {
                    transcript.retireApprovalOnlyRow(callID: object["call_id"] as? String ?? "", fallbackID: seq)
                }
            }
        case "approval_skipped":
            transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0) { $0.phase = .approvedSession }
        case "notice":
            let text = object["message"] as? String ?? ""
            if !text.isEmpty, !Self.legacySessionDiscoveryNotices.contains(text) {
                transcript.insert(.init(id: seq, role: .notice, text: text, plan: text.hasPrefix("[") ? AgentTaskPlan(legacyNotice: text) : nil,
                             notification: AgentTaskNotification(event: object) ?? AgentTaskNotification(legacyNotice: text)))
            }
        case "plan_updated":
            if let plan = AgentTaskPlan(event: object) {
                transcript.insert(.init(id: seq, role: .notice, text: plan.transcriptText, callID: object["call_id"] as? String, plan: plan))
            }
        case "tasks_updated":
            if claims(.backgroundTasks, seq) {
                taskControlProvider=object["provider"] as? String
                backgroundTasks = (object["tasks"] as? [[String: Any]] ?? []).compactMap(AgentBackgroundTask.init)
                projectTaskRuntime()
            }
        case "task_control_receipt", "task_control_error":
            break
        case "task_control_storage_error":
            backgroundTaskControls.storageError(object["message"] as? String ?? "The original background receipt store is unavailable")
        case "task_control_storage_recovered":
            backgroundTaskControls.storageError(nil)
        case "subagent_started", "subagent_progress", "subagent_completed":
            updateSubtasks(object, at: seq)
        case "context_compacted":
            if quotaModel != nil {
                localContextUsage.ingest(object, seq: seq)
                syncUsageFromQuotaModel()
            } else {
                usage.ingest(object, seq: seq)
            }
        case "session_started":
            transcript.markSessionRecovered(at: seq)
            guard claims(.session, seq) else { break }
            goPool = nil
            goPoolSequence = seq
            lastProfileID = nil
            if profileRequest != nil {
                profileRequest = nil
                ctxConfigurationPending = false
                ctxConfigurationStatus = "The runtime restarted; check the current account"
            }
            promptInstance = object["prompt_instance"] as? String
            resetSessionActivity(seq)
            if let dir = object["cwd"] as? String, !dir.isEmpty { cwd = dir }
            panelCapabilities = AgentPanelCapabilities(session: object)
            if taskRuntimeEpoch != object["runtime_epoch"] as? String {configurationReceipts.removeAll()}
            taskRuntimeEpoch=object["runtime_epoch"] as? String
            taskControlProvider=nil
            if let agent = object["agent"] as? String, !agent.isEmpty { agentName = agent }
            syncUsageFromQuotaModel()
            projectTaskRuntime()
            transcript.identifyBrowserActivities(agent: agentName)
            if agentName == "claude" {
                let normalized = messages.map { Self.claudeNotification($0, agent: agentName) }
                if normalized != messages { transcript.replaceMessages(normalized) }
                transcript.identifyTerminalActivities(agent: agentName, turnBoundary: stateSeqs[.turn])
            }
            if agentName == "claude" { fillCostsFromCtx() }
            connectBrowserIfReady()
            if !applyingSnapshot { verifyPendingDelivery() }
        case "model_catalog":
            guard claims(.modelCatalog, seq) else { break }
            modelCatalogLoading = object["loading"] as? Bool ?? false
            modelCatalogMessage = object["message"] as? String ?? ""
            models = (object["models"] as? [[String: Any]] ?? []).compactMap { m in
                guard let id = m["id"] as? String else { return nil }
                let thinking = (m["thinking_options"] as? [String: String]).flatMap { values -> PanelThinkingOptions? in
                    guard let on = values["on"], let off = values["off"], on != off, id == on || id == off else { return nil }
                    return PanelThinkingOptions(on: on, off: off)
                }
                return PanelModelOption(
                    id: id,
                    name: m["name"] as? String ?? id,
                    description: m["description"] as? String ?? "",
                    efforts: m["efforts"] as? [String] ?? [],
                    defaultEffort: m["default_effort"] as? String,
                    images: m["images"] as? Bool ?? false,
                    isDefault: m["is_default"] as? Bool ?? false,
                    thinkingOptions: thinking
                )
            }
        case "model_selected":
            guard claims(.modelSelection, seq) else { break }
            let previousModel = selectedModel
            let previousEffort = selectedEffort
            if let model = object["model"] as? String, !model.isEmpty {
                selectedModel = model
                if claims(.modelName, seq) { modelName = displayName(of: model) }
            }
            selectedEffort = object["effort"] as? String
            // ACP's applied receipt omits `pending`; only explicit true is a queued change.
            if object["pending"] as? Bool == true {
                if selectedModel != previousModel { runtimePendingControls.insert(.model) }
                if selectedEffort != previousEffort { runtimePendingControls.insert(.effort) }
                if selectedModel == previousModel && selectedEffort == previousEffort
                    && runtimePendingControls.isDisjoint(with: [.model, .effort]) {
                    runtimePendingControls.insert(.model)
                }
            } else {
                runtimePendingControls.remove(.model)
                runtimePendingControls.remove(.effort)
            }
            effortCosts = (object["effort_costs"] as? [String: Any] ?? [:]).compactMapValues {
                ($0 as? NSNumber)?.doubleValue
            }
            effortNotes = object["effort_notes"] as? [String: String] ?? [:]
            if effortCosts.isEmpty { fillCostsFromCtx() }
        case "reasoning_delta":
            let delta = object["text"] as? String ?? ""
            guard let item = object["item"] as? String, !delta.isEmpty else { break }
            if let index = transcript.index(of: assistantItems[item]) {
                transcript.appendText(delta, at: index)
            } else {
                transcript.insert(.init(id: seq, role: .reasoning, text: delta))
                transcript.registerAssistant(item, message: seq)
            }
        case "reasoning_message":
            let text = object["text"] as? String ?? ""
            let item = object["item"] as? String
            if let item, let index = transcript.index(of: assistantItems[item]) {
                transcript.replaceText(text, at: index)
            } else if !text.isEmpty {
                transcript.insert(.init(id: seq, role: .reasoning, text: text))
                if let item { transcript.registerAssistant(item, message: seq) }
            }
        case "user_input_required":
            let isUrlMode = (object["mode"] as? String) == "url"
            let questions = (object["questions"] as? [[String: Any]] ?? []).map { q -> AgentStreamUserInput.Question in
                let question = q["question"] as? String ?? ""
                let options = (q["options"] as? [[String: Any]] ?? []).compactMap { o -> AgentStreamUserInput.Option? in
                    guard let label = o["label"] as? String, !label.isEmpty else { return nil }
                    return .init(label: label, description: o["description"] as? String ?? "")
                }
                let allowOther: Bool
                if let explicit = q["allow_other"] as? Bool {
                    allowOther = explicit
                } else if isUrlMode {
                    allowOther = false
                } else if q.keys.contains("other_field") && !options.isEmpty {
                    allowOther = (q["other_field"] as? String).map { !$0.isEmpty } ?? false
                } else {
                    allowOther = true
                }
                return .init(
                    id: q["id"] as? String ?? question,
                    header: q["header"] as? String ?? "Question",
                    question: question,
                    options: options,
                    multiSelect: q["multi_select"] as? Bool ?? false,
                    allowOther: allowOther,
                    required: q["required"] as? Bool ?? true
                )
            }
            let input = AgentStreamUserInput(
                id: object["request_id"] as? String ?? "",
                callID: object["call_id"] as? String ?? "",
                questions: questions,
                terminalInteraction: AgentTerminalInteraction.decode(object["terminal_interaction"]),
                delivery: object["delivery"] as? String
            )
            if agentName == "claude", input.terminalIsRunning {
                asyncUserInputs.removeAll { $0.terminalIsRunning || $0.id == input.id }
                if pendingUserInput?.id == input.id { pendingUserInput = nil }
                break
            }
            if input.isAsync {
                if !input.id.isEmpty, seq > (stateSeqs[.session] ?? 0), seq > (asyncInputSeqs[input.id] ?? 0) {
                    asyncInputSeqs[input.id] = seq
                    asyncUserInputs.removeAll { $0.id == input.id }
                    asyncUserInputs.append(input)
                    asyncUserInputs.sort { (asyncInputSeqs[$0.id] ?? 0) < (asyncInputSeqs[$1.id] ?? 0) }
                }
            } else if !input.id.isEmpty, claims(.userInput, seq) {
                if input.terminalRequiresResponse {
                    asyncUserInputs.removeAll { $0.terminalRequiresResponse || $0.terminalIsRunning }
                }
                pendingUserInput = input
                if !applyingSnapshot { advanceTerminalNavigation(input) }
            }
            // Terminal prompts are not model tool calls, including a parsed
            // tmux page rendered through the shared questionnaire instead.
            if input.terminalMenu == nil && input.terminalCard == nil && !input.isAsync {
                transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0,
                                      origin: .existing) { $0.phase = .waitingApproval }
            }
        case "user_input_resolved":
            if object["delivery"] as? String == "async" {
                let id = object["request_id"] as? String ?? ""
                if seq > (asyncInputSeqs[id] ?? 0) {
                    asyncInputSeqs[id] = seq
                    asyncUserInputs.removeAll { $0.id == id }
                }
                if object["cancelled"] as? Bool == true {
                    let questions = object["questions"] as? [[String: Any]] ?? []
                    let text = questions.compactMap { $0["question"] as? String }.joined(separator: "；")
                    transcript.insert(.init(id: seq, role: .notice, text: "Skipped question:" + text))
                }
                break
            }
            if claims(.userInput, seq) {
                if object["cancelled"] as? Bool == true { stopTerminalNavigation() }
                if !navigatingTerminalMenu { pendingUserInput = nil }
            }
            if object["cancelled"] as? Bool == true {
                transcript.updateTool(object, fallbackID: seq, sessionBoundary: stateSeqs[.session] ?? 0,
                                      origin: .existing) { $0.phase = .denied }
            }
        case "permission_modes":
            guard claims(.permissionModes, seq) else { break }
            permissionModes = (object["modes"] as? [[String: Any]] ?? []).compactMap { m in
                guard let id = m["id"] as? String else { return nil }
                return PanelPermissionMode(
                    id: id, name: m["name"] as? String ?? id, description: m["description"] as? String ?? ""
                )
            }
        case "available_commands":
            guard claims(.availableCommands, seq) else { break }
            availableCommands = AgentSlashCommand.parse(object["commands"])
        case "permission_mode_selected":
            guard claims(.permissionSelection, seq) else { break }
            selectedPermissionMode = object["mode"] as? String
            if object["pending"] as? Bool == true {
                runtimePendingControls.insert(.permission)
            } else {
                runtimePendingControls.remove(.permission)
            }
        case "rate_limit":
            if let quotaModel, let agent = effectiveQuotaAgent {
                if quotaModel.ingestSessionEvent(
                    sessionID: sessionID,
                    machine: effectiveQuotaMachine,
                    agent: agent,
                    model: selectedModel ?? modelName,
                    object: object,
                    seq: seq,
                    isReplaying: applyingSnapshot || replayingReplica
                ) {
                    syncUsageFromQuotaModel()
                }
            } else {
                usage.ingest(object, seq: seq)
            }
        case "context_usage":
            if quotaModel != nil {
                localContextUsage.ingest(object, seq: seq)
                syncUsageFromQuotaModel()
            } else {
                usage.ingest(object, seq: seq)
            }
        default:
            break
        }
        sendConfigurationIfReady()
    }


    private func updateSubtasks(_ event: [String: Any], at seq: UInt64) {
        guard let change = transcript.updateSubtasks(event, at: seq,
            sessionBoundary: stateSeqs[.session], turnBoundary: stateSeqs[.turn]) else { return }
        expandedSubtasks[change.anchor] = expandedSubtasks.removeValue(forKey: change.previous)
        for task in change.tasks {
            let old = Self.subtaskKey(change.previous, task), new = Self.subtaskKey(change.anchor, task)
            expandedSubtaskDetails[new] = expandedSubtaskDetails.removeValue(forKey: old)
            expandedSubtaskInstructions[new] = expandedSubtaskInstructions.removeValue(forKey: old)
        }
    }

}
