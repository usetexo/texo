import Observation

@MainActor
@Observable
final class AgentMarkdownDetailsState {
    private var expanded: [String: Bool] = [:]

    func value(_ key: String, default fallback: Bool) -> Bool { expanded[key] ?? fallback }
    func set(_ value: Bool, for key: String) { expanded[key] = value }
}
