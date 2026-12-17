import Foundation

/// One delegate call, with independently settling members. Stored with the transcript
/// so replay, cache restore, and both desktop renderers use the same result.
public struct AgentSubtasks: Equatable, Codable, Sendable {
    public enum Status: String, Codable, Sendable {
        case running, completed, partial, failed, interrupted, unavailable

        public var label: String {
            switch self {
            case .running: "In Progress"
            case .completed: "Completed"
            case .partial: L10n.tr("To be continued")
            case .failed: L10n.tr("Failed")
            case .interrupted: "Stopped"
            case .unavailable: "Unknown status"
            }
        }
    }

    public struct Task: Equatable, Codable, Sendable, Identifiable {
        public let id: Int
        public var prompt: String
        public var status: Status
        public var result: String
        public var sequence: UInt64

        public var title: String {
            var line = prompt.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? ""
            line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let colon = line.firstIndex(where: { $0 == ":" || $0 == "：" }),
               line.distance(from: line.startIndex, to: colon) <= 30,
               line[..<colon].contains("任务") {
                line = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty { return L10n.tr("Subsession %lld", id + 1) }
            return line.count > 64 ? String(line.prefix(64)) + "…" : line
        }

        public var failureSummary: String? {
            guard status == .failed else { return nil }
            let line = result.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? L10n.tr("Subsession failed")
            return line.count > 100 ? String(line.prefix(100)) + "…" : line
        }
    }

    public let parentCall: String
    public private(set) var tasks: [Task]
    public var completedCount: Int { tasks.filter { $0.status == .completed }.count }
    public var failedCount: Int { tasks.filter { $0.status == .failed }.count }
    public var runningCount: Int { tasks.filter { $0.status == .running }.count }
    public var summary: String {
        var parts = [L10n.tr("%lld/%lld complete", completedCount, tasks.count)]
        if runningCount > 0 { parts.append(L10n.tr("%lld running", runningCount)) }
        if failedCount > 0 { parts.append(L10n.tr("%lld failed", failedCount)) }
        let partial = tasks.filter { $0.status == .partial }.count
        if partial > 0 { parts.append(L10n.tr("%lld to be continued", partial)) }
        let stopped = tasks.filter { $0.status == .interrupted }.count
        if stopped > 0 { parts.append(L10n.tr("%lld stopped", stopped)) }
        let unknown = tasks.filter { $0.status == .unavailable }.count
        if unknown > 0 { parts.append(L10n.tr("%lld unknown", unknown)) }
        return parts.joined(separator: " · ")
    }

    public init?(event: [String: Any], sequence: UInt64) {
        guard let parent = event["parent_call"] as? String, !parent.isEmpty,
              let index = event["index"] as? Int, (0..<4).contains(index) else { return nil }
        let task: Task
        switch event["type"] as? String {
        case "subagent_started", "subagent_progress":
            guard let prompt = (event["task"] as? String) ?? (event["agent_id"] is String ? "继续子会话" : nil) else { return nil }
            guard !prompt.isEmpty else { return nil }
            let progress = event["type"] as? String == "subagent_progress" ? event["progress"] as? String ?? "" : ""
            task = .init(id: index, prompt: prompt, status: .running, result: progress, sequence: sequence)
        case "subagent_completed":
            let result = event["result"] as? [String: Any] ?? [:]
            let success = result["ok"] as? Bool
            let partial = result["partial"] as? Bool == true
            task = .init(id: index, prompt: "", status: partial ? .partial : success == true ? .completed : success == false ? .failed : .unavailable,
                         result: (result["answer"] as? String) ?? (result["error"] as? String) ?? "", sequence: sequence)
        default: return nil
        }
        parentCall = parent
        tasks = [task]
    }

    /// A terminal frame proves progress, never successful completion or a final answer.
    public init(terminalProgress: ClaudeTerminalActivity.Progress, sequence: UInt64) {
        parentCall = "claude-terminal:\(terminalProgress.name)"
        tasks = [.init(id: 0, prompt: terminalProgress.name, status: .running,
                       result: terminalProgress.detail + "\n\n" + terminalProgress.elapsed + " · ↓ " + terminalProgress.tokens + " tokens",
                       sequence: sequence)]
    }

    /// Older panel caches only have the task text; they cannot prove completion.
    public init?(legacyNotice: String, sequence: UInt64) {
        guard let prefix = ["子会话：", "子 Agent："].first(where: legacyNotice.hasPrefix) else { return nil }
        let prompt = String(legacyNotice.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }
        parentCall = "legacy-subtask-\(sequence)"
        tasks = [.init(id: 0, prompt: prompt, status: .unavailable, result: "", sequence: sequence)]
    }

    public mutating func merge(_ incoming: Self) {
        guard parentCall == incoming.parentCall else { return }
        for task in incoming.tasks {
            if let index = tasks.firstIndex(where: { $0.id == task.id }) {
                // A delayed start supplies the prompt without reviving a completed member.
                if !task.prompt.isEmpty { tasks[index].prompt = task.prompt }
                if task.sequence > tasks[index].sequence {
                    tasks[index].status = task.status
                    tasks[index].result = task.result
                    tasks[index].sequence = task.sequence
                }
            } else { tasks.append(task) }
        }
        tasks.sort { $0.id < $1.id }
    }

    public mutating func settle(before sequence: UInt64, as status: Status) {
        for index in tasks.indices where tasks[index].status == .running && tasks[index].sequence < sequence {
            tasks[index].status = status
            // A late result remains authoritative even when the turn boundary arrived first.
        }
    }
}
