import Foundation

/// Interactive menus emitted by Claude's setup and safety prompts. Parsing never
/// answers a question: each selection still requires the user's Continue.
public struct TerminalMenu: Equatable, Sendable {
    public struct Option: Equatable, Sendable {
        public let label: String
        public let description: String
        public var checked: Bool? = nil
    }

    public struct Questionnaire: Equatable, Codable, Sendable {
        public let tabs: [String]
        public let multiSelect: Bool
        public let inputIndex: Int?
        public let chatIndex: Int?
        public var submitIndex: Int? = nil
        public var inputText: String? = nil
        public var chosenIndex: Int? = nil
    }

    public let title: String
    public let prompt: String
    public let footer: String
    public let options: [Option]
    public let selected: Int
    public let identity: String
    public var questionnaire: Questionnaire? = nil
    public var questionnaireReview = false
    public var autoModeSetup = false
    public var browserSetup = false
    public var blockingSetup: Bool { autoModeSetup || browserSetup }

    public static func parse(_ screen: String) -> Self? {
        // Older hosts still send the whole animated terminal. Its native status
        // line must not reset a local choice or abort acknowledged navigation.
        let screen = ClaudeTerminalActivity.interactionSnapshot(screen)
        if let setup = parseAutoModeSetup(screen) { return setup }
        if let browser = parseBrowserSetup(screen) { return browser }
        if let trust = parseTrustFolder(screen) { return trust }
        if screen.contains("Claude wants to use your browser") { return nil }
        if screen.contains("Teach auto mode about your environment?"),
           let footer = screen.split(whereSeparator: \.isNewline).last?.lowercased(),
           footer.contains("to change"), footer.contains("enter to continue") { return nil }
        if let review = parseQuestionnaireReview(screen) { return review }
        if let question = parseQuestionnaire(screen) { return question }
        if screen.lowercased().contains("tab/arrow keys to navigate")
            || (screen.contains("Chat about this") && screen.contains("Enter to select"))
            || (screen.contains("Type something") && screen.contains("Enter to select")) {
            return nil
        }
        if screen.contains("Ready to submit your answers?") { return nil }
        // A checkbox question needs Space to toggle and Enter to submit. Keep
        // its native terminal controls instead of converting it to a radio menu.
        let lower = screen.lowercased()
        guard !lower.contains("space to select"), !lower.contains("space to toggle"),
              !screen.contains("☐"), !screen.contains("☑") else { return nil }
        let lines = screen.components(separatedBy: .newlines)
        let row = try! NSRegularExpression(pattern: #"^\s*(❯\s*)?(\d+)\.\s+(.+)$"#)
        var items: [(number: Int, text: String)] = []
        var selected: Int?
        var start: Int?
        var end = 0
        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            if let match = row.firstMatch(in: line, range: range),
               let numberRange = Range(match.range(at: 2), in: line),
               let number = Int(line[numberRange]),
               let textRange = Range(match.range(at: 3), in: line) {
                guard number == items.count + 1 else { return nil }
                if match.range(at: 1).location != NSNotFound {
                    guard selected == nil else { return nil }
                    selected = items.count
                }
                start = start ?? index
                items.append((number, String(line[textRange])))
                end = index + 1
            } else if !items.isEmpty {
                // Ink wraps a long option at the text column. Keep the full
                // billing/provider description instead of dropping its tail.
                if !line.trimmingCharacters(in: .whitespaces).isEmpty,
                   line.prefix(6).allSatisfy({ $0 == " " }), line.count > 6 {
                    items[items.count - 1].text += " " + line.trimmingCharacters(in: .whitespaces)
                    end = index + 1
                } else { break }
            }
        }
        guard let start, let selected, (2...12).contains(items.count) else { return nil }
        var intro = Array(lines[..<start])
        // Claude's welcome art ends in the second dotted rule. It is decoration,
        // not part of the question. Keep all text after it (including warnings).
        if let rule = intro.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(".....") && $0.filter({ $0 == "." }).count > 20 }) {
            intro = Array(intro.dropFirst(rule + 1))
        }
        let originalPrompt = intro.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !originalPrompt.isEmpty else { return nil }
        let rawOptions = items.map(\.text)
        func context(excluding known: [String]) -> String {
            let remaining = originalPrompt.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !known.contains($0) }
                .joined(separator: "\n")
            return remaining.isEmpty ? "" : "\n\n" + remaining
        }
        var title = L10n.tr("Claude Code setup")
        if lines.dropFirst(end).contains(where: { $0.contains("Tab to amend") && $0.contains("Esc to cancel") }) {
            title = L10n.tr("Claude Code confirmation")
        }
        var prompt = originalPrompt
        var options = rawOptions.map { text -> Option in
            let parts = text.components(separatedBy: " · ")
            return .init(label: parts[0], description: parts.dropFirst().joined(separator: " · "))
        }
        if originalPrompt.hasSuffix("Select login method:") {
            title = L10n.tr("Sign in to Claude Code")
            prompt = L10n.tr("Choose a sign-in method") + context(excluding: ["Select login method:",
                "Claude Code can be used with your Claude subscription or billed based on API usage through your Console account."])

            options = options.map { option in
                switch option.label {
                case "Claude account with subscription":
                    return .init(label: L10n.tr("Claude subscription account"), description: option.description)
                case "Anthropic Console account":
                    return .init(label: L10n.tr("Anthropic Console account"), description: option.description == "API usage billing" ? L10n.tr("API usage billing") : option.description)
                case "3rd-party platform":
                    return .init(label: L10n.tr("Third-party platform"), description: option.description)
                default: return option
                }
            }
        } else if originalPrompt.hasSuffix("How do you want to sign in?") {
            title = L10n.tr("Sign in to Anthropic Console")
            prompt = L10n.tr("Choose a Console sign-in method") + context(excluding: ["Anthropic Console account", "How do you want to sign in?"])
            options = options.map { option in
                switch option.label {
                case "Sign in with your Console account (recommended)":
                    return .init(label: L10n.tr("Sign in with a Console account"), description: L10n.tr("Recommended"))
                case "Create an API key (legacy)":
                    return .init(label: L10n.tr("Create API key"), description: option.description == "adds a key to your Console workspace" ? L10n.tr("Legacy method. Adds a key to your Console workspace.") : option.description)
                case "Go back": return .init(label: "Back", description: "")
                default: return option
                }
            }
        } else if originalPrompt.hasSuffix("Using 3rd-party platforms") {
            title = L10n.tr("Third-party platform")
            prompt = L10n.tr("Select a platform for Claude Code") + context(excluding: ["Using 3rd-party platforms"])
            options = options.map { option in
                .init(label: option.label == "Go back" ? "Back" : option.label,
                      description: option.description == "interactive setup" ? L10n.tr("Interactive setup") :
                        (option.description == "opens docs" ? L10n.tr("Open setup documentation") : option.description))
            }
        }
        let footer = lines.dropFirst(end).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(title: title, prompt: prompt, footer: footer,
                     options: options, selected: selected,
                     identity: originalPrompt + "\n" + rawOptions.joined(separator: "\n") + "\n" + footer)
    }

    private static func parseTrustFolder(_ screen: String) -> Self? {
        let lines = screen.components(separatedBy: .newlines)
        guard let footer = lines.lastIndex(where: {
            let text = $0.lowercased()
            return text.contains("enter to confirm") && text.contains("esc to cancel")
        }) else { return nil }
        let labels = ["No, exit", "Yes, I trust this folder"]
        var options: [(index: Int, label: String, selected: Bool)] = []
        for (index, line) in lines[..<footer].enumerated() {
            var text = line.trimmingCharacters(in: .whitespaces)
            var selected = false
            for glyph in ["❯", ">", "›"] where text.hasPrefix(glyph) {
                selected = true
                text = text.dropFirst(glyph.count).trimmingCharacters(in: .whitespaces)
                break
            }
            if labels.contains(text) {
                options.append((index, text, selected))
            }
        }
        guard options.count == 2, Set(options.map(\.label)) == Set(labels),
              options.filter(\.selected).count == 1,
              let first = options.first?.index, let last = options.last?.index,
              lines[first...last].allSatisfy({ line in
                  let text = line.trimmingCharacters(in: .whitespaces)
                  return text.isEmpty || labels.contains(where: { text.hasSuffix($0) })
              }) else { return nil }
        let prompt = lines[..<first].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let warning = prompt.lowercased()
        guard warning.contains("trust this folder") || warning.contains("trust this configuration") else { return nil }
        let footerText = lines[footer...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = options.firstIndex(where: \.selected) ?? 0
        return .init(title: L10n.tr("Trust this folder?"), prompt: prompt, footer: footerText,
                     options: options.map { .init(label: $0.label, description: "") },
                     selected: selected,
                     identity: prompt + "\n" + options.map(\.label).joined(separator: "\n") + "\n" + footerText)
    }
}

