import Foundation

/// JSON with lossless signed integer decoding for fencing tokens and event sequences.
public enum ControlPlaneValue: Codable, Equatable, Sendable {
    case null, bool(Bool), integer(Int64), number(Double), string(String)
    case array([ControlPlaneValue]), object([String: ControlPlaneValue])
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([Self].self) { self = .array(v) }
        else { self = .object(try c.decode([String: Self].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    var foundation: Any {
        switch self {
        case .null: NSNull()
        case .bool(let v): v
        case .integer(let v): v
        case .number(let v): v
        case .string(let v): v
        case .array(let v): v.map(\.foundation)
        case .object(let v): v.mapValues(\.foundation)
        }
    }
}

public enum ControlPlaneTaskStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case queued, running, needsAttention = "needs_attention", inReview = "in_review", done, cancelled, unknown
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
    public var label: String {
        switch self {
        case .queued: "Queued"
        case .running: "执行中"
        case .needsAttention: "Pending"
        case .inReview: "Awaiting Review"
        case .done: "Completed"
        case .cancelled: "Cancelled"
        case .unknown: "Unknown status"
        }
    }
}

public struct ControlPlaneTask: Codable, Equatable, Sendable {
    public var entityId: String
    public var taskId: String?
    public var workspace: String
    public var title: String
    public var prompt: String
    public var status: ControlPlaneTaskStatus
    public var priority: Int
    public var runnerNode: String?
    public var sessionId: String?
    public var fencingToken: Int64
    public var summary: String?
    public var evidenceRefs: [ControlPlaneValue]
    public var historySessions: [String]
    public var attentionReason: String?
    public var reviewNote: String?
    public var createdMs: Int64
    public var updatedMs: Int64
    public var constraints: [String: ControlPlaneValue]
    public var folder: String?
    public var creationRequestId: String?
    public var effectiveAgent: String?
    public var effectiveModel: String?
    public var effectiveCwd: String?
    public var isolationMode: String?
    public var waitingReason: String?
    public var dispatchError: String?
    public init(entityId: String = "", taskId: String? = nil, workspace: String = "", title: String = "", prompt: String = "", status: ControlPlaneTaskStatus = .unknown, priority: Int = 1, runnerNode: String? = nil, sessionId: String? = nil, fencingToken: Int64 = 0, summary: String? = nil, evidenceRefs: [ControlPlaneValue] = [], historySessions: [String] = [], attentionReason: String? = nil, reviewNote: String? = nil, createdMs: Int64 = 0, updatedMs: Int64 = 0, constraints: [String: ControlPlaneValue] = [:], folder: String? = nil, creationRequestId: String? = nil, effectiveAgent: String? = nil, effectiveModel: String? = nil, effectiveCwd: String? = nil, isolationMode: String? = nil, waitingReason: String? = nil, dispatchError: String? = nil) {
        self.entityId = entityId
        self.taskId = taskId
        self.workspace = workspace
        self.title = title
        self.prompt = prompt
        self.status = status
        self.priority = priority
        self.runnerNode = runnerNode
        self.sessionId = sessionId
        self.fencingToken = fencingToken
        self.summary = summary
        self.evidenceRefs = evidenceRefs
        self.historySessions = historySessions
        self.attentionReason = attentionReason
        self.reviewNote = reviewNote
        self.createdMs = createdMs
        self.updatedMs = updatedMs
        self.constraints = constraints
        self.folder = folder
        self.creationRequestId = creationRequestId
        self.effectiveAgent = effectiveAgent
        self.effectiveModel = effectiveModel
        self.effectiveCwd = effectiveCwd
        self.isolationMode = isolationMode
        self.waitingReason = waitingReason
        self.dispatchError = dispatchError
    }
    private enum CodingKeys: String, CodingKey {
        case entityId = "entity_id"
        case taskId = "task_id"
        case workspace
        case title
        case prompt
        case status
        case priority
        case runnerNode = "runner_node"
        case sessionId = "session_id"
        case fencingToken = "fencing_token"
        case summary
        case evidenceRefs = "evidence_refs"
        case historySessions = "history_sessions"
        case attentionReason = "attention_reason"
        case reviewNote = "review_note"
        case createdMs = "created_ms"
        case updatedMs = "updated_ms"
        case constraints
        case folder
        case creationRequestId = "creation_request_id"
        case effectiveAgent = "effective_agent"
        case effectiveModel = "effective_model"
        case effectiveCwd = "effective_cwd"
        case isolationMode = "isolation_mode"
        case waitingReason = "waiting_reason"
        case dispatchError = "dispatch_error"
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entityId = try c.decodeIfPresent(String.self, forKey: .entityId) ?? ""
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId)
        workspace = try c.decodeIfPresent(String.self, forKey: .workspace) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        status = try c.decodeIfPresent(ControlPlaneTaskStatus.self, forKey: .status) ?? .unknown
        priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 1
        runnerNode = try c.decodeIfPresent(String.self, forKey: .runnerNode)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        fencingToken = try c.decodeIfPresent(Int64.self, forKey: .fencingToken) ?? 0
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        evidenceRefs = try c.decodeIfPresent([ControlPlaneValue].self, forKey: .evidenceRefs) ?? []
        historySessions = try c.decodeIfPresent([String].self, forKey: .historySessions) ?? []
        attentionReason = try c.decodeIfPresent(String.self, forKey: .attentionReason)
        reviewNote = try c.decodeIfPresent(String.self, forKey: .reviewNote)
        createdMs = try c.decodeIfPresent(Int64.self, forKey: .createdMs) ?? 0
        updatedMs = try c.decodeIfPresent(Int64.self, forKey: .updatedMs) ?? 0
        constraints = try c.decodeIfPresent([String: ControlPlaneValue].self, forKey: .constraints) ?? [:]
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
        creationRequestId = try c.decodeIfPresent(String.self, forKey: .creationRequestId)
        effectiveAgent = try c.decodeIfPresent(String.self, forKey: .effectiveAgent)
        effectiveModel = try c.decodeIfPresent(String.self, forKey: .effectiveModel)
        effectiveCwd = try c.decodeIfPresent(String.self, forKey: .effectiveCwd)
        isolationMode = try c.decodeIfPresent(String.self, forKey: .isolationMode)
        waitingReason = try c.decodeIfPresent(String.self, forKey: .waitingReason)
        dispatchError = try c.decodeIfPresent(String.self, forKey: .dispatchError)
    }
}

public struct ControlPlaneDispatchStatus: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var acceptRemoteDispatch: Bool
    public var scopeId: String
    public var maxConcurrentTasks: Int
    public var dailyDispatchCap: Int
    public var dailyDispatched: Int
    public var defaultAgent: String
    public var defaultIsolation: String
    public var haRole: String?
    public var dormant: Bool
    public var activeTracked: Int
    public var trackedTasks: [ControlPlaneValue]
    public var deferred: [ControlPlaneValue]

