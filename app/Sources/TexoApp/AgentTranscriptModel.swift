import TexoCore
import Foundation

/// Canonical transcript data and mutations. This model has no View, Combine
/// binding, expansion state, scroll owner, or native rendering dependency.
@MainActor
final class AgentTranscriptModel {
    private(set) var messages: [AgentStreamMessage] = [] {
        didSet {
            revision &+= 1
            if !preservingGrouped {
                grouped = nil
                groupedPrefixVersion &+= 1
            }
            if !suppressChangeNotification { onChange?() }
        }
    }
    private(set) var revision: UInt64 = 0
    var onChange: (() -> Void)?
    private(set) var toolSeqs: [String: UInt64] = [:]
    private(set) var toolIndex: [String: UInt64] = [:]
    private(set) var approvalOnlyCalls: Set<String> = []
    enum ToolRowOrigin { case tool, approval, existing }
    private(set) var assistantItems: [String: UInt64] = [:]
    private(set) var assistantID: UInt64?
    private(set) var cancelledTurns: Set<UInt64> = []
    private var lastCancellation: UInt64 = 0
    private(set) var sessionRecoverySequence: UInt64 = 0
    private(set) var turnRecoverySequence: UInt64 = 0
    private(set) var turnStartSequence: UInt64 = 0
    private(set) var configurationRecoverySequence: UInt64 = 0
    private var grouped: [AgentTranscriptRow]?
    private var hasVisibleRecoverableError = false
    private var terminalRecoveryRestart: UInt64?

    /// Old bridges report a replaced page as a protocol error and immediately
    /// re-emit turn_started. Neither event ends/restarts the actual Claude turn.
    func isTerminalPageRecovery(_ event: [String: Any], agent: String?, running: Bool) -> Bool {
        guard agent == "claude", let seq = (event["seq"] as? NSNumber)?.uint64Value else { return false }
        if event["type"] as? String == "protocol_error", event["message"] as? String == ClaudeTerminalActivity.pageChangedMessage {
            terminalRecoveryRestart = seq + 1
            return true
        }
        if running, event["type"] as? String == "turn_started", terminalRecoveryRestart == seq {
            // The same sequence is replayed again in snapshot state.
            return true
        }
        return false
    }

    var rows: [AgentTranscriptRow] {
        if let grouped { return grouped }
        let value = Self.group(
            messages,
            sessionRecoverySequence: sessionRecoverySequence,
            turnRecoverySequence: turnRecoverySequence,
            turnStartSequence: turnStartSequence,
            configurationRecoverySequence: configurationRecoverySequence
        )
        grouped = value
        hasVisibleRecoverableError = value.contains { row in
            if case .error(let m) = row {
                return AgentRecoverableError.classify(reason: m.errorReason, message: m.text) != nil
            }
            return false
        }
        return value
    }

    private(set) var groupedPrefixVersion: UInt64 = 0
    private var preservingGrouped = false
    private var suppressChangeNotification = false

    func replaceMessages(_ value: [AgentStreamMessage]) { messages = value.map(Self.restoreTeamMessage) }

    /// Old disk caches stored team events as notices with this exact prefix.
    /// Never classify user/assistant prose by the envelope's contents.
    static func restoreTeamMessage(_ message: AgentStreamMessage) -> AgentStreamMessage {
        guard message.role == .notice,
              message.teamMessage != nil || message.text.hasPrefix(AgentTeamMessage.legacyPrefix) else { return message }
        var restored = message
        let raw = message.text.hasPrefix(AgentTeamMessage.legacyPrefix)
            ? String(message.text.dropFirst(AgentTeamMessage.legacyPrefix.count)) : message.text
        restored.teamMessage = AgentTeamMessage(raw: raw)
        return restored
    }