/// Drives the already-running bridge's existing Up/Down/Enter protocol. Literal
/// pasted numbers are NOT selection shortcuts in Claude's setup menu.
public struct TerminalMenuNavigation: Sendable {
    public enum Step: Equatable { case wait, key(String, finished: Bool), paste(String), replaceAndSubmit(String), changed }
    private let identity: String
    private let target: Int?
    private let checked: [Int: Bool]
    private let answer: String
    private var lastRequest: String?
    private var expected: Int?
    private var expectedChecks: [Bool?]?
    private var pasteTarget: Int?
    private var pasteText: String?
    private var awaitingText = false
    private var replaceText = false

    public init(menu: TerminalMenu, target: Int) {
        identity = menu.identity
        self.target = target
        checked = [:]
        answer = "继续（Enter）"
    }

    public init(menu: TerminalMenu, target: Int, text: String, selected: Set<Int>? = nil, canPaste: Bool = false) {
        identity = menu.identity
        let form = menu.questionnaire
        let paste = selected != nil && form?.submitIndex != nil && target == form?.inputIndex
        self.target = paste ? form?.submitIndex : target
        pasteTarget = paste ? target : nil
        pasteText = paste ? text : nil
        replaceText = canPaste && selected == nil && target == form?.inputIndex
        checked = selected.map { selected in
            Dictionary(uniqueKeysWithValues: menu.options.indices.compactMap { index in
                menu.options[index].checked != nil ? (index, index == target ? paste : selected.contains(index)) : nil
            })
        } ?? [:]
        answer = paste ? "继续（Enter）" : text
    }