    public init(
        enabled: Bool = false,
        acceptRemoteDispatch: Bool = false,
        scopeId: String = "global",
        maxConcurrentTasks: Int = 2,
        dailyDispatchCap: Int = 10,
        dailyDispatched: Int = 0,
        defaultAgent: String = "antigravity",
        defaultIsolation: String = "cow",
        haRole: String? = nil,
        dormant: Bool = true,
        activeTracked: Int = 0,
        trackedTasks: [ControlPlaneValue] = [],
        deferred: [ControlPlaneValue] = []
    ) {
        self.enabled = enabled
        self.acceptRemoteDispatch = acceptRemoteDispatch
        self.scopeId = scopeId
        self.maxConcurrentTasks = maxConcurrentTasks
        self.dailyDispatchCap = dailyDispatchCap
        self.dailyDispatched = dailyDispatched
        self.defaultAgent = defaultAgent
        self.defaultIsolation = defaultIsolation
        self.haRole = haRole
        self.dormant = dormant
        self.activeTracked = activeTracked
        self.trackedTasks = trackedTasks
        self.deferred = deferred
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case acceptRemoteDispatch = "accept_remote_dispatch"
        case scopeId = "scope_id"
        case maxConcurrentTasks = "max_concurrent_tasks"
        case dailyDispatchCap = "daily_dispatch_cap"
        case dailyDispatched = "daily_dispatched"
        case defaultAgent = "default_agent"
        case defaultIsolation = "default_isolation"
        case haRole = "ha_role"
        case dormant
        case activeTracked = "active_tracked"
        case trackedTasks = "tracked_tasks"
        case deferred
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        acceptRemoteDispatch = try c.decodeIfPresent(Bool.self, forKey: .acceptRemoteDispatch) ?? false
        scopeId = try c.decodeIfPresent(String.self, forKey: .scopeId) ?? "global"
        maxConcurrentTasks = try c.decodeIfPresent(Int.self, forKey: .maxConcurrentTasks) ?? 2
        dailyDispatchCap = try c.decodeIfPresent(Int.self, forKey: .dailyDispatchCap) ?? 10
        dailyDispatched = try c.decodeIfPresent(Int.self, forKey: .dailyDispatched) ?? 0
        defaultAgent = try c.decodeIfPresent(String.self, forKey: .defaultAgent) ?? "antigravity"
        defaultIsolation = try c.decodeIfPresent(String.self, forKey: .defaultIsolation) ?? "cow"
        haRole = try c.decodeIfPresent(String.self, forKey: .haRole)
        dormant = try c.decodeIfPresent(Bool.self, forKey: .dormant) ?? true
        activeTracked = try c.decodeIfPresent(Int.self, forKey: .activeTracked) ?? 0
        trackedTasks = try c.decodeIfPresent([ControlPlaneValue].self, forKey: .trackedTasks) ?? []
        deferred = try c.decodeIfPresent([ControlPlaneValue].self, forKey: .deferred) ?? []
    }
}

