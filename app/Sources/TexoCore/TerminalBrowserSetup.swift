import Foundation

extension TerminalMenu {
    static func parseBrowserSetup(_ screen: String) -> Self? {
        let lines = screen.components(separatedBy: .newlines)
        guard let title = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "Claude wants to use your browser" }) else { return nil }
        let names = ["Install extension", "Not now", "Don't ask again"]
        var options: [Option] = []
        var selected: Int?
        var firstOption: Int?
        var rawOptions: [String] = []
        for index in (title + 1)..<lines.count {
            var line = lines[index].trimmingCharacters(in: .whitespaces)
            let focused = line.hasPrefix("❯ ") || line.hasPrefix("› ") || line.hasPrefix("> ")
            if focused { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
            if let name = names.first(where: { line.hasPrefix($0 + "  ") }) {
                guard options.count < names.count, name == names[options.count] else { return nil }
                let detail = String(line.dropFirst(name.count)).trimmingCharacters(in: .whitespaces)
                guard !detail.isEmpty else { return nil }
                if focused { guard selected == nil else { return nil }; selected = options.count }
                firstOption = firstOption ?? index
                options.append(.init(label: ["安装扩展", "暂不使用", "不再询问"][options.count], description: detail))
                rawOptions.append(name + "\n" + detail)
            } else if !options.isEmpty && !line.isEmpty {
                // Unknown footer or another live screen must not reuse this menu.
                return nil
            }
        }
        guard options.count == 3, let selected, let firstOption else { return nil }
        let prompt = lines[(title + 1)..<firstOption].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard prompt.hasPrefix("This task could use your Chrome browser."),
              prompt.contains("The Claude in Chrome extension") else { return nil }
        return .init(title: "Claude 浏览器设置", prompt: prompt, footer: "", options: options,
                     selected: selected, identity: "browser\n" + prompt + "\n" + rawOptions.joined(separator: "\n"), browserSetup: true)
    }
}
