import SwiftUI
import TexoCore

/// A native pre-launch decision. All content is supplied by the session model;
/// this view never reads configuration or interprets terminal output.
struct AgentWorkspaceTrustCard: View {
    struct Style {
        let foreground: Color
        let muted: Color
        let buttonText: Color
        let buttonFill: Color
        let body: Font
        let caption: Font
    }

    let path: String
    let connected: Bool
    var processOnly: Bool = false
    var confirming: Bool = false
    var agentLabel: String = "Claude"
    let style: Style
    let decide: (String) -> Void

    private var pathText: some View {
        Text(verbatim: path)
            .font(.system(size: MacType.secondary, design: .monospaced))
            .foregroundStyle(style.foreground)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Trust This Folder?", systemImage: "folder.badge.questionmark")
                .font(style.body.weight(.medium))
                .foregroundStyle(style.foreground)
            pathText.lineLimit(5).hidden().accessibilityHidden(true)
                .overlay(alignment: .topLeading) {
                    ScrollView(.vertical) { pathText.textSelection(.enabled) }
                        .scrollBounceBehavior(.basedOnSize)
                        .accessibilityIdentifier("workspace-trust-path")
                }
            Text(processOnly
                 ? L10n.tr("If you confirm, %@ will load project settings, hooks, and MCP configuration from this directory for this conversation using existing permissions. Trust applies only to the current %@ process.", agentLabel, agentLabel)
                 : L10n.tr("%@ will load project settings, hooks, and MCP configuration from this directory and use its existing permissions to read and write files and run commands. Only trust projects from sources you know.", agentLabel))
                .font(style.caption)
                .foregroundStyle(style.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: DesignTokens.Space.small) {
                Spacer(minLength: 0)
                Button("Cancel Launch") { decide("deny") }
                    .buttonStyle(.plain)
                    .foregroundStyle(style.muted)
                    .padding(.horizontal, 8).frame(height: 30)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("workspace-trust-cancel")
                Button { decide("allow_once") } label: {
                    ZStack {
                        Text("Trust This Folder and Continue").hidden().accessibilityHidden(true)
                        Text(L10n.tr(confirming ? "Confirming…" : "Trust This Folder and Continue"))
                    }
                }
                    .buttonStyle(.plain)
                    .foregroundStyle(style.buttonText)
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(style.buttonFill, in: RoundedRectangle(cornerRadius: MacRadius.medium))
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("workspace-trust-approve")
                    .disabled(confirming)
            }
            .font(style.caption.weight(.medium))
            .disabled(!connected)
            .opacity(connected ? 1 : 0.4)
        }
        .accessibilityIdentifier("workspace-trust-card")
    }
}