public struct ControlPlaneTaskSummary: Codable, Equatable, Sendable {
    public var queued: Int
    public var running: Int
    public var needsAttention: Int
    public var inReview: Int
    public var done: Int
    public var cancelled: Int
    public var openEscalations: Int
    public var activeLocks: Int
    public init(queued: Int = 0, running: Int = 0, needsAttention: Int = 0, inReview: Int = 0, done: Int = 0, cancelled: Int = 0, openEscalations: Int = 0, activeLocks: Int = 0) {
        self.queued = queued
        self.running = running
        self.needsAttention = needsAttention
        self.inReview = inReview
        self.done = done
        self.cancelled = cancelled
        self.openEscalations = openEscalations
        self.activeLocks = activeLocks
    }
    private enum CodingKeys: String, CodingKey {
        case queued
        case running
        case needsAttention = "needs_attention"
        case inReview = "in_review"
        case done
        case cancelled
        case openEscalations = "open_escalations"
        case activeLocks = "active_locks"
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queued = try c.decodeIfPresent(Int.self, forKey: .queued) ?? 0
        running = try c.decodeIfPresent(Int.self, forKey: .running) ?? 0
        needsAttention = try c.decodeIfPresent(Int.self, forKey: .needsAttention) ?? 0
        inReview = try c.decodeIfPresent(Int.self, forKey: .inReview) ?? 0
        done = try c.decodeIfPresent(Int.self, forKey: .done) ?? 0
        cancelled = try c.decodeIfPresent(Int.self, forKey: .cancelled) ?? 0
        openEscalations = try c.decodeIfPresent(Int.self, forKey: .openEscalations) ?? 0
        activeLocks = try c.decodeIfPresent(Int.self, forKey: .activeLocks) ?? 0
    }
}

public struct ControlPlaneApprovalOption: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var effect: String
    public init(id: String = "", label: String = "", effect: String = "") {
        self.id = id
        self.label = label
        self.effect = effect
    }
    private enum CodingKeys: String, CodingKey {
        case id
        case label
        case effect
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        effect = try c.decodeIfPresent(String.self, forKey: .effect) ?? ""
    }
}

