import TexoCore
import SwiftUI

struct TerminalUsageCard: View {
    let usage: TerminalUsage
    let interaction: AgentTerminalInteraction
    let style: AgentPaneStyle
    let onSubmit: (AgentTerminalAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Claude Usage", systemImage: "chart.bar")
                    .font(style.font(12, .medium)).foregroundStyle(style.foreground)
                Spacer(minLength: 0)
                Text("Used").font(style.tiny).foregroundStyle(style.muted)
            }
            if !usage.windows.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Space.treeIndent) {
                    ForEach(Array(usage.windows.enumerated()), id: \.offset) { _, window in
                        quota(window)
                    }
                }
            }
            let metrics = usage.summary.filter { !$0.label.hasPrefix("Prompt cache") }
            if !metrics.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], alignment: .leading, spacing: 12) {
                    ForEach(Array(metrics.enumerated()), id: \.offset) { _, detail in
                        VStack(alignment: .leading, spacing: DesignTokens.Space.tight) {
                            Text(label(detail.label)).font(style.tiny).foregroundStyle(style.muted)
                            Text(detail.value).font(style.font(detail.label == "Total cost" ? 20 : 14, .medium))
                                .monospacedDigit().foregroundStyle(style.foreground)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(DesignTokens.Space.treeIndent)
                        .background(style.card, in: RoundedRectangle(cornerRadius: MacRadius.medium))
                    }
                }
            }
            if !usage.models.isEmpty || usage.summary.contains(where: { $0.label.hasPrefix("Prompt cache") }) {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(usage.models.enumerated()), id: \.offset) { _, model in
                            modelUsage(model)
                        }
                        ForEach(usage.summary.filter { $0.label.hasPrefix("Prompt cache") }, id: \.label) { detail in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(L10n.tr("Prompt cache")).font(style.small).foregroundStyle(style.foreground)
                                Text(detail.value).font(style.tiny).foregroundStyle(style.muted)
                                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.top, DesignTokens.Space.small)
                } label: {
                    Text("Model and Cache Details").font(style.small).foregroundStyle(style.muted)
                }
            }
            ForEach(Array(usage.notes.enumerated()), id: \.offset) { _, note in
                Text(note).font(style.small).foregroundStyle(style.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            DisclosureGroup {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: interaction.screen)
                        .font(.system(size: MacType.caption, design: .monospaced)).foregroundStyle(style.muted)
                        .textSelection(.enabled).fixedSize(horizontal: true, vertical: true).padding(DesignTokens.Space.treeIndent)
                }
                .frame(height: 220)
                .background(style.inset, in: RoundedRectangle(cornerRadius: MacRadius.medium))
                .padding(.top, DesignTokens.Space.tight)
            } label: {
                Text("View Raw Terminal Output").font(style.tiny).foregroundStyle(style.muted)
            }
            HStack(spacing: 8) {
                if interaction.controls?.contains("left") == true {
                    Button { onSubmit(.key(.left)) } label: { Label(L10n.tr("Previous page"), systemImage: "chevron.left") }
                }
                if interaction.controls?.contains("right") == true {
                    Button { onSubmit(.key(.right)) } label: { Label("Next Page", systemImage: "chevron.right") }
                } else if interaction.controls?.contains("tab") == true {
                    Button("Next Page") { onSubmit(.key(.tab)) }
                }
                Spacer(minLength: 0)
                Button("Close") { onSubmit(.key(.escape)) }
                    .buttonStyle(PillButtonStyle(.primary, style: style)).help("Esc")
            }
            .buttonStyle(PillButtonStyle(.ghost, style: style))
        }
    }

    private func quota(_ window: TerminalUsage.Window) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            HStack(alignment: .firstTextBaseline) {
                Text(label(window.label)).font(style.small).foregroundStyle(style.foreground)
                Spacer(minLength: 8)
                if let percent = window.percent {
                    Text("\(percent.formatted(.number.precision(.fractionLength(0...1))))%")
                        .font(style.font(16, .medium)).monospacedDigit().foregroundStyle(style.foreground)
                }
            }
            if let percent = window.percent {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(style.border)
                        Capsule().fill(percent >= 95 ? AppTheme.stateFailed : percent >= 80 ? AppTheme.stateWaiting : style.primary)
                            .frame(width: proxy.size.width * percent / 100)
                    }
                }
                .frame(height: 6).accessibilityHidden(true)
            }
            ForEach(Array(window.details.enumerated()), id: \.offset) { _, detail in
                Text(detail).font(style.tiny).foregroundStyle(style.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func modelUsage(_ model: TerminalUsage.Model) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.name).font(style.small).foregroundStyle(style.foreground)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let cost = model.cost { Text(cost).font(style.small).foregroundStyle(style.foreground).monospacedDigit() }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 85), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(Array(model.tokens.enumerated()), id: \.offset) { _, token in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label(token.label)).font(style.tiny).foregroundStyle(style.muted)
                        Text(token.value).font(style.small).foregroundStyle(style.foreground).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if let details = model.details {
                Text(details).font(style.tiny).foregroundStyle(style.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }

    private func label(_ raw: String) -> String {
        switch raw {
        case "Total cost": "Session Cost"
        case "Total duration (API)": "API Time"
        case "Total duration (wall)": "Session Duration"
        case "Total code changes": "Code Changes"
        case "Current session": "Current Period"
        case "Current week (all models)": "This Week · All Models"
        case "Current week (Sonnet only)": "This Week · Sonnet"
        case "Extra usage": "Extra Usage"
        case "input": "Input"
        case "output": "Output"
        case "cache read": "Cache Read"
        case "cache write": "Cache Write"
        default: raw
        }
    }
}
