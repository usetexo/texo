import Foundation

///
///


public enum SessionKind: Equatable, Sendable {
    case terminal(command: [String], cwd: String, env: [[String]], login: Bool)
    /// `onHost` binds rendering to the record's machine only when explicitly selected.
    case web(url: String, profile: String?, onHost: Bool = false)
    case file(path: String)
    ///
    ///
    case page(page: String)
    ///
    case agentStream(command: [String], cwd: String, env: [[String]], login: Bool)

    public var tag: String {
        switch self {
        case .terminal: "terminal"
        case .web: "web"
        case .file: "file"
        case .page: "page"
        case .agentStream: "agent_stream"
        }
    }
}


public enum Liveness: Equatable, Sendable {
    case hosted(socket: String, pid: UInt32)
    case external(handle: String)
    case restorable
}


///
public struct TerminalProgress: Equatable, Sendable {
    public enum Phase: String, Sendable {
        case normal
        case error
        case indeterminate
        case paused
    }

    public let phase: Phase
    public let percent: Int?

    public init(phase: Phase, percent: Int?) {
        self.phase = phase
        self.percent = phase == .indeterminate ? nil : percent.map { min(max($0, 0), 100) }
    }

    public var fraction: Double? {
        percent.map { Double($0) / 100 }
    }

    public var tone: DesignTokens.State {
        switch phase {
        case .normal, .indeterminate: .running
        case .error: .blocked
        case .paused: .paused
        }
    }

    public var summary: String {
        let number = percent.map { "\($0)%" }
        return switch phase {
        case .normal: L10n.tr("Progress %@", number ?? "0%")
        case .indeterminate: L10n.tr("In progress (percentage unavailable)")
        case .error: number.map { L10n.tr("Error at %@", $0) } ?? L10n.tr("Error")
        case .paused: number.map { L10n.tr("Paused at %@", $0) } ?? "Paused"
        }
    }
}

extension TerminalProgress: Decodable {
    private enum Keys: String, CodingKey { case state, percent }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let raw = try c.decode(String.self, forKey: .state)
        guard let phase = Phase(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(forKey: .state, in: c, debugDescription: "不认识的进度档位: \(raw)")
        }
        self.init(phase: phase, percent: try c.decodeIfPresent(Int.self, forKey: .percent))
    }
}

public enum SessionState: Equatable, Sendable {
    case idle
    case busy(what: String?)
    case waiting(why: String?)
    ///
    ///
    case scheduled(nextAt: Date?, interval: TimeInterval?)
    case exited(code: Int32)

    public var isBusy: Bool {
        if case .busy = self { return true }
        return false
    }

    public var wantsAttention: Bool {
        switch self {
        case .waiting: true
        case let .exited(code): code != 0
        default: false
        }
    }

    public static let reviewPendingReason = "查看结果"
    public static let stoppedReason = "已停止"

    public static func displayReason(_ reason: String) -> String {
        switch reason {
        case reviewPendingReason: L10n.tr("Review result")
        case stoppedReason: L10n.tr("Stopped")
        case "加载中": L10n.tr("Loading…")
        case "在问你": L10n.tr("Waiting for your answer")
        case "批权限", "批准权限", "等待审批": L10n.tr("Awaiting Approval")
        default: reason
        }
    }
}


public enum AgentTool: Equatable, Sendable {
    case claude
    case codex
    case opencode
    case antigravity
    case kimi
    case grok
    case minimax
    case deepseekTui
    ///
    case unknown(String)

    public init(parsing raw: String) {
        switch raw {
        case "claude": self = .claude
        case "codex": self = .codex
        case "opencode": self = .opencode
        case "antigravity": self = .antigravity
        case "kimi": self = .kimi
        case "grok": self = .grok
        case "minimax": self = .minimax
        case "deepseek-tui": self = .deepseekTui
        default: self = .unknown(raw)
        }
    }

    public var rawName: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .opencode: "opencode"
        case .antigravity: "antigravity"
        case .kimi: "kimi"
        case .grok: "grok"
        case .minimax: "minimax"
        case .deepseekTui: "deepseek-tui"
        case let .unknown(raw): raw
        }
    }

    public var label: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .antigravity: "Antigravity"
        case .kimi: "Kimi Code"
        case .grok: "Grok Build"
        case .minimax: "MiniMax Code"
        case .deepseekTui: "DeepSeek TUI"
        case let .unknown(raw): raw
        }
    }

    public var resumable: Bool {
        if case .unknown = self { return false }
        return true
    }
}