    public init(menu: TerminalMenu, selected: Set<Int>) {
        identity = menu.identity
        target = menu.questionnaire?.submitIndex
        checked = Dictionary(uniqueKeysWithValues: menu.options.indices.compactMap { index in
            menu.options[index].checked.map { _ in (index, selected.contains(index)) }
        })
        answer = "继续（Enter）"
    }

    public mutating func next(menu: TerminalMenu?, requestID: String) -> Step {
        guard let menu, menu.identity == identity else { return .changed }
        if let target, !menu.options.indices.contains(target) { return .changed }
        guard requestID != lastRequest else { return .wait }
        if let expected, menu.selected != expected { return .changed }
        if awaitingText {
            func normalized(_ text: String?) -> String {
                (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            guard normalized(menu.questionnaire?.inputText) == normalized(pasteText) else { return .changed }
            // Typing selects Other in Claude's multiselect. Its acknowledgement
            // must arrive before moving to the separate Next/Submit row.
            guard let pasteTarget, menu.options[pasteTarget].checked == true else { return .changed }
            guard var expectedChecks else { return .changed }
            expectedChecks[pasteTarget] = true
            guard menu.options.map(\.checked) == expectedChecks else { return .changed }
            awaitingText = false
            self.pasteTarget = nil
            self.expectedChecks = expectedChecks
        }
        if let expectedChecks, menu.options.map(\.checked) != expectedChecks { return .changed }
        lastRequest = requestID
        expectedChecks = menu.options.map(\.checked)
        let toggle = menu.options.indices.first { index in
            if index == pasteTarget { return false }
            return checked[index].map { menu.options[index].checked != $0 } ?? false
        }
        guard let next = toggle ?? pasteTarget ?? target else { return .key(answer, finished: true) }
        if menu.selected == next {
            if next == pasteTarget, let pasteText {
                expected = menu.selected
                awaitingText = true
                return .paste(pasteText)
            }
            if let toggle {
                expected = menu.selected
                expectedChecks?[toggle] = checked[toggle]
                return .key(toggle == menu.questionnaire?.inputIndex ? "继续（Enter）" : "切换选择（Space）", finished: false)
            }
            if replaceText { return .replaceAndSubmit(answer) }
            return .key(answer, finished: true)
        }
        let down = menu.selected < next
        expected = menu.selected + (down ? 1 : -1)
        return .key(down ? "下一项（↓）" : "上一项（↑）", finished: false)
    }
}