    func placeBrowserActivity(_ id: UInt64, raw: String, title: String, replacing index: Int?) {
        if let index {
            let old = messages[index]
            guard old.browserActivity != title || old.text != raw else { return }
            messages[index] = .init(id: old.id, role: .notice, text: raw, browserActivity: title)
        } else {
            insert(.init(id: id, role: .notice, text: raw, browserActivity: title))
        }
    }

    func setPhase(_ phase: String?, at index: Int) {
        guard let phase, messages[index].phase != phase else { return }
        messages[index].phase = phase
    }

    func identifyBrowserActivities(agent: String?) {
        guard agent == "codex" else { return }
        let converted = messages.map(Self.legacyBrowserActivity)
        if converted != messages { messages = converted }
    }

    static func legacyBrowserActivity(_ message: AgentStreamMessage) -> AgentStreamMessage {
        guard message.role == .assistant, message.browserActivity == nil,
              message.images.isEmpty, (message.files ?? []).isEmpty,
              let title = CodexBrowserActivity.title(text: message.text, phase: message.phase, agent: "codex") else { return message }
        return .init(id: message.id, role: .notice, text: message.text, browserActivity: title)
    }

    func appendTeamMessage(_ id: UInt64, raw: String) {
        insert(.init(id: id, role: .notice, text: raw, teamMessage: AgentTeamMessage(raw: raw)))
    }

    func restoreIndexes(tools: [String: UInt64], phases: [String: UInt64],
                        assistants: [String: UInt64], activeAssistant: UInt64?, cancelled: Set<UInt64>,
                        sessionRecovery: UInt64 = 0, turnRecovery: UInt64 = 0, turnStart: UInt64 = 0, configurationRecovery: UInt64 = 0) {
        toolIndex = tools; toolSeqs = phases; assistantItems = assistants
        approvalOnlyCalls.removeAll()
        assistantID = activeAssistant; cancelledTurns = cancelled
        lastCancellation = cancelled.max() ?? 0
        sessionRecoverySequence = sessionRecovery; turnRecoverySequence = turnRecovery
        turnStartSequence = turnStart
        configurationRecoverySequence = configurationRecovery
        grouped = nil
    }
    func markSessionRecovered(at sequence: UInt64) {
        guard sequence > sessionRecoverySequence else { return }
        sessionRecoverySequence = sequence
        invalidateIfRecoverableErrorPresent()
    }
    func markTurnRecovered(at sequence: UInt64, completed: Bool = false) {
        guard sequence > turnRecoverySequence || (!completed && sequence > turnStartSequence) else { return }
        if !completed { turnStartSequence = max(turnStartSequence, sequence) }
        turnRecoverySequence = max(turnRecoverySequence, sequence)
        invalidateIfRecoverableErrorPresent()
    }
    func markConfigurationRecovered(at sequence: UInt64) {
        guard sequence > configurationRecoverySequence else { return }
        configurationRecoverySequence = sequence
        invalidateIfRecoverableErrorPresent()
    }
    private func invalidateIfRecoverableErrorPresent() {
        guard messages.contains(where: { $0.role == .error && AgentRecoverableError.classify(reason: $0.errorReason, message: $0.text) != nil }) else { return }
        grouped = nil
        groupedPrefixVersion &+= 1
        revision &+= 1
        if !suppressChangeNotification { onChange?() }
    }
    func setActiveAssistant(_ id: UInt64?) { assistantID = id }
    func registerAssistant(_ item: String, message: UInt64) { assistantItems[item] = message }
    func cancelTurn(_ sequence: UInt64) {
        cancelledTurns.insert(sequence)
        lastCancellation = max(lastCancellation, sequence)
        settleCancelledTools()
    }

    private func cancelledPhase(_ tool: AgentStreamMessage.ToolCall, at sequence: UInt64) -> AgentStreamMessage.ToolCall.Phase {
        guard sequence < lastCancellation, [.requested, .running, .waitingApproval, .approvedSession].contains(tool.phase),
              !["AskUserQuestion", "request_user_input", "Run ask_question", "ask_question"].contains(tool.name)
        else { return tool.phase }
        return .interrupted
    }