///
public struct AgentHandle: Equatable, Sendable {
    public let tool: AgentTool
    public let id: String
    public let cwd: String
}


///
public struct RemoteOrigin: Equatable, Sendable {
    public let name: String
    public let socket: String

    public init(name: String, socket: String) {
        self.name = name
        self.socket = socket
    }
}

public enum AttachTarget: Equatable, Sendable {
    case direct(socket: String)
    case viaBroker(socket: String, session: String)
}

// MARK: - session / folder

/// The shell's submitted source text, recorded before execution. This is not argv.
public struct ShellCommand: Codable, Equatable, Sendable {
    public var command: String
    public var cwd: String
    public var startedAt: UInt64

    public init(command: String, cwd: String, startedAt: UInt64) {
        self.command = command
        self.cwd = cwd
        self.startedAt = startedAt
    }

    private enum CodingKeys: String, CodingKey {
        case command, cwd
        case startedAt = "started_at"
    }

    /// Reject terminal controls instead of silently changing the original command.
    public var pasteRequestBytes: Data? {
        guard !command.isEmpty, command.utf8.count <= 8_192,
              command.unicodeScalars.allSatisfy({ scalar in
                  scalar == "\n" || scalar == "\t" || scalar.properties.generalCategory != .control
              }) else { return nil }
        return Data(command.utf8)
    }

    var brokerObject: [String: Any] {
        ["command": command, "cwd": cwd, "started_at": startedAt]
    }
}

public struct ProgramRecord: Decodable, Equatable, Sendable {
    public let id: String
    public let state: String
    public let app, inheritedApp, title, msg, kind: String?
    public let progress: Int?

    private enum CodingKeys: String, CodingKey {
        case id, state, app, title, msg, kind, progress
        case inheritedApp = "inherited_app"
    }

    var brokerObject: [String: Any] {
        var value: [String: Any] = ["id": id, "state": state]
        value["app"] = app
        value["inherited_app"] = inheritedApp
        value["title"] = title
        value["msg"] = msg
        value["kind"] = kind
        value["progress"] = progress
        return value
    }

    public var detail: String {
        let phase = ["idle": "Idle", "working": "In Progress", "blocked": L10n.tr("Waiting for input"), "done": "Completed", "error": L10n.tr("Failed")][state] ?? state
        let reason = kind.map { ["permission": L10n.tr("Awaiting Approval"), "question": "Waiting for Answer", "auth": L10n.tr("Waiting for sign-in")][$0] ?? $0 }
        return [title, id.isEmpty ? nil : id, app ?? inheritedApp, reason ?? phase, progress.map { "\($0)%" }, msg]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    public var terminalProgress: TerminalProgress? {
        if state == "working" { return TerminalProgress(phase: progress == nil ? .indeterminate : .normal, percent: progress) }
        if state == "blocked", let progress { return TerminalProgress(phase: .paused, percent: progress) }
        return nil
    }
}

public struct Session: Equatable, Sendable, Identifiable {
    ///
    ///
    public var id: String
    public let kind: SessionKind
    public var archived: Bool = false
    public var title: String
    public var renamed: Bool
    ///
    public let contentTitle: String?
    ///
    public let task: String?
    ///
    public let foreground: String?
    public var shellCommands: [ShellCommand] = []
    public var programRecords: [ProgramRecord] = []
    public var terminalReports = false
    public let state: SessionState
    public let liveness: Liveness
    public let createdAt: UInt64
    public var parent: String?
    ///
    public var origin: RemoteOrigin? = nil
    public let agent: AgentHandle?
    ///
    public var creation:SessionCreationIntent? = nil
    public var hostBuild: String? = nil
    ///
    ///
    public var touched: [String] = []
    public var handoff: String? = nil
    ///
    public var progress: TerminalProgress? = nil

    ///
    ///
    public var displayName: String {
        if renamed { return title }
        return task ?? contentTitle ?? foreground ?? title
    }

    public static let maxTitleLength = 200

