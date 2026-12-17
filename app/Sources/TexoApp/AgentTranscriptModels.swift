import TexoCore
import Foundation

/// A one-line label must not ask the text engine to shape a complete tool
/// payload. Keep the original summary/output separately for expanded details.
enum TranscriptTextPreview {
    static func line(_ source: String) -> String {
        let end = source.utf8.firstIndex { $0 == 10 || $0 == 13 }
            .flatMap { String.Index($0, within: source) } ?? source.endIndex
        let line = source[..<end]
        let head = line.prefix(241)
        guard head.count > 240 else { return String(head) }
        return String(head.prefix(160)) + "…" + String(line.suffix(79))
    }
}

struct AgentStreamMessage: Identifiable, Equatable, Codable, Sendable {
    enum Role: Codable, Sendable { case user, assistant, notice, error, tool, reasoning }
    let id: UInt64
    let role: Role
    var text: String
    var callID: String? = nil
    var tool: ToolCall? = nil
    var images: [AttachmentRef] = []
    var files: [AttachmentRef]? = nil
    var plan: AgentTaskPlan? = nil
    var subtasks: AgentSubtasks? = nil
    var notification: AgentTaskNotification? = nil
    /// Derived only from agent_message events or legacy team notices; text stays intact.
    var teamMessage: AgentTeamMessage? = nil
    /// Only local echoes have a delivery status; runtime history stays authoritative.
    var deliveryStatus: DeliveryStatus? = nil
    /// Preserve explicitly submitted continuation examples when restoring caches.
    /// Older caches lack provenance and use the strict envelope compatibility rule.
    var literalUserText: Bool? = nil
    /// Raw text stays in the journal/cache; confirmed activity projects as a subtask.
    var terminalActivity: Bool? = nil
    /// true: synthetic preview; false: confirmed Claude transcript; nil: unknown.
    var terminalPreview: Bool? = nil
    var claudeTerminalConfirmed: Bool? = nil
    var terminalSourceSequence: UInt64? = nil
    /// Legacy cache field; screen text no longer supplies a final answer.
    var terminalFallback: Bool? = nil
    var terminalPreviewOf: UInt64? = nil
    /// Stable identity assigned before the first transmission; absent in old logs.
    var requestID: String? = nil
    /// Structured reason from runtime error events (e.g. `runtime_exited`, `turn_interrupted`).
    var errorReason: String? = nil
    var browserActivity: String? = nil
    var phase: String? = nil

    enum DeliveryStatus: String, Equatable, Codable, Sendable {
        case sending, unconfirmed

        var label: String {
            switch self {
            case .sending: L10n.tr("Sending…")
            case .unconfirmed: L10n.tr("Delivery unconfirmed")
            }
        }
    }

    struct AttachmentRef: Equatable, Codable, Sendable {
        let id: String
        let name: String
        let mime: String
        var path: String? = nil

        var markdownImage: AgentMarkdownImage? {
            guard let path, path.hasPrefix("/") else { return nil }
            return AgentMarkdownImage(destination: URL(fileURLWithPath: path), name: name)
        }
    }

    struct ToolCall: Equatable, Codable, Sendable {
        enum Phase: Equatable, Codable, Sendable {
            case requested, running, waitingApproval, denied, approvedSession, reused, interrupted
            case done(success: Bool)
        }

        var name: String
        var summary: String
        var phase: Phase
        var output: String = ""
        var reviewing: Bool? = nil
        var rawArguments: String? = nil
    }
}

struct PanelThinkingOptions: Equatable, Codable, Sendable {
    let on: String
    let off: String
}

struct PanelModelOption: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let name: String
    let description: String
    let efforts: [String]
    let defaultEffort: String?
    let images: Bool
    let isDefault: Bool
    var thinkingOptions: PanelThinkingOptions? = nil
}

struct PanelModelGroup: Identifiable, Equatable {
    let id: String
    let name: String
    let models: [PanelModelOption]

    func shortName(of option: PanelModelOption) -> String {
        let prefix = name + "/"
        return option.name.hasPrefix(prefix) ? String(option.name.dropFirst(prefix.count)) : option.name
    }

    static func groups(_ models: [PanelModelOption]) -> [PanelModelGroup]? {
        var order: [String] = []
        var members: [String: [PanelModelOption]] = [:]
        for option in models {
            guard let slash = option.id.firstIndex(of: "/"), slash != option.id.startIndex else { return nil }
            let key = String(option.id[..<slash])
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(option)
        }
        guard order.count > 1 else { return nil }
        return order.map { key in
            let group = members[key] ?? []
            let first = group.first?.name ?? ""
            let name = first.firstIndex(of: "/").map { String(first[..<$0]) } ?? key
            return PanelModelGroup(id: key, name: name, models: group)
        }
    }
}

struct AgentStreamApproval: Equatable, Codable, Sendable {
    let id: String
    let callID: String
    let name: String
    let summary: String
    var rawInput: String? = nil

