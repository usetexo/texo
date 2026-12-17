import Foundation

/// Provider-neutral superset. Unknown capabilities survive cache round trips;
/// adapters opt into features without UI branches on the agent's product name.
public struct AgentPanelCapabilities: Codable, Sendable, Equatable {
    public enum Feature: String, Sendable {
        case images, files, reasoning, usage, steer
        case steerExpectedTurn = "steer_expected_turn"
        case modelSelect = "model_select", refreshModels = "refresh_models"
        case userInput = "user_input", permissionMode = "permission_mode"
        case sessionMode = "session_mode"
        case backgroundTasks = "background_tasks", approvalOnceOnly = "approval_once_only"
        case configureModel = "configure_model", reloadConfiguration = "reload_configuration"
        case diagnosticExport = "diagnostic_export", refreshUsage = "refresh_usage"
        case hostPower = "host_power"
    }
    public var values: Set<String>
    public var attachmentBytes: Int
    public var attachmentsTotalBytes: Int?
    public init(_ values: [String] = [], attachmentBytes: Int = 20 * 1024 * 1024, attachmentsTotalBytes: Int? = nil) {
        self.values = Set(values)
        self.attachmentBytes = attachmentBytes
        self.attachmentsTotalBytes = attachmentsTotalBytes
    }
    public func supports(_ feature: Feature, edition: BuildEdition = .current) -> Bool {
        if feature == .diagnosticExport && !edition.agentDiagnosticsEnabled { return false }
        return values.contains(feature.rawValue)
    }
    /// Timing is an adapter capability. Older runtimes remain usable while idle.
    public func timing(for control: AgentComposerControl) -> AgentSelectionTiming? {
        guard supports(control == .permission ? .permissionMode : .modelSelect) else { return nil }
        if values.contains(control.rawValue + "_live") { return .live }
        if values.contains(control.rawValue + "_next_turn") { return .nextTurn }
        return .idle
    }
    public func canSelect(_ control: AgentComposerControl, connected: Bool, ready: Bool, busy: Bool, configuring: Bool = false) -> Bool {
        guard connected, ready, !configuring, let timing = timing(for: control) else { return false }
        return !busy || timing != .idle
    }
    public init(session: [String: Any]) {
        self.init(session["capabilities"] as? [String] ?? [])
        if let limits = session["limits"] as? [String: Any] {
            attachmentBytes = max(1, limits["attachment_bytes"] as? Int ?? attachmentBytes)
            attachmentsTotalBytes = limits["attachments_total_bytes"] as? Int
        }
        // Only old runtimes need product-specific migration. New adapters must
        // declare their own subset; never silently enable unsupported features.
        if session["protocol_version"] == nil {
            switch session["agent"] as? String {
            case "texo-agent":
                values.formUnion(["usage", "diagnostic_export"])
                attachmentBytes = 6 * 1024 * 1024
                attachmentsTotalBytes = 12 * 1024 * 1024
            case "claude", "codex": values.insert("usage")
            default: break
            }
        }
    }
}

public enum AgentComposerControl: String, Sendable, CaseIterable {
    case model = "model_select", effort = "effort_select", permission = "permission_mode"
    public var label: String {
        switch self { case .model: "Model"; case .effort: "Reasoning Effort"; case .permission: L10n.tr("Permission mode") }
    }
}

public enum AgentSelectionTiming: Sendable {
    case live, nextTurn, idle
    public var hint: String {
        switch self {
        case .live: L10n.tr("Applies to future operations. Work in progress will finish.")
        case .nextTurn: L10n.tr("Applies next turn")
        case .idle: L10n.tr("Available after this turn")
        }
    }
}

