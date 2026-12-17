import TexoCore
import Foundation

/// Pure display strings shared by the ViewModels and menu views.
enum AgentPresentation {
    static func effortName(_ effort: String) -> String {
        let chinese = effortLabel(effort)
        if effort == "default" || chinese.lowercased() == effort.lowercased() { return chinese }
        return "\(chinese) \(effort)"
    }

    ///
    static func effortMenuTitle(
        _ effort: String,
        agent: String? = nil,
        costs: [String: Double],
        notes: [String: String] = [:]
    ) -> String {
        let parts = [
            effortName(effort),
            effortBlurb(effort, agent: agent) ?? notes[effort],
            effortCostNote(effort, costs: costs),
        ]
        return parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    ///
    ///
    ///
    static func effortBlurb(_ effort: String, agent: String?) -> String? {
        switch agent {
        case "claude":
            switch effort {
            // Quick, straightforward implementation with minimal overhead
            case "low": L10n.tr("Direct implementation with minimal overhead")
            // Balanced approach with standard implementation and testing
            case "medium": L10n.tr("Standard implementation and testing")
            // Comprehensive implementation with extensive testing and documentation
            case "high": L10n.tr("Thorough implementation, testing, and documentation")
            // Deeper reasoning than high, just below maximum
            case "xhigh": L10n.tr("Deeper reasoning than high, just below max")
            // Maximum capability with deepest reasoning. May use excessive tokens… Use sparingly.
            case "max": L10n.tr("Deepest reasoning. May overthink simpler tasks.")
            default: nil
            }
        case "codex":
            switch effort {
            // Fast responses with lighter reasoning
            case "low": L10n.tr("Fast responses with light reasoning")
            // Balances speed and reasoning depth for everyday tasks
            case "medium": L10n.tr("Balanced speed and depth for everyday tasks")
            // Greater reasoning depth for complex problems
            case "high": L10n.tr("Deeper reasoning for complex problems")
            // Extra high reasoning depth for complex problems
            case "xhigh": L10n.tr("Extra depth for complex problems")
            // Maximum reasoning depth for the hardest problems
            case "max": L10n.tr("Maximum depth for the hardest problems")
            // Maximum reasoning with automatic task delegation
            case "ultra": L10n.tr("Maximum reasoning depth with automatic delegation")
            default: nil
            }
        default: nil
        }
    }

    ///
    static func effortCostNote(_ effort: String, costs: [String: Double]) -> String? {
        guard let cost = costs[effort], cost > 0, abs(cost - 1) >= 0.005 else { return nil }
        let times = String(format: "%.2f", cost)
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
        return "\(times)×"
    }

    static func effortLabel(_ effort: String) -> String {
        knownEffortLabel(effort) ?? effort
    }

    static func knownEffortLabel(_ effort: String) -> String? {
        switch effort {
        case "default": "Default"
        case "none": "Turn Off Thinking"
        case "minimal": "Minimal"
        case "low": "Low"
        case "medium": "Medium"
        case "high": "High"
        case "xhigh": "Extra High"
        case "max": "Max"
        case "ultra": "Ultra"
        case "ultracode": "Ultracode"
        default: nil
        }
    }

    static func splitApproval(_ summary: String) -> (String, String?) {
        guard let range = summary.range(of: " —— ") else { return (summary, nil) }
        let command = String(summary[..<range.lowerBound])
        let reason = String(summary[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        return (command, reason.isEmpty ? nil : reason)
    }

}