public struct ControlPlaneApprovalDecision: Codable, Equatable, Sendable {
    public var optionId: String
    public var effect: String
    public var note: String?
    public var head: String?
    public var decidedBy: String
    public var decidedMs: Int64
    public var fencingToken: Int64
    public init(optionId: String = "", effect: String = "", note: String? = nil, head: String? = nil, decidedBy: String = "", decidedMs: Int64 = 0, fencingToken: Int64 = 0) {
        self.optionId = optionId
        self.effect = effect
        self.note = note
        self.head = head
        self.decidedBy = decidedBy
        self.decidedMs = decidedMs
        self.fencingToken = fencingToken
    }
    private enum CodingKeys: String, CodingKey {
        case optionId = "option_id"
        case effect
        case note
        case head
        case decidedBy = "decided_by"
        case decidedMs = "decided_ms"
        case fencingToken = "fencing_token"
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        optionId = try c.decodeIfPresent(String.self, forKey: .optionId) ?? ""
        effect = try c.decodeIfPresent(String.self, forKey: .effect) ?? ""
        note = try c.decodeIfPresent(String.self, forKey: .note)
        head = try c.decodeIfPresent(String.self, forKey: .head)
        decidedBy = try c.decodeIfPresent(String.self, forKey: .decidedBy) ?? ""
        decidedMs = try c.decodeIfPresent(Int64.self, forKey: .decidedMs) ?? 0
        fencingToken = try c.decodeIfPresent(Int64.self, forKey: .fencingToken) ?? 0
    }
}

public struct ControlPlaneApproval: Codable, Equatable, Sendable {
    public var entityId: String
    public var workspace: String?
    public var title: String
    public var summary: String?
    public var severity: String?
    public var status: String
    public var raisedBy: String?
    public var options: [ControlPlaneApprovalOption]
    public var decision: ControlPlaneApprovalDecision?
    public var evidenceRefs: [ControlPlaneValue]
    public var createdMs: Int64
    public var updatedMs: Int64
    public init(entityId: String = "", workspace: String? = nil, title: String = "", summary: String? = nil, severity: String? = nil, status: String = "unknown", raisedBy: String? = nil, options: [ControlPlaneApprovalOption] = [], decision: ControlPlaneApprovalDecision? = nil, evidenceRefs: [ControlPlaneValue] = [], createdMs: Int64 = 0, updatedMs: Int64 = 0) {
        self.entityId = entityId
        self.workspace = workspace
        self.title = title
        self.summary = summary
        self.severity = severity
        self.status = status
        self.raisedBy = raisedBy
        self.options = options
        self.decision = decision
        self.evidenceRefs = evidenceRefs
        self.createdMs = createdMs
        self.updatedMs = updatedMs
    }
    private enum CodingKeys: String, CodingKey {
        case entityId = "entity_id"
        case workspace
        case title
        case summary
        case severity
        case status
        case raisedBy = "raised_by"
        case options
        case decision
        case evidenceRefs = "evidence_refs"
        case createdMs = "created_ms"
        case updatedMs = "updated_ms"
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entityId = try c.decodeIfPresent(String.self, forKey: .entityId) ?? ""
        workspace = try c.decodeIfPresent(String.self, forKey: .workspace)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        severity = try c.decodeIfPresent(String.self, forKey: .severity)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        raisedBy = try c.decodeIfPresent(String.self, forKey: .raisedBy)
        options = try c.decodeIfPresent([ControlPlaneApprovalOption].self, forKey: .options) ?? []
        decision = try c.decodeIfPresent(ControlPlaneApprovalDecision.self, forKey: .decision)
        evidenceRefs = try c.decodeIfPresent([ControlPlaneValue].self, forKey: .evidenceRefs) ?? []
        createdMs = try c.decodeIfPresent(Int64.self, forKey: .createdMs) ?? 0
        updatedMs = try c.decodeIfPresent(Int64.self, forKey: .updatedMs) ?? 0
    }
}

