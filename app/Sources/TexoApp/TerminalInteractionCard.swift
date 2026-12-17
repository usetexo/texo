import TexoCore
import SwiftUI

struct TerminalInteractionCard: View {
    let interaction: AgentTerminalInteraction
    let style: AgentPaneStyle
    let onSubmit: (AgentTerminalAction) -> Void
    var navigating = false
    @State private var selected: String?
    @State private var text = ""

    private var selection: String? { selected ?? interaction.selected }
    private var usage: TerminalUsage? { interaction.kind == "terminal" ? TerminalUsage.parse(interaction.screen) : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let usage {
                TerminalUsageCard(usage: usage, interaction: interaction, style: style, onSubmit: onSubmit)
            } else {
                Label(interaction.title, systemImage: interaction.kind == "theme" ? "paintpalette" : (interaction.kind == "menu" ? "person.crop.circle" : "terminal"))
                    .font(style.font(12, .medium))
                    .foregroundStyle(style.foreground)
                if interaction.kind == "auto_setup" {
                    autoSetup
                } else if interaction.kind == "theme" || interaction.kind == "menu" {
                    choices
                } else {
                    terminal
                }
            }
        }
        .disabled(navigating)
        .onChange(of: interaction) { _, _ in selected = nil }
    }

    private var autoSetup: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            Text(interaction.screen).font(style.body).foregroundStyle(style.muted)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if interaction.options.count == 4 {
                HStack {
                    Text("How You Use Claude").font(style.body).foregroundStyle(style.foreground)
                    Spacer()
                    Button("‹") { onSubmit(.adjust(0, .left)) }.accessibilityLabel("Previous use case")
                    Text(L10n.tr(["Work": "Work", "Open source": "Open Source", "Hobby": "Personal", "Mixed": "Mixed"][interaction.options[0].description ?? ""] ?? interaction.options[0].description ?? ""))
                        .font(style.body).foregroundStyle(style.foreground)
                    Button("›") { onSubmit(.adjust(0, .right)) }.accessibilityLabel("Next use case")
                }
                ForEach(1..<3, id: \.self) { index in
                    HStack {
                        Text(L10n.tr(index == 1 ? "Also scan shell history" : "Also scan other repositories"))
                            .font(style.body).foregroundStyle(style.foreground)
                        Spacer()
                        let enabled = interaction.options[index].description == "true"
                        Button(enabled ? "On" : "Off") { onSubmit(.adjust(index, .right)) }
                            .buttonStyle(PillButtonStyle(.ghost, style: style))
                            .accessibilityLabel(index == 1 ? "Toggle shell history scanning" : "Toggle other repository scanning")
                            .accessibilityValue(enabled ? "On" : "Off")
                    }
                }
                HStack {
                    Button("Cancel") { onSubmit(.key(.escape)) }.buttonStyle(PillButtonStyle(.ghost, style: style))
                    Spacer()
                    Button("Continue") { onSubmit(.choose("menu:3")) }.buttonStyle(PillButtonStyle(.primary, style: style))
                }
            }
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 8) {
            if interaction.controls?.contains("left") == true {
                ScrollView(.vertical) {
                    Text(interaction.screen)
                        .font(style.body).foregroundStyle(style.muted)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 160)
            } else {
                Text(L10n.tr(interaction.kind == "theme" ? "Choose Terminal Theme" : interaction.screen))
                    .font(style.body).foregroundStyle(style.muted)
            }
            ForEach(interaction.options) { option in
                Button { selected = option.id } label: {
                    HStack(spacing: 8) {
                        Image(systemName: selection == option.id ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(selection == option.id ? style.primary : style.muted)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label).foregroundStyle(style.foreground)
                            if let description = option.description, !description.isEmpty {
                                Text(description).font(style.small).foregroundStyle(style.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .font(style.body)
                    .padding(.horizontal, 8).padding(.vertical, DesignTokens.Space.tight)
                    .background(selection == option.id ? style.primary.opacity(0.12) : Color.clear,
                                in: RoundedRectangle(cornerRadius: MacRadius.medium))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == option.id ? [.isSelected] : [])
            }
            if let footer = interaction.footer, !footer.isEmpty {
                Text(footer).font(style.small).foregroundStyle(style.muted).textSelection(.enabled)
            }
            HStack {
                if interaction.controls?.contains("left") == true {
                    Button("Go Back and Edit") { onSubmit(.key(.left)) }
                        .buttonStyle(PillButtonStyle(.ghost, style: style))
                }
                if navigating { Text("Switching option…").font(style.small).foregroundStyle(style.muted) }
                Spacer(minLength: 0)
                Button("Continue") { if let selection { onSubmit(.choose(selection)) } }
                    .buttonStyle(PillButtonStyle(.primary, style: style))
                    .disabled(selection == nil)
            }
        }
    }

    private var terminal: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: interaction.screen)
                    .font(.system(size: MacType.secondary, design: .monospaced))
                    .foregroundStyle(style.foreground)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(DesignTokens.Space.treeIndent)
            }
            .frame(height: min(240, CGFloat(interaction.screen.split(separator: "\n", omittingEmptySubsequences: false).count) * 16 + 20))
            .background(AppTheme.insetFill.opacity(0.16), in: RoundedRectangle(cornerRadius: MacRadius.medium))
            HStack(spacing: 8) {
                Button("Back") { onSubmit(.key(.escape)) }.help("Esc")
                Button("↑") { onSubmit(.key(.up)) }.accessibilityLabel("Previous")
                Button("↓") { onSubmit(.key(.down)) }.accessibilityLabel("Next")
                Spacer(minLength: 0)
                Button("Continue") { onSubmit(.key(.enter)) }
                    .buttonStyle(PillButtonStyle(.primary, style: style))
                    .help("Enter")
            }
            .buttonStyle(PillButtonStyle(.ghost, style: style))
            if let controls = interaction.controls, !controls.isEmpty {
                HStack(spacing: 8) {
                    if controls.contains("left") {
                        Button("←") { onSubmit(.key(.left)) }.accessibilityLabel("Left")
                    }
                    if controls.contains("right") {
                        Button("→") { onSubmit(.key(.right)) }.accessibilityLabel("Right")
                    }
                    if controls.contains("space") {
                        Button("Toggle Selection") { onSubmit(.key(.space)) }.help("Space")
                    }
                    if controls.contains("tab") {
                        Button("Next Page") { onSubmit(.key(.tab)) }.help("Tab")
                    }
                    Spacer(minLength: 0)
                }
                .buttonStyle(PillButtonStyle(.ghost, style: style))
            }
            HStack(spacing: 8) {
                TextField("Type something…", text: $text)
                    .textFieldStyle(.plain)
                    .font(style.body)
                    .padding(8)
                    .background(AppTheme.text.opacity(0.03), in: RoundedRectangle(cornerRadius: MacRadius.medium))
                    .onSubmit(sendText)
                Button("Send", action: sendText)
                    .buttonStyle(PillButtonStyle(.ghost, style: style))
                    .disabled(text.isEmpty)
            }
        }
    }

    private func sendText() {
        guard !text.isEmpty else { return }
        onSubmit(.text(text))
    }
}