    public static func sanitizeTitle(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { $0.properties.generalCategory != .control }
        return String(String.UnicodeScalarView(filtered).prefix(maxTitleLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func defaultTitle(for kind: SessionKind) -> String {
        switch kind {
        case let .terminal(command, _, _, _):
            guard let first = command.first else { return "shell" }
            let name = (first as NSString).lastPathComponent
            return name.isEmpty ? first : name
        case let .web(url, _, _):
            return url
        case let .file(path):
            if path == "/" { return "/" }
            let name = (path as NSString).lastPathComponent
            return name.isEmpty ? path : name
        case let .page(page):
            return page
        case let .agentStream(command, _, _, _):
            guard let first = command.first else { return "agent" }
            let name = (first as NSString).lastPathComponent
            return name.isEmpty ? first : name
        }
    }

    public func applyingRename(_ newTitle: String?) -> Session {
        var copy = self
        if let newTitle {
            copy.title = newTitle
            copy.renamed = true
        } else {
            copy.renamed = false
            copy.title = Self.defaultTitle(for: kind)
        }
        return copy
    }

    public var program: String {
        if let foreground { return foreground }
        guard case let .terminal(argv, _, _, _) = kind else { return "" }
        return (argv.first as NSString?)?.lastPathComponent ?? ""
    }

    ///
    ///
    public var isAgentSession: Bool {
        if agent != nil { return true }
        if case .agentStream = kind { return true }
        return terminalAgentBrand != nil
    }

    /// Launch provenance survives a manually launched agent's stale conversation handle.
    public var launchedInteractiveShell: Bool {
        guard case let .terminal(command, _, _, _) = kind else { return false }
        guard let executable = command.first else { return true }
        guard ["zsh", "bash", "fish", "sh", "dash", "ksh"].contains((executable as NSString).lastPathComponent) else { return false }
        return command.dropFirst().allSatisfy { ["-l", "-i", "-il", "-li", "--login"].contains($0) }
    }

    public var isShellSession: Bool {
        if case .terminal = kind { return !isAgentSession }
        return false
    }

    /// Structured creation intent used by GUI terminal and agent requests.
    public var creationPlacement: SessionCreationPlacement? {
        if let placement=creation?.placement {return placement}
        return         switch kind {
        case let .terminal(_, _, env, _), let .agentStream(_, _, env, _):
            SessionCreationPlacement.read(from: env)
        default: nil
        }
    }

    ///
    public var creationWorkspace: String? {
        guard case let .agentStream(_, _, env, _) = kind else { return nil }
        for pair in env where pair.count == 2 && pair[0] == "TEXO_WORKSPACE" {
            if !pair[1].isEmpty { return pair[1] }
        }
        return nil
    }

    public var shellStatusLabel: String? {
        guard isShellSession else { return nil }
        switch state {
        case .idle: return "Waiting for Input"
        case let .busy(what): return what.map(SessionState.displayReason) ?? L10n.tr("Running")
        case let .waiting(why): return why.map { L10n.tr("Waiting for input: %@", SessionState.displayReason($0)) } ?? "Waiting for Input"
        case .scheduled: return L10n.tr("Waiting for wake-up")
        case let .exited(code): return code == 0 ? "Exited" : L10n.tr("Exited (%lld)", Int64(code))
        }
    }

    public var wantsAttention: Bool { !isShellSession && state.wantsAttention }

    public var terminalAgentBrand: String? {
        guard case let .terminal(command, _, _, _) = kind else { return nil }
        func brand(_ name: String) -> String? {
            switch name {
            case "claude": return "claude"
            case "codex": return "codex"
            case "opencode": return "opencode"
            case "agy", "antigravity": return "antigravity"
            case "texo-agent": return "texo-agent"
            case "mcode", "minimax": return "minimax"
            case "kimi": return "kimi"
            case "grok": return "grok"
            case "dsh-tui", "deepseek-tui", "deepseek": return "deepseek"
            case "pi": return "pi"
            case "crush": return "crush"
            default: return nil
            }
        }
        if let foreground, let current = brand(foreground) { return current }
        guard let executable = command.first else { return nil }
        let exe = (executable as NSString).lastPathComponent
        if exe == "texo", let sub = command.dropFirst().first {
            switch sub {
            case "minimax-tui": return "minimax"
            case "grok-tui": return "grok"
            case "kimi-tui": return "kimi"
            case "deepseek-tui": return "deepseek"
            default: return nil
            }
        }
        return brand(exe)
    }

    ///
    public var brandProgram: String {
        if let streamProgram { return streamProgram }
        if case .agentStream = kind, let reported = agentReportedProgram { return reported }
        if let terminalBrand = terminalAgentBrand { return terminalBrand }
        return program
    }

    ///
    public var agentReportedProgram: String? {
        let name = agent?.tool.rawName ?? ""
        return name.isEmpty ? nil : name
    }

    /// `texo deepseek-app` → deepseek, `texo-agent --stdio` → texo-agent.
    public var streamProgram: String? {
        if isCtxAgentPanel { return "texo-agent" }
        guard case let .agentStream(command, _, _, _) = kind, command.count >= 2 else { return nil }
        let executable = (command[0] as NSString).lastPathComponent
        guard executable == "texo" else { return nil }
        switch command[1] {
        case "codex-app": return "codex"
        case "claude-app", "claude-tmux-app": return "claude"
        case "opencode-app": return "opencode"
        case "deepseek-app": return "deepseek"
        case "kimi-app": return "kimi"
        case "minimax-app": return "minimax"
        case "grok-app": return "grok"
        case "antigravity-app": return "antigravity"
        default: return nil
        }
    }

    ///
    public var isCtxAgentPanel: Bool {
        guard case let .agentStream(command, _, _, _) = kind, !command.isEmpty else { return false }
        return (command[0] as NSString).lastPathComponent == "texo-agent" && command.contains("--stdio")
    }

    ///
    public var canFork: Bool {
        if isCtxAgentPanel { return true }
        guard case let .agentStream(command, _, _, _) = kind, command.count >= 2 else { return false }
        return ["claude-app", "claude-tmux-app", "codex-app", "opencode-app", "kimi-app", "minimax-app", "antigravity-app", "grok-app"]
            .contains(command[1])
    }

    public static let tuiViewEnvKey = "TEXO_VIEW_OF"

    ///
    public var isTUIViewHelper: Bool {
        guard case let .terminal(command, _, env, _) = kind else { return false }
        if env.contains(where: { $0.first == Session.tuiViewEnvKey }) { return true }
        return command.count > 1 && command[1] == "claude-tmux-app" && command.contains("--attach")
    }

    public var tuiViewTarget: String? {
        guard isTUIViewHelper, case let .terminal(command, _, env, _) = kind else { return nil }
        if let pair = env.first(where: { $0.count == 2 && $0[0] == Session.tuiViewEnvKey }) { return pair[1] }
        guard let flag = command.firstIndex(of: "--attach"), flag + 1 < command.count else { return nil }
        return command[flag + 1]
    }

    public var offersTUIView: Bool { tuiViewCommand != nil }

    public var tuiViewCommand: [String]? {
        guard case let .agentStream(command, _, _, _) = kind, command.count >= 2,
              command[1] == "claude-tmux-app",
              !command.dropFirst(2).contains(where: { $0 == "--attach" || $0 == "--stop" })
        else { return nil }
        return [command[0], "claude-tmux-app", "--attach", rawID]
    }

    public var rawID: String {
        guard let origin, id.hasPrefix("\(origin.name)/") else { return id }
        return String(id.dropFirst(origin.name.count + 1))
    }

    ///
    public func tagged(origin: RemoteOrigin) -> Session {
        var copy = self
        copy.origin = origin
        copy.id = "\(origin.name)/\(id)"
        copy.parent = parent.map { $0.contains("/") ? $0 : "\(origin.name)/\($0)" }
        return copy
    }

    ///
    public var socketPath: String? {
        if case let .hosted(socket, _) = liveness { return socket }
        return nil
    }

    public var attachTarget: AttachTarget? {
        guard let socketPath else { return nil }
        guard let origin else { return .direct(socket: socketPath) }
        return .viaBroker(socket: origin.socket, session: rawID)
    }

    ///
    public var hostIdentity: String? {
        guard case let .hosted(socket, pid) = liveness else { return nil }
        return "\(origin?.name ?? "")\(socket)#\(pid)"
    }

    ///
    ///
    ///
    ///
    public var isDead: Bool {
        guard kind.tag == "terminal" || kind.tag == "agent_stream" else { return false }
        if case .exited = state { return true }
        return socketPath == nil
    }

    ///
    public var url: String? {
        if case let .web(url, _, _) = kind { return url }
        return nil
    }

    ///
    public var webProfile: String? {
        if case let .web(_, profile, _) = kind { return profile }
        return nil
    }

    public var webOnHost: Bool {
        if case let .web(_, _, onHost) = kind { return onHost }
        return false
    }

    /// Record ownership is independent of where a web tab renders; all web tabs render locally.
    public var usesRemoteBrowser: Bool { false }
}



public struct Remote: Equatable, Sendable, Identifiable {
    public enum State: Equatable, Sendable {
        case down
        case connecting
        ///
        case up(build: String?, home: String?, machine: String?)
        case failed(message: String)

        public var isUp: Bool { if case .up = self { return true }; return false }
    }

    public let name: String
    public let host: String
    public let texoHome: String?
    public let texoBin: String?
    public var isRelay: Bool { host.hasPrefix("relay:") }
    public let auto: Bool
    public let state: State
    public let socket: String
    ///
    public let isSelf: Bool

    public var id: String { name }

    public var origin: RemoteOrigin { RemoteOrigin(name: name, socket: socket) }

    public var home: String? {
        if case let .up(_, home, _) = state { return home }
        return nil
    }

    public var machine: String? {
        if case let .up(_, _, machine) = state { return machine }
        return nil
    }

    public var build: String? {
        if case let .up(build, _, _) = state { return build }
        return nil
    }

    public init(
        name: String, host: String, texoHome: String? = nil, texoBin: String? = nil, auto: Bool = true,
        state: State = .down, socket: String, isSelf: Bool = false
    ) {
        self.name = name
        self.host = host
        self.texoHome = texoHome
        self.texoBin = texoBin
        self.auto = auto
        self.state = state
        self.socket = socket
        self.isSelf = isSelf
    }
}

extension Remote: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        texoHome = try c.decodeIfPresent(String.self, forKey: .texo_home)
        texoBin = try c.decodeIfPresent(String.self, forKey: .texo_bin)
        auto = try c.decodeIfPresent(Bool.self, forKey: .auto) ?? true
        socket = try c.decode(String.self, forKey: .socket)
        isSelf = try c.decodeIfPresent(Bool.self, forKey: .is_self) ?? false
        switch try c.decode(String.self, forKey: .state) {
        case "down": state = .down
        case "connecting": state = .connecting
        case "up":
            state = .up(
                build: try c.decodeIfPresent(String.self, forKey: .build),
                home: try c.decodeIfPresent(String.self, forKey: .home),
                machine: try c.decodeIfPresent(String.self, forKey: .machine)
            )
        case "failed":
            state = .failed(message: try c.decodeIfPresent(String.self, forKey: .message) ?? "连不上")
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .state, in: c, debugDescription: "不认识的远端状态: \(other)"
            )
        }
    }
}


private enum K: String, CodingKey {
    case shellCommands = "shell_commands"
    case programRecords = "program_records"
    case terminalReports = "terminal_reports"
    case id, folder, title, parent, collapsed, order, context, name, foreground
    case creation
    case renamed, archived
    case content_title
    case task, handoff, progress
    case created_at, snapshot, host_build, touched
    case kind, command, cwd, env, login
    case url, path, profile, page, on_host
    case state, what, why, code
    case next_at_ms, interval_seconds
    case liveness, socket, pid, handle
    case agent, tool
    case host, texo_home, texo_bin, auto, build, message, home, machine, is_self
}

extension AgentHandle: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        tool = AgentTool(parsing: try c.decode(String.self, forKey: .tool))
        id = try c.decode(String.self, forKey: .id)
        cwd = try c.decode(String.self, forKey: .cwd)
    }
}