    static func inputDescription(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        guard let value, !(value is NSNull),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
    var allowedDecisions: [String]? = nil
    var workspacePath: String? = nil
    var requiresTerminal: Bool? = nil
    var trustScope: String? = nil
}

struct AgentStreamUserInput: Equatable, Codable, Sendable {
    struct Option: Equatable, Identifiable, Codable, Sendable {
        var id: String { label }
        let label: String
        let description: String
    }

    struct Question: Equatable, Identifiable, Codable, Sendable {
        let id: String
        let header: String
        let question: String
        let options: [Option]
        let multiSelect: Bool
        let allowOther: Bool
        let required: Bool

        private enum CodingKeys: String, CodingKey {
            case id, header, question, options, multiSelect, allowOther, required
        }

        init(id: String, header: String, question: String, options: [Option], multiSelect: Bool,
             allowOther: Bool = true, required: Bool = true) {
            self.id = id
            self.header = header
            self.question = question
            self.options = options
            self.multiSelect = multiSelect
            self.allowOther = allowOther
            self.required = required
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            header = try values.decode(String.self, forKey: .header)
            question = try values.decode(String.self, forKey: .question)
            options = try values.decode([Option].self, forKey: .options)
            multiSelect = try values.decode(Bool.self, forKey: .multiSelect)
            allowOther = try values.decodeIfPresent(Bool.self, forKey: .allowOther) ?? true
            required = try values.decodeIfPresent(Bool.self, forKey: .required) ?? true
        }
    }

    let id: String
    let callID: String
    let questions: [Question]
    let terminalInteraction: AgentTerminalInteraction?
    let delivery: String?
    // Old tmux bridges classify some native dialogs as unknown/async. A fully
    // recognized setup or questionnaire still needs acknowledged navigation.
    var terminalRequiresResponse: Bool {
        guard let menu = terminalMenu else { return false }
        return menu.blockingSetup || menu.questionnaire != nil || menu.questionnaireReview
    }
    var isAsync: Bool { delivery == "async" && !terminalRequiresResponse }
    var terminalIsRunning: Bool { terminalCard?.kind == "terminal" && ClaudeTerminalActivity.initializing(terminalCard?.screen ?? "") }
    let terminalMenu: TerminalMenu?
    let terminalCard: AgentTerminalInteraction?
    let terminalQuestionnaire: AgentTerminalQuestionnaire?
    var questionnaireQuestions: [Question] { terminalQuestionnaire?.questions ?? questions }
    var presentationID: String { terminalQuestionnaire?.identity ?? id }

    private enum CodingKeys: String, CodingKey { case id, callID, questions, terminalInteraction, delivery }

    init(id: String, callID: String, questions: [Question], terminalInteraction: AgentTerminalInteraction? = nil, delivery: String? = nil) {
        self.id = id
        self.callID = callID
        self.questions = questions
        self.terminalInteraction = terminalInteraction
        self.delivery = delivery
        let (menu, card) = Self.terminalProjection(id: id, questions: questions, interaction: terminalInteraction)
        terminalMenu = menu
        terminalQuestionnaire = menu.flatMap { AgentTerminalQuestionnaire(menu: $0, questions: questions, canPaste: terminalInteraction?.controls?.contains("paste") == true) }
        terminalCard = terminalQuestionnaire == nil ? card : nil
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(String.self, forKey: .id),
                  callID: try values.decode(String.self, forKey: .callID),
                  questions: try values.decode([Question].self, forKey: .questions),
                  terminalInteraction: try values.decodeIfPresent(AgentTerminalInteraction.self, forKey: .terminalInteraction),
                  delivery: try values.decodeIfPresent(String.self, forKey: .delivery))
    }
}

struct PanelPermissionMode: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let name: String
    let description: String

    // Translate only known Texo Agent wire text. Keep the original snapshot for replay.
    var localizedForTexo: Self {
        let title = switch (id, name) {
        case ("read-only", "只读"): "Read-only"
        case ("plan", "计划"): "Plan"
        case ("default", "默认"): "Default"
        case ("accept-edits", "允许编辑"): "Accept Edits"
        case ("auto", "自动"): "Auto"
        case ("full-access", "完全访问"): "Full Access"
        default: name
        }
        let detail = switch description {
        case "仅分析、读取与搜索": "Only analyze, read, and search."
        case "分析并制定计划，不修改文件或执行命令": "Analyze and plan without editing files or running commands."
        case "修改文件、执行命令、外部工具前审批": "Ask before editing files, running commands, or using external tools."
        case "自动编辑工作区；命令和外部工具仍需审批": "Edit workspace files automatically. Commands and external tools still require approval."
        case "权限规则与模型分类器自动审核；不确定时请你确认": "Use rules and a model to review actions automatically. Ask for confirmation when unsure."
        case "不经审批直接执行命令与工具；仅在一次性沙箱中使用": "Run commands and tools without approval. Use only in a disposable sandbox."
        default: description
        }
        return Self(id: id, name: L10n.tr(title), description: L10n.tr(detail))
    }
}

