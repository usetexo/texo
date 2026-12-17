import SwiftUI
import TexoCore

struct AgentMarkdownDetailsView: View {
    let value: AgentMarkdownDetails
    let parent: AgentMarkdownView
    let state: AgentMarkdownDetailsState
    let key: String
    @Environment(\.transcriptLayout) private var layout

    var body: some View {
        let open = state.value(key, default: value.defaultExpanded)
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            Button {
                layout?.preserveReadingPosition()
                state.set(!open, for: key)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.small) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: MacType.footnote, weight: .semibold))
                    Text(AgentMarkdown.inline(value.summary))
                        .font(parent.typeface.font(size: parent.bodySize))
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(parent.foreground)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(AgentMarkdown.inline(value.summary)))
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("markdown-details-summary")
            if open {
                AgentMarkdownView(
                    text: value.body, bodySize: parent.bodySize, lineSpacing: parent.lineSpacing,
                    blockSpacing: parent.blockSpacing, itemSpacing: parent.itemSpacing,
                    foreground: parent.foreground, strongWeight: parent.strongWeight,
                    typeface: parent.typeface, strongForeground: parent.strongForeground,
                    visualizationRemote: parent.visualizationRemote,
                    imageDirectory: parent.imageDirectory, detailsState: state, detailsPrefix: key)
                    .padding(.leading, 16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
