import Foundation
import TexoCore

/// Optional metadata on user_input_required. Old event logs and ordinary agent
/// questions remain readable through the existing questions field.
struct AgentTerminalInteraction: Equatable, Codable, Sendable {
    struct Option: Equatable, Identifiable, Codable, Sendable {
        let id: String
        let label: String
        var description: String? = nil
    }

    let kind: String
    let title: String
    let screen: String
    var selected: String?
    let options: [Option]
    var footer: String? = nil
    var controls: [String]? = nil

    static func decode(_ value: Any?) -> Self? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let result = try? JSONDecoder().decode(Self.self, from: data),
              result.kind == "terminal" || (result.kind == "theme"
                && !result.options.isEmpty
                && Set(result.options.map(\.id)).count == result.options.count
                && result.options.contains { $0.id == result.selected }) else { return nil }
        return result
    }
}

extension AgentStreamUserInput {
    static func terminalProjection(id: String, questions: [Question], interaction: AgentTerminalInteraction?)
        -> (TerminalMenu?, AgentTerminalInteraction?) {
        let raw = rawTerminalCard(id: id, questions: questions, interaction: interaction)
        if let raw, raw.kind == "terminal", let menu = TerminalMenu.parse(raw.screen) {
            if menu.questionnaire != nil { return (menu, raw) }
            return (menu, .init(kind: menu.autoModeSetup ? "auto_setup" : "menu", title: menu.title, screen: menu.prompt,
                         selected: "menu:\(menu.selected)",
                         options: menu.options.enumerated().map { index, option in
                             .init(id: "menu:\(index)", label: option.label, description: option.description)
                         }, footer: menu.footer, controls: menu.questionnaireReview ? ["left", "right"] : nil))
        }
        return (nil, raw)
    }

    private static func rawTerminalCard(id: String, questions: [Question], interaction: AgentTerminalInteraction?) -> AgentTerminalInteraction? {
        if let interaction { return interaction }
        // Hosts already running at app upgrade still emit the old questionnaire.
        // Present it as a terminal, using only keys that old hosts understand.
        guard id.hasPrefix("terminal-"), questions.count == 1,
              questions[0].id == "Claude 需要终端交互" else { return nil }
        var screen = questions[0].question
        let prefix = "Claude 需要终端交互\n\n"
        let suffix = "\n\n选择按键，或在其他回答中输入文字后发送。"
        if screen.hasPrefix(prefix) { screen.removeFirst(prefix.count) }
        if screen.hasSuffix(suffix) { screen.removeLast(suffix.count) }
        return .init(kind: "terminal", title: L10n.tr("Claude Code needs your input"), screen: screen, options: [])
    }
}
