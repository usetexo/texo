import Foundation

public struct ScheduledAgent: Decodable, Equatable, Sendable {
    public var kind: String
    public var program: String?
    public var subcommand: String?
    public var name: String {
        switch kind {
        case "tui": return program ?? ""
        case "panel": return subcommand ?? ""
        default: return "texo-agent"
        }
    }
}

///
public enum ScheduleAgent: String, CaseIterable, Identifiable, Sendable {
    case ctxAgent = "texo-agent"
    case claude, codex, opencode
    case claudeTmuxApp = "claude-tmux-app"
    case claudeApp = "claude-app"
    case codexApp = "codex-app"
    case opencodeApp = "opencode-app"
    case deepseekApp = "deepseek-app"
    case kimiApp = "kimi-app"
    case minimaxApp = "minimax-app"
    case grokApp = "grok-app"
    case antigravityApp = "antigravity-app"
    case agy
    case minimaxTui = "minimax-tui"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .ctxAgent: "Texo Agent"
        case .claude: "Claude TUI"
        case .codex: "Codex TUI"
        case .opencode: "OpenCode TUI"
        case .claudeTmuxApp: L10n.tr("Claude Interactive")
        case .claudeApp: "Claude -p"
        case .codexApp: "Codex"
        case .opencodeApp: "OpenCode"
        case .deepseekApp: "DeepSeek"
        case .kimiApp: "Kimi Code"
        case .minimaxApp: "MiniMax Code"
        case .grokApp: "Grok Build"
        case .antigravityApp: "Antigravity"
        case .agy: "Antigravity TUI"
        case .minimaxTui: "MiniMax Code TUI"
        }
    }

    public var usesPermission: Bool { self == .ctxAgent }
}

public struct ScheduledTask: Decodable, Equatable, Identifiable, Sendable {
    public struct PendingWake: Decodable, Equatable, Sendable {
        public let request_id: String
        public let after_sequence: UInt64?
    }

    public struct Spec: Decodable, Equatable, Sendable {
        public var kind: String
        public var seconds: UInt64?
        public var hour: Int?
        public var minute: Int?
        public var at_ms: UInt64?
    }
    public struct Run: Decodable, Equatable, Sendable {
        public var at_ms: UInt64
        public var session: String?
        public var status: String
        public var late_ms: UInt64
        public var error: String?
    }
    public var id: String
    public var title: String
    public var prompt: String
    public var cwd: String
    public var permission: String
    public var spec: Spec
    public var enabled: Bool
    public var created_at_ms: UInt64
    public var next_run_at_ms: UInt64
    public var runs: UInt64
    public var last: Run?
    public var workspace: String?
    public var agent: ScheduledAgent?
    public var session_mode: String?
    public var loop_session_id: String?
    public var pending_wake: PendingWake?
    public var loop_state: LoopState?
    public var loop_summary: String?
    public var max_consecutive_failures: UInt32?
    public var min_quota_remaining_percent: UInt8?
    public var turn_timeout_seconds: UInt64?
    public var max_active_children: UInt32?
}

public enum LoopState: String, Decodable, Equatable, Sendable {
    case watching, running, needs_attention, quota_paused, error
    public var label: String {
        switch self {
        case .watching: L10n.tr("Watching")
        case .running: L10n.tr("Running")
        case .needs_attention: "Needs Attention"
        case .quota_paused: L10n.tr("Quota paused")
        case .error: L10n.tr("Circuit open")
        }
    }
}
public struct LoopTemplate: Decodable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var prompt: String
    public var every: String?
    public var daily: String?
}

public struct ScheduleTimerStatus: Decodable, Equatable, Sendable {
    public var installed: Bool
    public var active: Bool
}

public struct ScheduleDraft: Equatable, Identifiable, Sendable {
    public enum Frequency: String, CaseIterable, Sendable { case daily, every, once }
    public var id: String { taskID ?? "new" }
    public var taskID: String?
    public var title = ""
    public var prompt = ""
    public var cwd: String
    public var agent = ScheduleAgent.ctxAgent
    public var permission = "read-only"
    public var frequency: Frequency = .daily
    public var interval = "30"
    public var intervalUnit = "m"
    public var time: Date
    public var workspace: String
    public var disabled = false
    public var reuseLoop = false
    public var maxConsecutiveFailures = "3"
    public var minQuotaRemainingPercent = "0"
    public var turnTimeoutSeconds = "1800"
    public var maxActiveChildren = "4"
    public var loopSessionID: String?
    public var pendingWake: ScheduledTask.PendingWake?
    private var originalOnce: Date?