///
///
struct TranscriptRowSnapshot: Equatable, Identifiable {
    let id: UInt64
    let kind: Kind

    enum Kind: Equatable {
        case user(Message)
        case assistant(Message)
        case notice(String)
        case notification(Notification)
        case teamMessage(AgentTeamMessage)
        case browserActivity(String)
        case plan(Plan)
        case subtasks(Subtasks)
        case error(String)
        case reasoning(Reasoning)
        case tools(ToolGroup)
    }

    struct Message: Equatable {
        let text: String
        let images: [ImageSlot]
        var files: [FileSlot] = []
        var deliveryStatus: AgentStreamMessage.DeliveryStatus? = nil
    }

    struct FileSlot: Equatable {
        let id: String
        let name: String
        let mime: String
        let url: URL?
        let unavailableReason: String?
        ///
        var remote: RemoteAttachment? = nil
    }

    ///
    struct RemoteAttachment: Equatable {
        let remote: String
        let session: String
        let stored: String
    }

    ///
    struct ImageSlot: Equatable {
        let id: String
        let name: String
        let ready: Bool
    }

    struct Reasoning: Equatable {
        let text: String
        let expanded: Bool
    }

    struct Plan: Equatable {
        let value: AgentTaskPlan
        let expanded: Bool
    }

    struct Notification: Equatable {
        let title: String
        let summary: String
        let symbol: String
        let isFailure: Bool
        let accessibilityLabel: String

        init(value: AgentTaskNotification) {
            title = value.title
            summary = value.summary
            symbol = value.symbol
            isFailure = value.isFailure
            accessibilityLabel = title + "，" + summary
        }
    }

    struct Subtasks: Equatable {
        let value: AgentSubtasks
        let expanded: Bool
        let expandedTasks: Set<Int>
        let expandedInstructions: Set<Int>
    }

    struct ToolGroup: Equatable {
        let key: UInt64
        let expanded: Bool
        let headline: String
        var hasCommand = false
        let failed: Int
        let active: Bool
        var attention = CollapsedAttention()
        var waitingApproval = false
        let current: String?
        let entries: [Entry]
    }

    enum Entry: Equatable, Identifiable {
        case call(ToolCall)
        case thought(Thought)

        var id: UInt64 {
            switch self {
            case .call(let c): c.id
            case .thought(let t): t.id
            }
        }
    }

    struct Thought: Equatable {
        let id: UInt64
        let text: String
        let expanded: Bool
    }

    struct ToolCall: Equatable, Codable, Sendable {
        let id: UInt64
        let name: String
        let summary: String
        let summaryPreview: String
        let phase: AgentStreamMessage.ToolCall.Phase
        let output: String
        let expanded: Bool
        var images: [AgentStreamMessage.AttachmentRef]? = nil

        var rawArguments: String? = nil

        var hasDetail: Bool { rawArguments != nil || !summary.isEmpty || !output.isEmpty }
        var detail: String {
            Self.detail(name: name, summary: summary, rawArguments: rawArguments, output: output)
        }

        static func detail(name: String, summary: String, rawArguments: String?, output: String) -> String {
            let parts = rawArguments.map { [name, $0, output] } ?? [summary, output]
            return parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
    }
}

///
enum AgentTranscriptRow: Identifiable, Equatable {
    case user(AgentStreamMessage)
    case assistant(AgentStreamMessage)
    case tools([AgentStreamMessage])
    case notice(AgentStreamMessage)
    case plan(AgentStreamMessage)
    case subtasks(AgentStreamMessage)
    case error(AgentStreamMessage)
    case reasoning(AgentStreamMessage)

    var id: UInt64 {
        switch self {
        case .user(let m), .assistant(let m), .notice(let m), .plan(let m), .subtasks(let m), .error(let m), .reasoning(let m): m.id
        case .tools(let g): g.first?.id ?? 0
        }
    }
}


struct TranscriptUnseen: Equatable {
    var count = 0
    var growing = false
    var any: Bool { count > 0 || growing }
}

@MainActor
protocol TranscriptScrollSubject: AnyObject {
    var scrollSession: TranscriptScrollSession { get }
    var scrollOffset: CGFloat? { get set }
    var viewportAnchor: TranscriptViewportAnchor? { get set }
    var awayFromBottom: Bool { get set }
    var jumpTicket: Int { get set }
    func markSeen()
    func setScrollInteraction(active: Bool)
}

extension TranscriptScrollSubject {
    func setScrollInteraction(active: Bool) {}

    func park(at y: CGFloat?) {
        scrollOffset = y
        if y == nil { viewportAnchor = nil }
        let away = y != nil
        guard awayFromBottom != away else { return }
        awayFromBottom = away
    }

    /// Request latest content; the controller realizes it in the next layout pass.
    func jumpToBottom() {
        scrollSession.send(.jumpRequested)
        park(at: nil)
        markSeen()
        jumpTicket &+= 1
    }


}