    func settleCancelledTools() {
        guard lastCancellation > 0 else { return }
        for index in messages.indices {
            guard var tool = messages[index].tool, let call = messages[index].callID,
                  cancelledPhase(tool, at: toolSeqs[call] ?? messages[index].id) != tool.phase else { continue }
            tool.phase = .interrupted
            tool.reviewing = false
            messages[index].tool = tool
        }
    }
    func aborted(_ sequence: UInt64) -> Bool {
        cancelledTurns.contains(sequence) || messages.contains { $0.id == sequence && $0.role == .error }
    }
    private static func hasVisibleText(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if !CharacterSet.whitespacesAndNewlines.contains(scalar) { return true }
        }
        return false
    }

    private static func isSimpleVisibleAssistant(_ m: AgentStreamMessage) -> Bool {
        guard m.role == .assistant,
              m.terminalActivity != true,
              m.terminalPreview != true,
              m.plan == nil,
              m.subtasks == nil else { return false }
        if !m.images.isEmpty || !(m.files ?? []).isEmpty { return true }
        return hasVisibleText(m.text)
    }

    private func mutateTailAssistantText(at index: Int, _ update: (inout String) -> Void) {
        guard index == messages.count - 1,
              var rows = grouped,
              messages[index].role == .assistant,
              messages[index].terminalActivity != true,
              messages[index].terminalPreview != true,
              messages[index].plan == nil,
              messages[index].subtasks == nil else {
            update(&messages[index].text)
            return
        }
        var copy = messages[index]
        update(&copy.text)
        guard Self.isSimpleVisibleAssistant(copy) else {
            messages[index].text = copy.text
            return
        }
        var appended = false
        if case .assistant(let prev) = rows.last, prev.id == copy.id {
            rows[rows.count - 1] = .assistant(copy)
        } else if rows.last.map({ $0.id < copy.id }) ?? true {
            rows.append(.assistant(copy))
            appended = true
        } else {
            messages[index].text = copy.text
            return
        }
        preservingGrouped = true
        suppressChangeNotification = true
        messages[index] = copy
        grouped = rows
        if appended { groupedPrefixVersion &+= 1 }
        preservingGrouped = false
        suppressChangeNotification = false
        onChange?()
    }

    func appendText(_ text: String, at index: Int) {
        mutateTailAssistantText(at: index) { $0 += text }
    }

    func replaceText(_ text: String, at index: Int) {
        mutateTailAssistantText(at: index) { $0 = text }
    }
    @discardableResult
    func classifyTerminalActivity(_ event: [String: Any], agent: String?, turnBoundary: UInt64?) -> Bool {
        guard let item = event["item"] as? String, let index = index(of: assistantItems[item]) else { return false }
        let preview = (agent == nil || agent == "claude") && item.hasPrefix("terminal-") && event["tmux_source"] == nil
            && messages[index].images.isEmpty && (messages[index].files ?? []).isEmpty
        let authoritative = (agent == nil || agent == "claude") && item.hasPrefix("terminal-")
            && (event["tmux_source"] as? String)?.hasPrefix("transcript:") == true
        let provenance: Bool? = preview ? true : authoritative ? false : nil
        if messages[index].terminalPreview != provenance { messages[index].terminalPreview = provenance }
        let confirmed: Bool? = agent == "claude" && provenance != nil ? true : nil
        if messages[index].claudeTerminalConfirmed != confirmed { messages[index].claudeTerminalConfirmed = confirmed }
        let sourceSequence = provenance == nil ? nil : (event["seq"] as? NSNumber)?.uint64Value
        if messages[index].terminalSourceSequence != sourceSequence { messages[index].terminalSourceSequence = sourceSequence }
        if authoritative, messages[index].terminalFallback != nil { messages[index].terminalFallback = nil }
        let progress = preview && agent == "claude" ? ClaudeTerminalActivity.parse(messages[index].text) : nil
        let activity = progress != nil
        if let progress {
            var batch = AgentSubtasks(terminalProgress: progress, sequence: (event["seq"] as? NSNumber)?.uint64Value ?? messages[index].id)
            if let turnBoundary { batch.settle(before: turnBoundary, as: aborted(turnBoundary) ? .interrupted : .unavailable) }
            if messages[index].subtasks != batch { messages[index].subtasks = batch }
        } else if messages[index].terminalActivity == true { messages[index].subtasks = nil }
        let classification: Bool? = activity ? true : nil
        if messages[index].terminalActivity != classification { messages[index].terminalActivity = classification }
        return activity
    }
    func captureTerminalRedraw(_ event: [String: Any], agent: String?, turnBoundary: UInt64?) -> Bool {
        guard agent == "claude", event["tmux_source"] == nil,
              let item = event["item"] as? String, item.hasPrefix("terminal-"),
              let source = index(of: assistantItems[item]), messages[source].terminalPreview == false,
              let sequence = (event["seq"] as? NSNumber)?.uint64Value else { return false }
        let previewItem = item + "#screen"
        let existing = index(of: assistantItems[previewItem])
        if let existing, (messages[existing].terminalSourceSequence ?? messages[existing].id) >= sequence { return true }
        let sourceID = messages[source].id
        let text = event["text"] as? String ?? ""
        let value = event["type"] as? String == "assistant_delta"
            ? (existing.map { messages[$0].text } ?? messages[source].text) + text : text
        let id: UInt64
        if let existing { messages[existing].text = value; id = messages[existing].id }
        else { insert(.init(id: sequence, role: .assistant, text: value)); registerAssistant(previewItem, message: sequence); id = sequence }
        if let preview = index(of: id) { messages[preview].terminalPreviewOf = sourceID }
        var previewEvent = event
        previewEvent["item"] = previewItem
        classifyTerminalActivity(previewEvent, agent: agent, turnBoundary: turnBoundary)
        return true
    }
    func identifyTerminalActivities(agent: String?, turnBoundary: UInt64?) {
        guard agent == "claude" else { return }
        for (item, id) in assistantItems {
            guard let index = index(of: id), let preview = messages[index].terminalPreview else { continue }
            var event: [String:Any] = ["item": item, "seq": messages[index].terminalSourceSequence ?? messages[index].subtasks?.tasks.map(\.sequence).max() ?? id]
            if !preview { event["tmux_source"] = "transcript:cached-source" }
            classifyTerminalActivity(event, agent: agent, turnBoundary: turnBoundary)
        }
    }
    func append(_ id: UInt64, _ role: AgentStreamMessage.Role, _ text: String, errorReason: String? = nil) {
        guard !text.isEmpty else { return }
        insert(.init(id: id, role: role, text: text, errorReason: errorReason))
    }
    func mergeHistory(from older: AgentTranscriptModel, before upper: UInt64) {
        let current = Set(messages.map(\.id))
        messages = (older.messages.filter { $0.id < upper && !current.contains($0.id) } + messages).sorted { $0.id < $1.id }
        for (key, value) in older.assistantItems where assistantItems[key] == nil { assistantItems[key] = value }
        for (key, value) in older.toolIndex where toolIndex[key] == nil { toolIndex[key] = value }
        for (key, value) in older.toolSeqs where toolSeqs[key] == nil { toolSeqs[key] = value }
        cancelledTurns.formUnion(older.cancelledTurns)
        lastCancellation = max(lastCancellation, older.lastCancellation)
        settleCancelledTools()
    }
    func resetToolActivity(before sequence: UInt64) {
        for index in messages.indices {
            guard var tool = messages[index].tool, let call = messages[index].callID,
                  (toolSeqs[call] ?? messages[index].id) < sequence,
                  [.requested, .running, .waitingApproval, .approvedSession].contains(tool.phase) else { continue }
            tool.phase = .interrupted
            messages[index].tool = tool
        }
    }
    func completeRunningTools(before sequence: UInt64) {
        for index in messages.indices {
            guard var tool = messages[index].tool, let call = messages[index].callID,
                  (toolSeqs[call] ?? messages[index].id) < sequence,
                  [.requested, .running].contains(tool.phase),
                  !["AskUserQuestion", "request_user_input", "Run ask_question", "ask_question"].contains(tool.name)
            else { continue }
            tool.phase = .done(success: true)
            toolSeqs[call] = sequence
            messages[index].tool = tool
        }
    }
    func rawToolArguments(callID: String, name: String) -> String? {
        guard let index = index(of: toolIndex[callID]), let tool = messages[index].tool,
              tool.name == name else { return nil }
        return tool.rawArguments
    }

    func requestTool(_ object: [String: Any], sequence: UInt64, sessionBoundary: UInt64) {
        let call = object["call_id"] as? String ?? "tool-\(sequence)"
        approvalOnlyCalls.remove(call)
        let name = object["name"] as? String ?? "tool"
        let raw = object["summary"] as? String ?? name
        let args = object["arguments"] as? [String: Any] ?? raw.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let key = name == "shell" ? "command" : name == "web_search" || name == "search_text" ? "query" : name == "web_fetch" ? "url" : "path"
        let summary = args?[key] as? String ?? raw
        let rawArguments = name.hasPrefix("mcp__") ? AgentStreamApproval.inputDescription(object["arguments"]) : nil
        if let index = index(of: toolIndex[call]), var tool = messages[index].tool {
            tool.name = name; tool.summary = summary
            if let rawArguments { tool.rawArguments = rawArguments }
            messages[index].tool = tool
        } else {
            var tool = AgentStreamMessage.ToolCall(name: name, summary: summary,
                                               phase: sequence < sessionBoundary ? .interrupted : .requested,
                                               rawArguments: rawArguments)
            tool.phase = cancelledPhase(tool, at: sequence)
            insert(.init(id: sequence, role: .tool, text: "", callID: call, tool: tool))
            toolIndex[call] = sequence; toolSeqs[call] = sequence
        }
    }
    struct ReanchoredSubtasks {
        let previous: UInt64
        let anchor: UInt64
        let tasks: [Int]
    }
    func updateSubtasks(_ event: [String: Any], at sequence: UInt64,
                        sessionBoundary: UInt64?, turnBoundary: UInt64?) -> ReanchoredSubtasks? {
        guard var incoming = AgentSubtasks(event: event, sequence: sequence) else {
            if event["type"] as? String == "subagent_started", let task = event["task"] as? String {
                append(sequence, .notice, "子会话：\(task)")
            }
            return nil
        }
        if let boundary = sessionBoundary, boundary > sequence {
            incoming.settle(before: boundary, as: .interrupted)
        } else if let boundary = turnBoundary, boundary > sequence {
            incoming.settle(before: boundary, as: aborted(boundary) ? .interrupted : .unavailable)
        }
        if let index = messages.firstIndex(where: { $0.subtasks?.parentCall == incoming.parentCall }),
           var batch = messages[index].subtasks {
            batch.merge(incoming)
            let previous = messages[index].id
            let anchor = min(previous, sequence)
            if anchor == previous { messages[index].subtasks = batch; return nil }
            messages.remove(at: index)
            insert(.init(id: anchor, role: .notice, text: "", subtasks: batch))
            return .init(previous: previous, anchor: anchor, tasks: batch.tasks.map(\.id))
        }
        insert(.init(id: sequence, role: .notice, text: "", subtasks: incoming))
        return nil
    }

    private static func isPlainErrorEcho(_ reply: AgentStreamMessage, of error: AgentStreamMessage) -> Bool {
        reply.role == .assistant && reply.images.isEmpty && (reply.files ?? []).isEmpty
            && reply.plan == nil && reply.subtasks == nil && reply.text == error.text
    }

    static func group(
        _ messages: [AgentStreamMessage],
        sessionRecoverySequence: UInt64 = 0,
        turnRecoverySequence: UInt64 = 0,
        turnStartSequence: UInt64 = 0,
        configurationRecoverySequence: UInt64 = 0
    ) -> [AgentTranscriptRow] {
        // Some providers emit an empty assistant delta before tool calls. It is not a reply
        // and must not split a continuous activity group into many empty rows.
        // Keep canonical events for cache/replay, but present one plan per user turn.
        // The first plan owns the stable row ID and location; the newest snapshot owns its content.
        var normalized: [AgentStreamMessage] = []
        var planIndex: Int?
        var subtaskIndices: [String: Int] = [:]
        var planCalls: Set<String> = []
        var subtaskCalls: Set<String> = []
        var latestActivitySequence: UInt64 = 0
        var latestAgentActivitySequence: UInt64 = 0
        var latestAuthErrorSequence: UInt64 = 0
        for message in messages {
            if message.plan != nil, let call = message.callID { planCalls.insert(call) }
            if let call = message.subtasks?.parentCall { subtaskCalls.insert(call) }
            switch message.role {
            case .user:
                if message.id > latestActivitySequence { latestActivitySequence = message.id }
            case .assistant, .tool, .reasoning:
                if message.id > latestActivitySequence { latestActivitySequence = message.id }
                if message.id > latestAgentActivitySequence { latestAgentActivitySequence = message.id }
            case .error:
                if AgentRecoverableError.classify(reason: message.errorReason, message: message.text) == .authRequired,
                   message.id > latestAuthErrorSequence {
                    latestAuthErrorSequence = message.id
                }
            case .notice:
                break
            }
        }
        for var message in messages {
            if message.role == .user {
                planIndex = nil
                subtaskIndices = subtaskIndices.filter { !$0.key.hasPrefix("claude-terminal:") }
            }
            if message.role == .error,
               let recoverable = AgentRecoverableError.classify(reason: message.errorReason, message: message.text),
               recoverable.isSuperseded(
                   errorSequence: message.id,
                   sessionRecoverySequence: sessionRecoverySequence,
                   // Claude emits turn_completed immediately after StopFailure.
                   // Only a new start or actual agent output proves recovery.
                   turnRecoverySequence: recoverable == .quotaExhausted && AgentRecoverableError.isClaudeLimit(message.text)
                       ? turnStartSequence : turnRecoverySequence,
                   latestActivitySequence: latestActivitySequence,
                   configurationRecoverySequence: configurationRecoverySequence,
                   latestAgentActivitySequence: latestAgentActivitySequence
               ) || (recoverable == .authRequired && latestAuthErrorSequence > message.id) {
                // The hidden banner must not expose the identical Claude reply underneath.
                if recoverable == .quotaExhausted, let reply = normalized.last,
                   Self.isPlainErrorEcho(reply, of: message) {
                    normalized.removeLast()
                }
                continue
            }
            // Legacy bridges capture the whole terminal, including side diffs,
            // old replies and redraw fragments. Hide screen prose from the first
            // frame, even before this turn has a JSONL record or any tool call.
            // Keep raw messages for replay/cache; only transcript text is a reply.
            if message.role == .assistant, message.terminalPreview == true, message.claudeTerminalConfirmed == true, message.terminalActivity != true,
               message.images.isEmpty, (message.files ?? []).isEmpty {
                continue
            }
            if message.browserActivity != nil {
                normalized.append(message)
                continue
            }
            if message.role == .notice, message.notification == nil {
                message.notification = AgentTaskNotification(legacyNotice: message.text)
            }
            if message.role == .notice, message.plan == nil, message.text.hasPrefix("[") {
                message.plan = AgentTaskPlan(legacyNotice: message.text)
            }
            if message.role == .notice, message.subtasks == nil {
                message.subtasks = AgentSubtasks(legacyNotice: message.text, sequence: message.id)
            }
            if let batch = message.subtasks {
                if let index = subtaskIndices[batch.parentCall], var combined = normalized[index].subtasks {
                    combined.merge(batch)
                    normalized[index].subtasks = combined
                } else {
                    subtaskIndices[batch.parentCall] = normalized.count
                    normalized.append(message)
                }
                continue
            }
            if message.plan != nil {
                if let index = planIndex {
                    let anchor = normalized[index].id
                    normalized[index] = .init(id: anchor, role: .notice, text: message.text, callID: message.callID, plan: message.plan)
                } else {
                    planIndex = normalized.count
                    normalized.append(message)
                }
                continue
            }
            if message.tool?.phase == .done(success: true), let call = message.callID, planCalls.contains(call) { continue }
            if let tool = message.tool, let call = message.callID, subtaskCalls.contains(call),
               tool.phase != .done(success: false) && tool.phase != .denied { continue }
            if message.role == .assistant && !Self.hasVisibleText(message.text) && message.images.isEmpty && (message.files ?? []).isEmpty { continue }
            normalized.append(message)
        }
        let messages = normalized.filter { $0.plan?.steps.isEmpty != true }
        var out: [AgentTranscriptRow] = []
        var i = 0
        while i < messages.count {
            let m = messages[i]
            switch m.role {
            case .tool, .reasoning:
                var group: [AgentStreamMessage] = []
                while i < messages.count, messages[i].role == .tool || messages[i].role == .reasoning {
                    group.append(messages[i]); i += 1
                }
                if group.contains(where: { $0.role == .tool }) {
                    out.append(.tools(group))
                } else {
                    out.append(contentsOf: group.map { .reasoning($0) })
                }
            case .assistant:
                out.append(m.terminalActivity == true && m.subtasks != nil ? .subtasks(m) : .assistant(m)); i += 1
            case .user: out.append(.user(m)); i += 1
            case .notice:
                out.append(m.subtasks != nil ? .subtasks(m) : m.plan == nil ? .notice(m) : .plan(m)); i += 1
            case .error:
                var latest = m
                var latestIsAuth = AgentRecoverableError.classify(reason: latest.errorReason, message: latest.text) == .authRequired
                i += 1
                while i < messages.count, messages[i].role == .error {
                    let next = messages[i]
                    let nextIsAuth = AgentRecoverableError.classify(reason: next.errorReason, message: next.text) == .authRequired
                    guard (next.text == latest.text && next.errorReason == latest.errorReason)
                            || (latestIsAuth && nextIsAuth) else { break }
                    latest = next
                    latestIsAuth = nextIsAuth
                    i += 1
                }
                // Claude can send the same failure as assistant text and turn_failed.
                if case .assistant(let reply) = out.last, Self.isPlainErrorEcho(reply, of: latest) {
                    out.removeLast()
                }
                out.append(.error(latest))
            }
        }
        return out
    }

    func insert(_ message: AgentStreamMessage) {
        let message = message.teamMessage == nil ? Self.restoreTeamMessage(message) : message
        if messages.last.map({ $0.id <= message.id }) ?? true {
            if !hasVisibleRecoverableError,
               var rows = grouped,
               message.role == .assistant,
               message.terminalActivity != true,
               message.terminalPreview != true,
               message.plan == nil,
               message.subtasks == nil {
                if Self.isSimpleVisibleAssistant(message) {
                    if rows.last.map({ $0.id < message.id }) ?? true {
                        preservingGrouped = true
                        suppressChangeNotification = true
                        messages.append(message)
                        rows.append(.assistant(message))
                        grouped = rows
                        groupedPrefixVersion &+= 1
                        preservingGrouped = false
                        suppressChangeNotification = false
                        onChange?()
                        return
                    }
                } else {
                    preservingGrouped = true
                    suppressChangeNotification = true
                    messages.append(message)
                    preservingGrouped = false
                    suppressChangeNotification = false
                    onChange?()
                    return
                }
            }
            messages.append(message)
            return
        }
        var low = 0
        var high = messages.count
        while low < high {
            let mid = (low + high) / 2
            if messages[mid].id <= message.id { low = mid + 1 } else { high = mid }
        }
        messages.insert(message, at: low)
    }

    func index(of id: UInt64?) -> Int? {
        guard let id else { return nil }
        var low = 0
        var high = messages.count
        while low < high {
            let mid = (low + high) / 2
            if messages[mid].id < id { low = mid + 1 } else { high = mid }
        }
        return low < messages.count && messages[low].id == id ? low : nil
    }

    func settleSubtasks(_ seq: UInt64, as status: AgentSubtasks.Status) {
        for index in messages.indices {
            guard var batch = messages[index].subtasks else { continue }
            let previous = batch
            batch.settle(before: seq, as: status)
            if batch != previous { messages[index].subtasks = batch }
        }
    }

    func updateTool(
        _ object: [String: Any],
        fallbackID: UInt64, sessionBoundary: UInt64,
        origin: ToolRowOrigin = .tool,
        mutate: (inout AgentStreamMessage.ToolCall) -> Void
    ) {
        let callID = object["call_id"] as? String ?? "tool-\(fallbackID)"
        guard fallbackID > (toolSeqs[callID] ?? 0) else { return }
        toolSeqs[callID] = fallbackID
        if origin == .tool { approvalOnlyCalls.remove(callID) }
        if let index = index(of: toolIndex[callID]), var tool = messages[index].tool {
            if origin == .existing,
               ![.requested, .running, .waitingApproval, .approvedSession].contains(tool.phase) { return }
            mutate(&tool)
            tool.phase = Self.historicalToolPhase(cancelledPhase(tool, at: fallbackID), at: fallbackID, boundary: sessionBoundary)
            messages[index].tool = tool
            if let refs = object["images"] as? [[String: Any]] {
                messages[index].images = Self.imageRefs(refs)
            }
        } else {
            guard origin != .existing else { return }
            let name = object["name"] as? String ?? "tool"
            var tool = AgentStreamMessage.ToolCall(name: name, summary: name, phase: .requested)
            mutate(&tool)
            tool.phase = Self.historicalToolPhase(cancelledPhase(tool, at: fallbackID), at: fallbackID, boundary: sessionBoundary)
            insert(.init(id: fallbackID, role: .tool, text: "", callID: callID, tool: tool,
                         images: Self.imageRefs(object["images"] as? [[String: Any]] ?? [])))
            toolIndex[callID] = fallbackID
            if origin == .approval { approvalOnlyCalls.insert(callID) }
        }
    }

    @discardableResult
    func retireApprovalOnlyRow(callID: String, fallbackID: UInt64) -> Bool {
        guard approvalOnlyCalls.contains(callID), fallbackID > (toolSeqs[callID] ?? 0),
              let index = index(of: toolIndex[callID]),
              messages[index].tool?.phase == .waitingApproval else { return false }
        messages.remove(at: index)
        toolIndex.removeValue(forKey: callID)
        toolSeqs.removeValue(forKey: callID)
        approvalOnlyCalls.remove(callID)
        return true
    }

    private static func imageRefs(_ refs: [[String: Any]]) -> [AgentStreamMessage.AttachmentRef] {
        refs.compactMap { ref in
            guard let id = ref["id"] as? String else { return nil }
            return .init(id: id, name: ref["name"] as? String ?? id,
                         mime: ref["mime"] as? String ?? "", path: ref["path"] as? String)
        }
    }

    private static func historicalToolPhase(_ phase: AgentStreamMessage.ToolCall.Phase,
                                            at sequence: UInt64, boundary: UInt64) -> AgentStreamMessage.ToolCall.Phase {
        let active = [.requested, .running, .waitingApproval, .approvedSession].contains(phase)
        return sequence < boundary && active ? .interrupted : phase
    }
}