public struct ControlPlaneResourceLock: Codable, Equatable, Sendable {
    public var entityId: String
    public var kind: String
    public var resourceId: String
    public var holderNode: String
    public var sessionId: String
    public var fencingToken: Int64
    public var reason: String?
    public var expiresMs: Int64
    public init(entityId: String = "", kind: String = "", resourceId: String = "", holderNode: String = "", sessionId: String = "", fencingToken: Int64 = 0, reason: String? = nil, expiresMs: Int64 = 0) {
        self.entityId = entityId
        self.kind = kind
        self.resourceId = resourceId
        self.holderNode = holderNode
        self.sessionId = sessionId
        self.fencingToken = fencingToken
        self.reason = reason
        self.expiresMs = expiresMs
    }
    private enum CodingKeys: String, CodingKey {
        case entityId = "entity_id"
        case kind
        case resourceId = "resource_id"
        case holderNode = "holder_node"
        case sessionId = "session_id"
        case fencingToken = "fencing_token"
        case reason
        case expiresMs = "expires_ms"
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entityId = try c.decodeIfPresent(String.self, forKey: .entityId) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        resourceId = try c.decodeIfPresent(String.self, forKey: .resourceId) ?? ""
        holderNode = try c.decodeIfPresent(String.self, forKey: .holderNode) ?? ""
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        fencingToken = try c.decodeIfPresent(Int64.self, forKey: .fencingToken) ?? 0
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        expiresMs = try c.decodeIfPresent(Int64.self, forKey: .expiresMs) ?? 0
    }
}

public enum ControlPlaneHaRole: Codable, Equatable, Sendable {
    case leader(fencingToken: Int64, expiresAt: Int64)
    case standby(leaderNode: String?, fencingToken: Int64, expiresAt: Int64)
    case localOnly
    private enum CodingKeys: String, CodingKey { case role, fencingToken = "fencing_token", expiresAt = "expires_at", leaderNode = "leader_node" }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .role) {
        case "leader": self = .leader(fencingToken: try c.decode(Int64.self, forKey: .fencingToken), expiresAt: try c.decode(Int64.self, forKey: .expiresAt))
        case "standby": self = .standby(leaderNode: try c.decodeIfPresent(String.self, forKey: .leaderNode), fencingToken: try c.decode(Int64.self, forKey: .fencingToken), expiresAt: try c.decode(Int64.self, forKey: .expiresAt))
        case "local_only": self = .localOnly
        default: throw ControlPlaneError.unavailable("HA 状态版本不兼容")
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .leader(let token, let expiry):
            try c.encode("leader", forKey: .role); try c.encode(token, forKey: .fencingToken); try c.encode(expiry, forKey: .expiresAt)
        case .standby(let node, let token, let expiry):
            try c.encode("standby", forKey: .role); try c.encodeIfPresent(node, forKey: .leaderNode)
            try c.encode(token, forKey: .fencingToken); try c.encode(expiry, forKey: .expiresAt)
        case .localOnly: try c.encode("local_only", forKey: .role)
        }
    }
}

public enum ControlPlaneError: LocalizedError, Equatable, Sendable {
    case unavailable(String), broker(String), invalid(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable(let s), .broker(let s), .invalid(let s): s
        }
    }
}

/// Thin typed projection. Authority, command deduplication and leases remain in Rust.
public struct ControlPlaneClient: Sendable {
    public typealias Request = @Sendable (BrokerRequest) async throws -> BrokerResponse
    private let request: Request
    public init(request: @escaping Request) { self.request = request }
    public init(broker: BrokerClient) { request = { try await broker.request($0, timeout: 20) } }

