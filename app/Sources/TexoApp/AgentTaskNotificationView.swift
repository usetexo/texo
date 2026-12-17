import SwiftUI
import TexoCore

/// Renders the complete immutable ViewModel projection without disclosure state.
struct AgentTaskNotificationView: View {
    static let maximumWidth: CGFloat = 420

    let notification: TranscriptRowSnapshot.Notification
    let style: AgentPaneStyle

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            HStack(spacing: DesignTokens.Space.small) {
                Image(systemName: "bell")
                    .font(.system(size: MacType.caption, weight: .medium))
                    .accessibilityHidden(true)
                AgentPlainText(text: notification.title, typeface: style.typeface, size: 11, weight: .medium)
            }
            .foregroundStyle(style.muted)

            AgentPlainText(text: notification.summary, typeface: style.typeface, size: 12)
                .foregroundStyle(style.foreground.opacity(0.85))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, DesignTokens.Space.small)
        .frame(maxWidth: Self.maximumWidth, alignment: .leading)
        .background(style.messageSurface,
                    in: RoundedRectangle(cornerRadius: MacRadius.medium))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(notification.accessibilityLabel)
    }
}
