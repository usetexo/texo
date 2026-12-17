import Combine
import Foundation

@MainActor
final class AgentQuestionnaireViewModel: ObservableObject {
    @Published private(set) var picked: [String: Set<String>] = [:]
    @Published var custom: [String: String] = [:]
    private var presentationID: String?

    func prepare(_ input: AgentStreamUserInput) {
        guard presentationID != input.presentationID else { return }
        presentationID = input.presentationID
        picked = input.terminalQuestionnaire.map { [AgentTerminalQuestionnaire.questionID: $0.initialPicked] } ?? [:]
        custom = [:]
        if let terminal = input.terminalQuestionnaire, !terminal.initialText.isEmpty {
            custom[AgentTerminalQuestionnaire.questionID] = terminal.initialText
        }
    }

    func toggle(_ label: String, in question: AgentStreamUserInput.Question) {
        var set = picked[question.id] ?? []
        if question.multiSelect {
            if set.contains(label) { set.remove(label) } else { set.insert(label) }
        } else {
            let selecting = !set.contains(label)
            set = selecting ? [label] : []
            if selecting { custom[question.id] = "" }
        }
        picked[question.id] = set
    }
    func answer(for question: AgentStreamUserInput.Question) -> String? {
        let allowsText = question.options.isEmpty || question.allowOther
        let typed = allowsText ? (custom[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let chosen = question.options.map(\.label).filter { picked[question.id]?.contains($0) ?? false }
        if question.multiSelect {
            let parts = chosen + (typed.isEmpty ? [] : [typed])
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
        if !typed.isEmpty { return typed }
        return chosen.isEmpty ? nil : chosen.joined(separator: ", ")
    }
    func complete(_ input: AgentStreamUserInput) -> Bool {
        let questions = input.questionnaireQuestions
        guard !questions.isEmpty else { return false }
        return questions.allSatisfy { !$0.required || answer(for: $0) != nil }
            && questions.contains { answer(for: $0) != nil }
    }
    func answers(_ input: AgentStreamUserInput) -> [String: String] {
        Dictionary(uniqueKeysWithValues: input.questionnaireQuestions.compactMap { question in
            answer(for: question).map { (question.id, $0) }
        })
    }

    func response(_ input: AgentStreamUserInput) -> AgentUserInputResponse? {
        guard complete(input) else { return nil }
        if let terminal = input.terminalQuestionnaire {
            return terminal.response(picked: picked[AgentTerminalQuestionnaire.questionID] ?? [],
                                     custom: custom[AgentTerminalQuestionnaire.questionID] ?? "")
        }
        return .answers(answers(input))
    }
}
