import AppKit
import SwiftUI
import TexoCore

///
///
@MainActor
final class SlashPromptCompletion {
    struct Match: Equatable, Identifiable {
        let id: String
        let title: String
        let preview: String
        let text: String
    }

    private(set) var matches: [Match] = []
    private(set) var selected = 0
    private(set) var navigated = false
    private var panel: NSPanel?
    private let prompts: () -> [SavedPrompt]
    private let agentCommands: () -> [AgentSlashCommand]

    init(
        prompts: @escaping () -> [SavedPrompt] = { SavedPromptLibrary.shared.prompts },
        agentCommands: @escaping () -> [AgentSlashCommand] = { [] }
    ) {
        self.prompts = prompts
        self.agentCommands = agentCommands
    }

    var isVisible: Bool { panel?.isVisible == true && !matches.isEmpty }

    func update(draft: String, anchor: NSView) {
        guard draft.hasPrefix("/"), !draft.contains(where: { $0.isWhitespace }) else { hide(); return }
        let query = String(draft.dropFirst())
        let next = Self.matches(query, in: prompts(), commands: agentCommands())
        if next.map(\.id) != matches.map(\.id) {
            matches = next
            selected = 0
            navigated = false
        }
        guard !matches.isEmpty else { hide(); return }
        show(anchor: anchor)
    }

    static func matches(_ query: String, in prompts: [SavedPrompt], commands: [AgentSlashCommand] = []) -> [Match] {
        let cmdMatches = commands
            .filter { cmd in
                query.isEmpty
                    || cmd.name.localizedStandardContains(query)
                    || cmd.description.localizedStandardContains(query)
                    || (cmd.argumentHint?.localizedStandardContains(query) ?? false)
            }
            .map { cmd in
                let detail = [cmd.argumentHint, cmd.description.isEmpty ? nil : cmd.description]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                let insertText = cmd.argumentHint?.isEmpty == false ? "/\(cmd.name) " : "/\(cmd.name)"
                return Match(id: "cmd:\(cmd.name)", title: "/\(cmd.name)", preview: detail, text: insertText)
            }
        let promptMatches = prompts
            .filter { query.isEmpty || $0.title.localizedStandardContains(query) || $0.text.localizedStandardContains(query) }
            .map { prompt in
                Match(id: "prompt:\(prompt.id.uuidString)", title: prompt.title,
                      preview: String(prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)),
                      text: prompt.text)
            }
        let maxTotal = 8
        let cmdCap = promptMatches.isEmpty ? maxTotal : max(4, maxTotal - min(promptMatches.count, 4))
        let pickedCommands = Array(cmdMatches.prefix(cmdCap))
        let pickedPrompts = Array(promptMatches.prefix(maxTotal - pickedCommands.count))
        return pickedCommands + pickedPrompts
    }

    func move(_ delta: Int) {
        guard !matches.isEmpty else { return }
        selected = (selected + delta + matches.count) % matches.count
        navigated = true
        render()
    }

    func accept() -> Match? {
        guard matches.indices.contains(selected) else { return nil }
        let match = matches[selected]
        hide()
        return match
    }

    func hide() {
        panel?.orderOut(nil)
        if let panel, let parent = panel.parent { parent.removeChildWindow(panel) }
        matches = []
        navigated = false
    }

    private func show(anchor: NSView) {
        guard let window = anchor.window else { return }
        let panel = self.panel ?? Self.makePanel()
        self.panel = panel
        render()
        let size = panel.contentView?.fittingSize ?? NSSize(width: 360, height: 120)
        let anchorRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        panel.setFrame(NSRect(x: anchorRect.minX, y: anchorRect.maxY + 6, width: 360,
                              height: size.height), display: true)
        if panel.parent !== window { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    private func render() {
        guard let panel else { return }
        let host = NSHostingView(rootView: SlashPromptList(matches: matches, selected: selected))
        panel.contentView = host
        let height = host.fittingSize.height
        if abs(panel.frame.height - height) > 0.5 {
            var frame = panel.frame
            frame.size.height = height
            panel.setFrame(frame, display: true)
        }
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 120),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        return panel
    }
}

private struct SlashPromptList: View {
    let matches: [SlashPromptCompletion.Match]
    let selected: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(matches.enumerated()), id: \.element.id) { index, match in
                VStack(alignment: .leading, spacing: 2) {
                    Text(match.title).font(.system(size: MacType.list)).foregroundStyle(AppTheme.text).lineLimit(1)
                    if match.preview != match.title {
                        Text(match.preview).font(.system(size: MacType.secondary)).foregroundStyle(AppTheme.mutedText).lineLimit(1)
                    }
                }
                .padding(.horizontal, DesignTokens.Space.treeIndent)
                .padding(.vertical, DesignTokens.Space.tight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(index == selected ? AppTheme.surfaceSelected : .clear, in: RoundedRectangle(cornerRadius: MacRadius.medium))
            }
            Text(L10n.tr("Saved prompts · ↑↓ to select · Tab to insert · Return to send without a selection"))
                .font(.system(size: MacType.caption))
                .foregroundStyle(AppTheme.faintText)
                .padding(.horizontal, DesignTokens.Space.treeIndent)
                .padding(.top, 4)
        }
        .padding(DesignTokens.Space.small)
        .frame(width: 360, alignment: .leading)
        .modifier(SlashCompletionChrome())
    }
}

private struct SlashCompletionChrome: ViewModifier {
    func body(content: Content) -> some View {
        if MacShell.glass {
            content
                .background(MacGlassBackground(radius: 12))
                .clipShape(RoundedRectangle(cornerRadius: MacRadius.large))
        } else {
            content
                .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.large))
                .overlay(RoundedRectangle(cornerRadius: MacRadius.large).strokeBorder(AppTheme.hairline))
        }
    }
}