/// The same reducer handles all adapters, live delivery, replay and cached state.
/// It never infers activity from provider identity or resurrects completed turns.
public struct AgentPanelActivity: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable {
        case waiting, reasoning, responding, retrying
        case toolArguments = "tool_arguments"
        case waitingNetwork = "waiting_network"
        case sleeping, tool, approval, compaction
    }
    /// Original ongoing/session event watermark; ordinary activity deltas do not change it.
    public private(set) var ongoingSequence: UInt64?
    public private(set) var ongoingState: String?
    public private(set) var ongoingObjective: String?
    public var hasOngoingActivity: Bool { ["running", "waiting", "suspended"].contains(ongoingState ?? "") }
    public var ongoingLabel: String? {
        switch ongoingState {
        case "running", "waiting": L10n.tr("The ongoing task is running. Ask for its status or stop it.")
        case "suspended": L10n.tr("The ongoing task is paused. Resume or stop it.")
        default: nil
        }
    }
    public private(set) var phase: Phase?
    public private(set) var startedAt: Date?
    public private(set) var attempt: Int?
    public private(set) var nextAttempt: Int?
    public private(set) var background: Bool?
    public var hasBackgroundActivity: Bool { background == true && phase == nil }
    private var sequence: UInt64 = 0
    private var turnSequence: UInt64 = 0
    public private(set) var hostSleeping: Bool?
    public private(set) var phaseMilliseconds: [String: Double]?
    public init() {}

    /// Replay cursors must advance even when the displayed activity is unchanged.
    /// Ignore only those cursors; synthesized equality includes all other fields,
    /// so future presentation fields cannot silently miss invalidation.
    public func hasSamePresentation(as other: Self) -> Bool {
        var lhs = self, rhs = other
        lhs.ongoingSequence = nil; rhs.ongoingSequence = nil
        lhs.sequence = 0; rhs.sequence = 0
        lhs.turnSequence = 0; rhs.turnSequence = 0
        if lhs.background == false { lhs.background = nil }
        if rhs.background == false { rhs.background = nil }
        return lhs == rhs
    }

    public var label: String {
        if hasBackgroundActivity { return L10n.tr("Background task running…") }
        return switch phase {
        case .waiting: L10n.tr("Waiting for the model…") + ((attempt ?? 1) > 1 ? L10n.tr(" (attempt %lld)", attempt!) : "")
        case .reasoning: L10n.tr("Thinking…")
        case .responding: L10n.tr("Responding…")
        case .toolArguments: L10n.tr("Preparing tool call…")
        case .retrying: L10n.tr("Retrying (attempt %lld)…", nextAttempt ?? 2)
        case .waitingNetwork: L10n.tr("Waiting for the network. Will retry when connected…")
        case .sleeping: L10n.tr("Execution machine asleep. Will resume on wake…")
        case .tool: L10n.tr("Running tool…")
        case .approval: L10n.tr("Reviewing action…")
        case .compaction: L10n.tr("Compacting context…")
        case nil: L10n.tr("Thinking…")
        }
    }
    /// A live row can be mounted by broker authority before a phase arrives,
    /// or remain mounted for background work after the foreground turn ends.
    public var liveLabel: String {
        phase == nil && !hasBackgroundActivity ? L10n.tr("In progress…") : label
    }
    public var timingLabel: String? {
        guard let phases = phaseMilliseconds else { return nil }
        let labels = [("model", L10n.tr("Model")), ("tool", L10n.tr("Tool")), ("approval", L10n.tr("Approval")), ("network", L10n.tr("Network wait")), ("compaction", L10n.tr("Compaction")), ("sleep", L10n.tr("Sleep"))]
        return labels.compactMap { key, label in
            guard let value = phases[key], value >= 100 else { return nil }
            return label + " " + String(format: L10n.tr("%.1f sec"), value / 1000)
        }.joined(separator: " · ")
    }
    private struct RawActivityState: Decodable {
        let ongoingSequence: UInt64?
        let ongoingState: String?
        let ongoingObjective: String?
        let phase: String?
        let startedAtMs: Double?
        let attempt: Int?
        let nextAttempt: Int?
        let background: Bool?
        let sequence: UInt64?
        let turnSequence: UInt64?
        let hostSleeping: Bool?
        let phaseMilliseconds: [String: Double]?
    }

    /// Rust owns activity transitions. These transcript event variants only supply
    /// metadata to that reducer. Keep message bodies and tool arguments on the
    /// transcript side of the FFI boundary, including during snapshot replay.
    static func activityInput(_ event: [String: Any]) -> [String: Any] {
        switch event["type"] as? String {
        case "assistant_delta", "assistant_message", "reasoning_delta", "reasoning_message",
             "user_message", "tool_started", "tool_requested", "tool_completed":
            var input: [String: Any] = [:]
            for key in ["type", "seq", "attempt", "next_attempt", "streaming"] {
                input[key] = event[key]
            }
            if let text = event["text"] as? String, !text.isEmpty {
                input["text"] = "1"
            }
            return input
        default:
            return event
        }
    }

    public mutating func apply(_ event: [String: Any]) {
        var state: [String: Any] = [
            "sequence": sequence,
            "turnSequence": turnSequence,
        ]
        if let ongoingSequence { state["ongoingSequence"] = ongoingSequence }
        if let ongoingState { state["ongoingState"] = ongoingState }
        if let ongoingObjective { state["ongoingObjective"] = ongoingObjective }
        if let phase { state["phase"] = phase.rawValue }
        if let startedAt { state["startedAtMs"] = startedAt.timeIntervalSince1970 * 1000 }
        if let attempt { state["attempt"] = attempt }
        if let nextAttempt { state["nextAttempt"] = nextAttempt }
        if let background { state["background"] = background }
        if let hostSleeping { state["hostSleeping"] = hostSleeping }
        if let phaseMilliseconds { state["phaseMilliseconds"] = phaseMilliseconds }
        let next: RawActivityState = LayoutKernel.reduce("agent_panel_activity_apply", [
            "state": state,
            "event": Self.activityInput(event),
        ])
        ongoingSequence = next.ongoingSequence
        ongoingState = next.ongoingState
        ongoingObjective = next.ongoingObjective
        phase = next.phase.flatMap(Phase.init(rawValue:))
        startedAt = next.startedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        attempt = next.attempt
        nextAttempt = next.nextAttempt
        background = next.background
        sequence = next.sequence ?? 0
        turnSequence = next.turnSequence ?? 0
        hostSleeping = next.hostSleeping
        phaseMilliseconds = next.phaseMilliseconds
    }
}

/// Slash command or skill advertised at runtime (`available_commands`).
public struct AgentSlashCommand: Codable, Equatable, Sendable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let argumentHint: String?

    public init(name: String, description: String = "", argumentHint: String? = nil) {
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
    }

    public init?(_ object: [String: Any]) {
        guard let rawName = object["name"] as? String else { return nil }
        let clean = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop { $0 == "/" }
        let name = String(clean)
        guard !name.isEmpty else { return nil }
        self.name = name
        self.description = (object["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hint = (object["argument_hint"] as? String ?? object["argumentHint"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.argumentHint = hint.isEmpty ? nil : hint
    }

    public static func parse(_ raw: Any?) -> [AgentSlashCommand] {
        guard let entries = raw as? [[String: Any]] else { return [] }
        var seen: Set<String> = []
        return entries.compactMap(AgentSlashCommand.init).filter { seen.insert($0.name).inserted }
    }
}