extension SessionKind: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "terminal":
            self = .terminal(
                command: try c.decodeIfPresent([String].self, forKey: .command) ?? [],
                cwd: try c.decodeIfPresent(String.self, forKey: .cwd) ?? "",
                env: try c.decodeIfPresent([[String]].self, forKey: .env) ?? [],
                login: try c.decodeIfPresent(Bool.self, forKey: .login) ?? false
            )
        case "web":
            self = .web(
                url: try c.decode(String.self, forKey: .url),
                profile: try c.decodeIfPresent(String.self, forKey: .profile),
                onHost: try c.decodeIfPresent(Bool.self, forKey: .on_host) ?? false
            )
        case "file":
            self = .file(path: try c.decode(String.self, forKey: .path))
        case "page":
            self = .page(page: try c.decodeIfPresent(String.self, forKey: .page) ?? "")
        case "agent_stream":
            self = .agentStream(
                command: try c.decodeIfPresent([String].self, forKey: .command) ?? [],
                cwd: try c.decodeIfPresent(String.self, forKey: .cwd) ?? "",
                env: try c.decodeIfPresent([[String]].self, forKey: .env) ?? [],
                login: try c.decodeIfPresent(Bool.self, forKey: .login) ?? false
            )
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "不认识的 session kind: \(other)"
            )
        }
    }
}