    private func value(_ request: BrokerRequest) async throws -> ControlPlaneValue {
        switch try await self.request(request) {
        case .controlPlaneReply(let value): return value
        case .error(let message):
            if message.contains("unknown variant") || message.contains("unknown query") || message.contains("capability_missing") {
                throw ControlPlaneError.unavailable("当前 Core 不支持任务与审批，请升级 Core 后重试。")
            }
            throw ControlPlaneError.broker(message)
        default: throw ControlPlaneError.unavailable("当前 Core 未返回任务与审批数据，请升级 Core 后重试。")
        }
    }
    private func query<T: Decodable>(_ op: String, _ args: [String: ControlPlaneValue] = [:]) async throws -> T {
        try await decode(value(.controlPlaneQuery(op: op, args: args)))
    }
    private func decode<T: Decodable>(_ value: ControlPlaneValue) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }
    private func command<T: Decodable>(_ requestId: String, _ op: String, _ args: [String: ControlPlaneValue]) async throws -> T {
        guard !requestId.isEmpty else { throw ControlPlaneError.invalid("缺少 request_id") }
        return try await decode(value(.controlPlaneCommand(requestId: requestId, op: op, args: args)))
    }
    private func filters(_ status: String?, _ workspace: String?) -> [String: ControlPlaneValue] {
        var a: [String: ControlPlaneValue] = [:]
        if let status { a["status"] = .string(status) }; if let workspace { a["workspace"] = .string(workspace) }
        return a
    }
    public func listTasks(status: ControlPlaneTaskStatus? = nil, workspace: String? = nil) async throws -> [ControlPlaneTask] { try await query("task.list", filters(status?.rawValue, workspace)) }
    public func getTask(id: String) async throws -> ControlPlaneTask { try await query("task.get", ["id": .string(id)]) }
    public func taskSummary(workspace: String? = nil) async throws -> ControlPlaneTaskSummary { try await query("task.summary", filters(nil, workspace)) }
    public func listApprovals(status: String? = nil, workspace: String? = nil) async throws -> [ControlPlaneApproval] { try await query("approval.list", filters(status, workspace)) }
    public func haStatus(scopeId: String = "global") async throws -> ControlPlaneHaRole { try await query("ha.status", ["scope_id": .string(scopeId)]) }
    public func listLocks(all: Bool = false) async throws -> [ControlPlaneResourceLock] { try await query("resource_lock.list", ["all": .bool(all)]) }
    public func dispatchStatus() async throws -> ControlPlaneDispatchStatus { try await query("dispatch.status") }
    public func dispatchTick(requestId: String) async throws -> ControlPlaneDispatchStatus { try await command(requestId, "dispatch.tick", [:]) }
    public func setAutoDispatchEnabled(_ enabled: Bool) async throws {
        let currentData: Data
        switch try await self.request(.engineSettingsGet) {
        case .engineSettings(let value, _):
            currentData = value
        case .error(let message):
            if message.contains("unknown variant") || message.contains("capability_missing") {
                throw ControlPlaneError.unavailable("当前 Core 不支持自动派单设置，请升级 Core 后重试。")
            }
            throw ControlPlaneError.broker(message)
        default:
            throw ControlPlaneError.unavailable("当前 Core 未返回设置数据，请升级 Core 后重试。")
        }
        let rootObj = (try? JSONSerialization.jsonObject(with: currentData) as? [String: Any]) ?? [:]
        var autoDispatch = (rootObj["auto_dispatch"] as? [String: Any]) ?? [:]
        autoDispatch["enabled"] = enabled
        let patchData = try JSONSerialization.data(withJSONObject: ["auto_dispatch": autoDispatch])
        switch try await self.request(.engineSettingsPatch(patchJSON: patchData)) {
        case .engineSettings:
            return
        case .error(let message):
            if message.contains("unknown variant") || message.contains("capability_missing") {
                throw ControlPlaneError.unavailable("当前 Core 不支持自动派单设置，请升级 Core 后重试。")
            }
            throw ControlPlaneError.broker(message)
        default:
            throw ControlPlaneError.unavailable("保存自动派单设置失败，请升级 Core 后重试。")
        }
    }
    public func createTask(requestId: String, title: String, prompt: String, workspace: String, priority: Int = 1, role: String? = nil, agent: String? = nil, tags: [String] = [], folder: String? = nil, model: String? = nil, machine: String? = nil, isolation: String? = nil, cwd: String? = nil, routerPolicy: String? = nil) async throws -> ControlPlaneTask {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !workspace.isEmpty, (0...3).contains(priority) else { throw ControlPlaneError.invalid("请填写标题、任务内容和工作区，优先级须为 0–3。") }
        var constraints: [String: ControlPlaneValue] = [:]
        if let role = role?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty { constraints["role"] = .string(role) }
        if let agent = agent?.trimmingCharacters(in: .whitespacesAndNewlines), !agent.isEmpty { constraints["agent"] = .string(agent) }
        if let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty { constraints["model"] = .string(model) }
        if let machine = machine?.trimmingCharacters(in: .whitespacesAndNewlines), !machine.isEmpty { constraints["machine"] = .string(machine) }
        if let isolation = isolation?.trimmingCharacters(in: .whitespacesAndNewlines), !isolation.isEmpty { constraints["isolation"] = .string(isolation) }
        if let cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty { constraints["cwd"] = .string(cwd) }
        if let routerPolicy = routerPolicy?.trimmingCharacters(in: .whitespacesAndNewlines), !routerPolicy.isEmpty { constraints["router_policy"] = .string(routerPolicy) }
        if !tags.isEmpty { constraints["tags"] = .array(tags.map { .string($0) }) }
        var args: [String: ControlPlaneValue] = ["title": .string(title), "prompt": .string(prompt), "workspace": .string(workspace), "priority": .integer(Int64(priority)), "constraints": .object(constraints)]
        if let folder = folder?.trimmingCharacters(in: .whitespacesAndNewlines), !folder.isEmpty { args["folder"] = .string(folder) }
        return try await command(requestId, "task.create", args)
    }
    public func approveTask(requestId: String, id: String, note: String? = nil) async throws -> ControlPlaneTask { try await command(requestId, "task.approve", ["id": .string(id), "note": note.map { .string($0) } ?? .null]) }
    public func rejectTask(requestId: String, id: String, note: String) async throws -> ControlPlaneTask {
        guard !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ControlPlaneError.invalid("打回任务需要填写备注。") }
        return try await command(requestId, "task.reject", ["id": .string(id), "note": .string(note)])
    }
    public func cancelTask(requestId: String, id: String) async throws -> ControlPlaneTask { try await command(requestId, "task.cancel", ["id": .string(id)]) }
    public func resolveApproval(requestId: String, id: String, optionId: String, note: String? = nil, head: String? = nil) async throws -> ControlPlaneApproval {
        try await command(requestId, "approval.resolve", ["id": .string(id), "option_id": .string(optionId), "note": note.map { .string($0) } ?? .null, "head": head.map { .string($0) } ?? .null])
    }
    public func haStepDown(requestId: String, scopeId: String = "global") async throws -> ControlPlaneValue { try await command(requestId, "ha.step_down", ["scope_id": .string(scopeId)]) }

    /// Explicit offline browsing only. Never falls back for a command or claims online HA authority.
    public static func localReadOnly(root: String) -> Self {
        Self { req in
            guard case .controlPlaneQuery(let op, let args) = req else { throw ControlPlaneError.unavailable("离线浏览为只读；需联网确认审批。") }
            var a = args.mapValues(\.foundation); a["root"] = root
            let method: String
            switch op {
            case "task.list": method = "cp_list"; a["collection"] = "task"
            case "approval.list": method = "cp_list"; a["collection"] = "escalation"
            case "task.get": method = "cp_get"; a["collection"] = "task"; a["entity_id"] = a.removeValue(forKey: "id")
            case "task.summary" where args.isEmpty: method = "cp_summary"
            default: throw ControlPlaneError.unavailable("离线时无法确认 HA 或资源租约状态。")
            }
            let value: ControlPlaneValue = try LayoutKernel.call(method, a)
            return .controlPlaneReply(value)
        }
    }
}
