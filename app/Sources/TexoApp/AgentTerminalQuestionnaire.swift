import TexoCore
import Foundation

/// Converts a recognized terminal page to the existing questionnaire model and
/// maps its structured selections back to the acknowledged tmux key protocol.
struct AgentTerminalQuestionnaire: Equatable, Sendable {
    // Legacy hosts use the original question ID as a wire key in every locale.
    static let questionID = "Claude 需要终端交互"
    let identity: String
    let questions: [AgentStreamUserInput.Question]
    let progress: String
    let hasPages: Bool
    let chatIndex: Int?
    let initialPicked: Set<String>
    let initialText: String
    let allowsCustom: Bool
    private let inputIndex: Int
    private let indices: [String: Int]

    init?(menu: TerminalMenu, questions supplied: [AgentStreamUserInput.Question] = [], canPaste: Bool = false) {
        guard let form = menu.questionnaire, let input = form.inputIndex else { return nil }
        let choices = menu.options.enumerated().filter { $0.offset != input && $0.offset != form.chatIndex && $0.offset != form.submitIndex }
        guard !choices.isEmpty, Set(choices.map(\.element.label)).count == choices.count else { return nil }
        func normalized(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let terminal = AgentStreamUserInput.Question(id: Self.questionID, header: form.multiSelect ? L10n.tr("Multiple selection") : L10n.tr("Select"),
            question: menu.prompt, options: choices.map { .init(label: $0.element.label, description: $0.element.description) },
            multiSelect: form.multiSelect)
        let question = supplied.first { candidate in
            candidate.multiSelect == form.multiSelect
                && normalized(candidate.question) == normalized(menu.prompt)
                && candidate.options.count == choices.count
                && zip(candidate.options, choices).allSatisfy { option, choice in
                    normalized(option.label) == normalized(choice.element.label)
                }
        } ?? terminal
        guard question.options.count == choices.count,
              Set(question.options.map(\.label)).count == choices.count else { return nil }
        identity = menu.identity
        questions = [.init(id: Self.questionID, header: question.header,
            question: question.question, options: question.options, multiSelect: question.multiSelect)]
        progress = form.tabs.joined(separator: " · ")
        hasPages = !form.tabs.isEmpty
        chatIndex = form.chatIndex
        inputIndex = input
        allowsCustom = canPaste || (form.submitIndex == nil && form.inputText == nil)
        initialText = allowsCustom && (menu.options[input].checked == true || form.chosenIndex == input) ? form.inputText ?? "" : ""
        indices = Dictionary(uniqueKeysWithValues: choices.enumerated().map { index, choice in
            (question.options[index].label, choice.offset)
        })
        initialPicked = Set(choices.enumerated().filter { index, choice in
            form.multiSelect ? choice.element.checked == true : choice.offset == form.chosenIndex
        }.map { index, _ in question.options[index].label })
    }

    func response(picked: Set<String>, custom: String) -> AgentUserInputResponse? {
        guard picked.allSatisfy({ indices[$0] != nil }) else { return nil }
        let selected = Set(picked.compactMap { indices[$0] })
        let multi = questions[0].multiSelect
        let text = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            guard allowsCustom else { return nil }
            return .terminal(.answerText(inputIndex, text, selected: multi ? selected : nil))
        }
        guard !selected.isEmpty else { return nil }
        if multi { return .terminal(.chooseMany(selected)) }
        guard selected.count == 1, let index = selected.first else { return nil }
        return .terminal(.choose("menu:\(index)"))
    }
}