extension SessionState: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        switch try c.decode(String.self, forKey: .state) {
        case "idle": self = .idle
        case "busy": self = .busy(what: try c.decodeIfPresent(String.self, forKey: .what))
        case "waiting": self = .waiting(why: try c.decodeIfPresent(String.self, forKey: .why))
        case "scheduled":
            self = .scheduled(
                nextAt: try c.decodeIfPresent(UInt64.self, forKey: .next_at_ms)
                    .map { Date(timeIntervalSince1970: Double($0) / 1000) },
                interval: try c.decodeIfPresent(UInt64.self, forKey: .interval_seconds)
                    .map { TimeInterval($0) }
            )
        case "exited": self = .exited(code: try c.decodeIfPresent(Int32.self, forKey: .code) ?? 0)
        case _: self = .idle
        }
    }
}

extension Liveness: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        switch try c.decode(String.self, forKey: .liveness) {
        case "hosted":
            self = .hosted(
                socket: try c.decode(String.self, forKey: .socket),
                pid: try c.decodeIfPresent(UInt32.self, forKey: .pid) ?? 0
            )
        case "external": self = .external(handle: try c.decode(String.self, forKey: .handle))
        case "restorable": self = .restorable
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .liveness, in: c, debugDescription: "不认识的 liveness: \(other)"
            )
        }
    }
}

