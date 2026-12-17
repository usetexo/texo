import Foundation

extension TerminalMenu {
    /// This wizard grants optional access to history and other repositories.
    /// Only project the complete, recognizable live page; never infer consent.
    static func parseAutoModeSetup(_ screen: String) -> Self? {
        let lines = screen.components(separatedBy: .newlines)
        guard let footer = lines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              lines[footer].lowercased().contains("to change"),
              lines[footer].lowercased().contains("enter to continue"),
              lines[footer].lowercased().contains("esc to cancel"),
              let title = lines[..<footer].lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "Teach auto mode about your environment?" }) else { return nil }
        let names = ["How you use Claude here", "Also scan shell history", "Also scan your other repos", "Continue"]
        let row = try! NSRegularExpression(pattern: #"^\s*([❯›>]\s*)?(How you use Claude here|Also scan shell history|Also scan your other repos|Continue)(?:\s+(.+?))?\s*$"#)
        var options: [Option] = []
        var selected: Int?
        var intro: [String] = []
        for line in lines[(title + 1)..<footer] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if let match = row.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let nameRange = Range(match.range(at: 2), in: line) {
                guard options.count < names.count, String(line[nameRange]) == names[options.count] else { return nil }
                let value = Range(match.range(at: 3), in: line).map { String(line[$0]).trimmingCharacters(in: .whitespaces) } ?? ""
                switch options.count {
                case 0: guard ["Work", "Open source", "Hobby", "Mixed"].contains(value) else { return nil }
                case 1, 2: guard ["true", "false"].contains(value) else { return nil }
                default: guard value.isEmpty else { return nil }
                }
                if match.range(at: 1).location != NSNotFound {
                    guard selected == nil else { return nil }
                    selected = options.count
                }
                options.append(.init(label: names[options.count], description: value))
            } else if options.isEmpty { intro.append(trimmed) }
            else { return nil }
        }
        let prompt = intro.joined(separator: " ")
        guard options.count == 4, let selected,
              prompt.hasPrefix("Claude Code reads this project, your recent Claude sessions,"),
              prompt.contains("shell history and other repositories"),
              prompt.hasSuffix("customizes auto mode to make better decisions.") else { return nil }
        let identity = ([prompt, lines[footer]] + options.map { $0.label + "\n" + $0.description }).joined(separator: "\n")
        return .init(title: "配置 Claude Auto 模式", prompt: prompt, footer: "", options: options,
                     selected: selected, identity: identity, autoModeSetup: true)
    }
}
