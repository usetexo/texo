import TexoCore
import SwiftUI

/// Consumes the immutable projection shared by live events and history replay.
struct AgentTeamMessageView: View {
    let message: AgentTeamMessage
    let style: AgentPaneStyle
    var remote: String? = nil
    var imageDirectory: String? = nil
    var detailsState: AgentMarkdownDetailsState? = nil
    var detailsPrefix = "team"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.small) {
                Image(systemName: "person.2").accessibilityHidden(true)
                Text("Team Message").font(style.small.weight(.medium))
                Text("· " + message.kind).font(style.small)
                Spacer(minLength: 4)
                if let status = message.status {
                    Text(status).font(style.tiny.weight(.medium))
                        .foregroundStyle(message.isFailure ? style.attention : style.foreground)
                        .padding(.horizontal, DesignTokens.Space.small).padding(.vertical, 2)
                        .background(style.messageSurface, in: Capsule())
                }
            }
            .foregroundStyle(style.muted)
            AgentPlainText(text: message.source, typeface: style.typeface, size: style.tinySize)
                .foregroundStyle(style.muted).textSelection(.enabled)
            markdown(message.body, prefix: "/body")
            AgentPlainText(text: AgentTeamMessage.provenance + (message.needsReview ? L10n.tr(" · Result unverified") : ""),
                           typeface: style.typeface, size: style.tinySize)
                .foregroundStyle(style.muted)
            markdown(message.details, prefix: "/record")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.card, in: RoundedRectangle(cornerRadius: style.radius))
        .overlay(RoundedRectangle(cornerRadius: style.radius).strokeBorder(style.border))
    }

    private func markdown(_ text: String, prefix: String) -> some View {
        AgentMarkdownView(text: text, bodySize: style.smallSize, lineSpacing: 4,
                          blockSpacing: 8, itemSpacing: 3, foreground: style.foreground,
                          strongWeight: style.strongWeight, typeface: style.typeface,
                          strongForeground: style.strongForeground, visualizationRemote: remote,
                          imageDirectory: imageDirectory, detailsState: detailsState,
                          detailsPrefix: detailsPrefix + prefix)
    }
}