extension Session: Decodable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        id = try c.decode(String.self, forKey: .id)
        creation=try c.decodeIfPresent(SessionCreationIntent.self,forKey:.creation)
        title = try c.decode(String.self, forKey: .title)
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        renamed = try c.decodeIfPresent(Bool.self, forKey: .renamed) ?? false
        contentTitle = try c.decodeIfPresent(String.self, forKey: .content_title)
        task = try c.decodeIfPresent(String.self, forKey: .task)
        foreground = try c.decodeIfPresent(String.self, forKey: .foreground)
        createdAt = try c.decodeIfPresent(UInt64.self, forKey: .created_at) ?? 0
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        agent = try c.decodeIfPresent(AgentHandle.self, forKey: .agent)
        hostBuild = try c.decodeIfPresent(String.self, forKey: .host_build)
        touched = try c.decodeIfPresent([String].self, forKey: .touched) ?? []
        handoff = try c.decodeIfPresent(String.self, forKey: .handoff)
        progress = try? c.decodeIfPresent(TerminalProgress.self, forKey: .progress)
        kind = try SessionKind(from: decoder)
        programRecords = try c.decodeIfPresent([ProgramRecord].self, forKey: .programRecords) ?? []
        terminalReports = try c.decodeIfPresent(Bool.self, forKey: .terminalReports) ?? false
        shellCommands = Array((try c.decodeIfPresent([ShellCommand].self, forKey: .shellCommands) ?? []).prefix(10))
        state = try SessionState(from: decoder)
        liveness = try Liveness(from: decoder)
    }
}


///
public struct DirListing: Equatable, Sendable {
    ///
    public let path: String
    public let parent: String?
    public let home: String
    public let entries: [DirEntry]
    public let truncated: Bool

    public init(
        path: String, parent: String? = nil, home: String, entries: [DirEntry] = [],
        truncated: Bool = false
    ) {
        self.path = path
        self.parent = parent
        self.home = home
        self.entries = entries
        self.truncated = truncated
    }
}

public struct DirEntry: Equatable, Sendable, Identifiable {
    public let name: String
    public let path: String
    public let hidden: Bool

    public var id: String { path }

    public init(name: String, path: String, hidden: Bool = false) {
        self.name = name
        self.path = path
        self.hidden = hidden
    }
}

extension DirListing: Decodable {
    private enum K: String, CodingKey { case path, parent, home, entries, truncated }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        path = try c.decode(String.self, forKey: .path)
        parent = try c.decodeIfPresent(String.self, forKey: .parent)
        home = try c.decode(String.self, forKey: .home)
        entries = try c.decodeIfPresent([DirEntry].self, forKey: .entries) ?? []
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }
}

extension DirEntry: Decodable {
    private enum K: String, CodingKey { case name, path, hidden }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
    }
}
