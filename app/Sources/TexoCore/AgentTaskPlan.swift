import Foundation

/// Provider-independent task progress. An empty snapshot explicitly clears the plan.
public struct AgentTaskPlan: Equatable, Codable, Sendable {
    public enum Status: String, Codable, Sendable {
        case pending, inProgress = "in_progress", completed
    }

    public struct Step: Equatable, Codable, Sendable {
        public let step: String
        public let status: Status
    }

    public let steps: [Step]
    public let explanation: String?
    public var completedCount: Int { steps.filter { $0.status == .completed }.count }
    public var isComplete: Bool { !steps.isEmpty && completedCount == steps.count }
    public var current: Step? { steps.first { $0.status == .inProgress } }
    public var defaultExpanded: Bool { !isComplete && steps.count <= 8 }
    public var transcriptText: String {
        steps.map { "[\($0.status.rawValue)] \($0.step)" }.joined(separator: "\n")
    }

    public init?(event: [String: Any]) {
        guard let entries = event["steps"] as? [[String: Any]], entries.count <= 50 else { return nil }
        var result: [Step] = []
        for entry in entries {
            guard let text = entry["step"] as? String, text.utf8.count <= 2000,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let raw = entry["status"] as? String, let status = Status(rawValue: raw) else { return nil }
            result.append(.init(step: text, status: status))
        }
        steps = result
        explanation = (event["explanation"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Only recognize the exact format emitted by older texo agent versions.
    /// Ordinary notices and partial lists must remain ordinary text.
    public init?(legacyNotice: String) {
        let lines = legacyNotice.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        guard !lines.isEmpty else { return nil }
        var entries: [[String: Any]] = []
        for line in lines {
            guard line.hasPrefix("["), let end = line.firstIndex(of: "]"),
                  line.index(after: end) < line.endIndex, line[line.index(after: end)] == " " else { return nil }
            let status = String(line[line.index(after: line.startIndex)..<end])
            let text = String(line[line.index(end, offsetBy: 2)...])
            entries.append(["step": text, "status": status])
        }
        self.init(event: ["steps": entries])
    }
}
