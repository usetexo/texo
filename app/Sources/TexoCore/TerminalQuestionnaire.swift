import Foundation

extension TerminalMenu {
    /// AskUserQuestion has a tab strip and a separate numbered “Chat about this”
    /// row. Restrict this adapter to that live layout, never a numbered reply.
    static func parseQuestionnaire(_ screen: String) -> Self? {
        let lines = screen.components(separatedBy: .newlines)
        guard let footer = lines.lastIndex(where: {
            let text = $0.lowercased()
            return text.contains("enter to select") && text.contains("esc to cancel")
        }) else { return nil }
        let tabHeader = lines[..<footer].lastIndex(where: {
            $0.contains("Submit") && ($0.contains("←") || $0.contains("→"))
        })
        let pattern = try! NSRegularExpression(pattern: #"^\s*([❯>]\s*)?(\d+)\.\s+(.+)$"#)
        let header: Int
        if let tabHeader { header = tabHeader }
        else {
            // A one-question dialog hides its Submit tab and uses an Up/Down
            // footer. Locate the question below its own rule, excluding history.
            guard !lines[footer].lowercased().contains("tab/arrow"),
                  let first = lines[..<footer].lastIndex(where: {
                      let text = $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "❯> "))
                      return text.hasPrefix("1. ")
                  }), let rule = lines[..<first].lastIndex(where: { isQuestionnaireRule($0) }) else { return nil }
            header = rule
        }
        var options: [Option] = []
        var prompt: [String] = []
        var selected: Int?
        var inputIndex: Int?
        var chatIndex: Int?
        var submitIndex: Int?
        var inputText: String?
        var chosenIndex: Int?
        var numberedCount = 0
        for line in lines[(header + 1)..<footer] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || isQuestionnaireRule(trimmed) { continue }
            if let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let numberRange = Range(match.range(at: 2), in: line),
               let number = Int(line[numberRange]),
               let labelRange = Range(match.range(at: 3), in: line) {
                guard number == numberedCount + 1 else { return nil }
                numberedCount += 1
                if match.range(at: 1).location != NSNotFound {
                    guard selected == nil else { return nil }
                    selected = options.count
                }
                var label = String(line[labelRange])
                var checked: Bool?
                for (marker, value) in [("[ ] ", false), ("[x] ", true), ("[✓] ", true),
                                        ("[✔] ", true), ("☐ ", false), ("☑ ", true), ("☒ ", true)] {
                    if label.hasPrefix(marker) {
                        checked = value
                        label.removeFirst(marker.count)
                        break
                    }
                }
                if checked == nil, label.hasSuffix(" ✔") || label.hasSuffix(" ✓") {
                    guard chosenIndex == nil else { return nil }
                    chosenIndex = options.count
                    label.removeLast(2)
                }
                // The multi-select's Other row displays the existing answer in
                // place of its placeholder. It is immediately before Submit.
                if ["Type something.", "Type something", "Type your answer..."].contains(label) {
                    inputIndex = options.count
                }
                if label == "Chat about this" {
                    chatIndex = options.count
                    if inputIndex == nil, submitIndex == nil, options.count >= 2 {
                        inputIndex = options.count - 1
                        inputText = options.last!.label
                    }
                }
                options.append(.init(label: label, description: "", checked: checked))
            } else if ["Next", "Submit"].contains(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "❯> "))), !options.isEmpty {
                guard submitIndex == nil, chatIndex == nil, options.last?.checked != nil else { return nil }
                submitIndex = options.count
                // The final numbered item is always the text input, including
                // when Claude has replaced its placeholder with a saved draft.
                inputIndex = options.count - 1
                if !["Type something.", "Type something", "Type your answer..."].contains(options.last!.label) {
                    inputText = [options.last!.label, options.last!.description].filter { !$0.isEmpty }.joined(separator: " ")
                }
                if trimmed.hasPrefix("❯") || trimmed.hasPrefix(">") {
                    guard selected == nil else { return nil }
                    selected = options.count
                }
                let label = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "❯> "))
                options.append(.init(label: label, description: ""))
            } else if options.isEmpty {
                prompt.append(trimmed.hasPrefix("│") ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) : trimmed)
            } else if line.prefix(4).allSatisfy({ $0 == " " }), line.count > 4, chatIndex == nil, submitIndex == nil {
                let last = options.removeLast()
                options.append(.init(label: last.label,
                    description: [last.description, trimmed].filter { !$0.isEmpty }.joined(separator: " "), checked: last.checked))
            } else { return nil }
        }
        guard let selected, (2...12).contains(options.count), !prompt.isEmpty,
              chatIndex == nil || chatIndex == options.count - 1,
              chatIndex != nil || submitIndex != nil else { return nil }
        let multi = options.contains { $0.checked != nil }
        // Without visible checkbox state there is no way to acknowledge Space.
        if lines[footer].lowercased().contains("space to"), !multi { return nil }
        if multi && options.indices.contains(where: {
            $0 != inputIndex && $0 != chatIndex && $0 != submitIndex && options[$0].checked == nil
        }) { return nil }
        let tabs = tabHeader.map { questionnaireTabs(lines[$0]) } ?? []
        let question = prompt.joined(separator: "\n")
        // Editor hints appear only while the text row has focus. A checkbox
        // toggle can also mark the tab answered. Neither changes the question.
        let tabIdentity = tabs.map { $0.hasPrefix("✓ ") ? String($0.dropFirst(2)) : $0 }.joined(separator: "\n")
        let identityRows = options.enumerated().map { index, option in
            index == inputIndex ? "Other" : option.label + "\n" + option.description
        }
        let identity = [tabIdentity, question, identityRows.joined(separator: "\n"), multi ? "multi" : "single",
            submitIndex.map { "submit:\($0):\(options[$0].label)" } ?? ""].joined(separator: "\n")
        let questionnaire = Questionnaire(tabs: tabs, multiSelect: multi, inputIndex: inputIndex, chatIndex: chatIndex,
            submitIndex: submitIndex, inputText: inputText, chosenIndex: chosenIndex)
        return .init(title: L10n.tr("Claude has a question"), prompt: question, footer: "",
            options: options, selected: selected,
            identity: identity, questionnaire: questionnaire)
    }

    static func parseQuestionnaireReview(_ screen: String) -> Self? {
        let lines = screen.components(separatedBy: .newlines)
        guard let ready = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "Ready to submit your answers?" }),
              let title = lines[..<ready].lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "Review your answers" }),
              let header = lines[..<title].lastIndex(where: { $0.contains("Submit") && $0.contains("←") && $0.contains("→") }) else { return nil }
        let rows = lines[(ready + 1)...].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let expression = try! NSRegularExpression(pattern: #"^([❯>]\s*)?([12])\.\s+(Submit answers|Cancel)$"#)
        var selected: Int?
        for (index, line) in rows.enumerated() {
            guard index < 2, let match = expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let number = Range(match.range(at: 2), in: line), Int(line[number]) == index + 1,
                  let label = Range(match.range(at: 3), in: line), String(line[label]) == ["Submit answers", "Cancel"][index] else { return nil }
            if match.range(at: 1).location != NSNotFound {
                guard selected == nil else { return nil }
                selected = index
            }
        }
        guard rows.count == 2, let selected else { return nil }
        let summary = lines[(title + 1)..<ready].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let tabs = questionnaireTabs(lines[header]).joined(separator: " · ")
        let prompt = [tabs, summary, L10n.tr("Submit these answers?")].filter { !$0.isEmpty }.joined(separator: "\n\n")
        return .init(title: L10n.tr("Review Claude questionnaire"), prompt: prompt, footer: "",
            options: [.init(label: L10n.tr("Submit answers"), description: ""), .init(label: "Cancel", description: "")], selected: selected,
            identity: "review\n" + prompt, questionnaireReview: true)
    }

    private static func questionnaireTabs(_ line: String) -> [String] {
        let expression = try! NSRegularExpression(pattern: #"([☐☑☒□✔✓])\s*([^☐☑☒□✔✓←→]+)"#)
        let labels = expression.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { match -> String? in
            guard let marker = Range(match.range(at: 1), in: line), let text = Range(match.range(at: 2), in: line) else { return nil }
            let label = line[text].trimmingCharacters(in: .whitespaces)
            if label == "Submit" { return L10n.tr("Submit") }
            return (["☑", "☒"].contains(String(line[marker])) ? "✓ " : "") + label
        }
        return labels.isEmpty ? [line.trimmingCharacters(in: .whitespaces)] : labels
    }

    private static func isQuestionnaireRule(_ line: String) -> Bool {
        let text = line.trimmingCharacters(in: .whitespaces)
        return text.count >= 8 && text.allSatisfy { "─━╌═-".contains($0) }
    }
}