    public init(cwd: String, workspace: String, now: Date = Date()) {
        self.cwd = cwd; self.workspace = workspace
        time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: now) ?? now
    }
    public init(task: ScheduledTask) {
        self.init(cwd: task.cwd, workspace: task.workspace ?? "")
        taskID = task.id; title = task.title; prompt = task.prompt
        agent = ScheduleAgent(rawValue: task.agent?.name ?? "") ?? .ctxAgent
        permission = task.permission
        disabled = !task.enabled
        reuseLoop = task.session_mode == "reuse_loop"
        loopSessionID = task.loop_session_id
        pendingWake = task.pending_wake
        maxConsecutiveFailures = String(task.max_consecutive_failures ?? 3)
        minQuotaRemainingPercent = String(task.min_quota_remaining_percent ?? 0)
        turnTimeoutSeconds = String(task.turn_timeout_seconds ?? 1800)
        maxActiveChildren = String(task.max_active_children ?? 4)
        frequency = Frequency(rawValue: task.spec.kind) ?? .daily
        switch frequency {
        case .daily:
            time = Calendar.current.date(bySettingHour: task.spec.hour ?? 9, minute: task.spec.minute ?? 0,
                                         second: 0, of: Date()) ?? Date()
        case .every:
            let seconds = task.spec.seconds ?? 1800
            let unit: UInt64 = seconds % 86400 == 0 ? 86400 : (seconds % 3600 == 0 ? 3600 : (seconds % 60 == 0 ? 60 : 1))
            interval = String(seconds / unit)
            intervalUnit = [1: "s", 60: "m", 3600: "h", 86400: "d"][unit] ?? "m"
        case .once:
            time = Date(timeIntervalSince1970: Double(task.spec.at_ms ?? 0) / 1000)
            originalOnce = time
        }
    }
    public mutating func apply(_ template: LoopTemplate) {
        title = template.title; prompt = template.prompt; reuseLoop = true; agent = .ctxAgent
        if let every = template.every {
            frequency = .every; interval = String(every.dropLast()); intervalUnit = String(every.suffix(1))
        } else if let daily = template.daily {
            frequency = .daily
            let parts = daily.split(separator: ":").compactMap { Int($0) }
            if parts.count == 2 { time = Calendar.current.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: time) ?? time }
        }
    }
    public func validation(now: Date = Date()) -> String? {
        if reuseLoop {
            guard let failures = UInt32(maxConsecutiveFailures), failures > 0,
                  let quota = UInt8(minQuotaRemainingPercent), quota <= 100,
                  let timeout = UInt64(turnTimeoutSeconds), timeout > 0, timeout <= UInt64.max / 1000,
                  let children = UInt32(maxActiveChildren), children > 0 else { return L10n.tr("Enter valid Loop limits.") }
            if [.claude, .codex, .opencode, .agy, .minimaxTui].contains(agent) { return L10n.tr("Loops require Texo Agent or a panel agent.") }
        }
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return L10n.tr("Enter a task name.") }
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return L10n.tr("Enter a task for the agent.") }
        if !cwd.hasPrefix("/") { return L10n.tr("Choose a local working directory.") }
        if frequency == .every {
            guard let number = UInt64(interval), let unit: UInt64 = ["s": 1, "m": 60, "h": 3600, "d": 86400][intervalUnit],
                  number > 0, number <= UInt64.max / 1000 / unit, number * unit >= 60 else {
                return L10n.tr("Enter a whole number of at least one minute.")
            }
        }
        if frequency == .once && time != originalOnce && time.timeIntervalSince1970 < (floor(now.timeIntervalSince1970 / 60) + 1) * 60 {
            return L10n.tr("Choose a future run time.")
        }
        return nil
    }
    public var arguments: [String] {
        var result = [taskID == nil ? "add" : "update"] + (taskID.map { [$0] } ?? [])
        result += ["--title", title, "--prompt", prompt, "--cwd", cwd, "--agent", agent.rawValue]
        result += ["--session-mode", reuseLoop ? "reuse_loop" : "new_session"]
        if reuseLoop {
            result += ["--max-consecutive-failures", maxConsecutiveFailures,
                       "--min-quota-remaining-percent", minQuotaRemainingPercent,
                       "--turn-timeout-seconds", turnTimeoutSeconds, "--max-active-children", maxActiveChildren]
        }
        if agent.usesPermission { result += ["--permission", permission] }
        result += workspace.isEmpty ? ["--no-workspace"] : ["--workspace", workspace]
        switch frequency {
        case .every: result += ["--every", interval + intervalUnit]
        case .daily:
            let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
            result += ["--daily", String(format: "%02d:%02d", parts.hour ?? 9, parts.minute ?? 0)]
        case .once:
            let format = DateFormatter(); format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "yyyy-MM-dd HH:mm"
            result += ["--once", format.string(from: time)]
        }
        if taskID == nil && disabled { result += ["--disabled"] }
        return result + ["--json"]
    }
}

/// The CLI owns the ledger, locking, time calculations and launchd registration.
/// No shell interpolation, direct ledger writes, or broker dependency in the UI.
public struct ScheduleClient: Sendable {
    public var binary: URL
    public var root: String
    public init(binary: URL, root: String = Paths.root()) { self.binary = binary; self.root = root }
    public struct Failure: LocalizedError, Sendable {
        public var errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }
    public func call(_ arguments: [String]) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let process = Process(); process.executableURL = binary
            process.arguments = ["schedule"] + arguments
            var environment = ProcessInfo.processInfo.environment; environment["TEXO_HOME"] = root
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            // One pipe is drained while the process runs, including bounded diagnostics on failures.
            process.standardError = output
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch { throw Failure(L10n.tr("Could not start the scheduling service. Update or reinstall Texo.")) }
            let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            watchdog.schedule(deadline: .now() + 45)
            watchdog.setEventHandler { if process.isRunning { process.terminate() } }
            watchdog.resume(); defer { watchdog.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                if process.terminationReason == .uncaughtSignal {
                    throw Failure(L10n.tr("The outcome is unknown. Refresh the task list before retrying."))
                }
                throw Failure(L10n.tr("The operation did not finish. Check the details before retrying.\n") + String(decoding: data.prefix(16_384), as: UTF8.self))
            }
            return data
        }.value
    }
    public func list() async throws -> [ScheduledTask] {
        try JSONDecoder().decode([ScheduledTask].self, from: await call(["ls", "--json"]))
    }
    public func timerStatus() async throws -> ScheduleTimerStatus {
        try JSONDecoder().decode(ScheduleTimerStatus.self, from: await call(["agent", "status", "--json"]))
    }
}
