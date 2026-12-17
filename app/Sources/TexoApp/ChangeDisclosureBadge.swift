import TexoCore
import SwiftUI

///
struct ChangeDisclosureBadge: View {
    let total: Int
    let pending: Int
    let expanded: Bool
    let toggle: () -> Void
    var incomplete = false
    var detail: String? = nil
    var unmanaged = 0

    var body: some View {
        if total > 0 || incomplete {
            Button(action: toggle) {
                HStack(spacing: DesignTokens.Space.tight) {
                    if pending > 0 {
                        Text("\(pending)").font(.system(size: MacType.footnote, weight: .medium).monospacedDigit())
                    } else if total > 0 {
                        Image(systemName: "checkmark").font(.system(size: MacIcon.micro, weight: .semibold))
                    } else {
                        Text("~").font(.system(size: MacType.footnote, weight: .medium))
                    }
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: AppTheme.IconSize.micro, weight: .semibold))
                        .frame(width: 7)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(expanded ? AppTheme.text : AppTheme.mutedText)
                .padding(.horizontal, DesignTokens.Space.tight)
                .frame(height: SidebarRowMetrics.badgeHeight)
                .background(RoundedRectangle(cornerRadius: CGFloat(DesignTokens.Radius.small))
                    .fill(AppTheme.accent.opacity(expanded ? 0.26 : 0.16)))
                .frame(height: SidebarRowMetrics.height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(expanded ? L10n.tr("Collapse file changes") : L10n.tr("Expand file changes"))
            .accessibilityValue(accessibilityValue)
        }
    }

    var help: String {
        Self.help(total: total, pending: pending, unmanaged: unmanaged, expanded: expanded, detail: detail)
    }

    static func help(total: Int, pending: Int, unmanaged: Int, expanded: Bool, detail: String?) -> String {
        var text: String
        if expanded { text = L10n.tr("Collapse file changes") }
        else if total == 0 { text = L10n.tr("Expand file history details") }
        else if pending == 0 { text = L10n.tr("All %lld changed files were committed or reverted. Expand to see them.", total) }
        else {
            text = L10n.tr("Uncommitted files: %lld", pending)
            if unmanaged > 0 { text += L10n.tr(" (%lld outside a Git repository)", unmanaged) }
            if pending < total { text += L10n.tr(", committed or reverted: %lld", total - pending) }
            text += L10n.tr(" · Expand to see files")
        }
        return detail.map { text + "\n" + $0 } ?? text
    }

    private var accessibilityValue: String {
        let state = L10n.tr(expanded ? "Expanded" : "Collapsed")
        let summary = pending > 0 ? L10n.tr("Uncommitted: %lld of %lld changed files, %@", pending, total, state)
            : (total > 0 ? L10n.tr("Changed files: %lld, all committed, %@", total, state) : L10n.tr("No file changes recorded, %@", state))
        return incomplete ? summary + L10n.tr(", incomplete file history") : summary
    }
}

struct DocumentDisclosureBadge: View {
    let count: Int
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        if count > 0 {
            Button(action: toggle) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: AppTheme.IconSize.mini, weight: .bold))
                .foregroundStyle(expanded ? AppTheme.text : AppTheme.mutedText)
                .frame(width: 13, height: SidebarRowMetrics.height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? L10n.tr("Collapse %lld subsessions or files", count) : L10n.tr("Expand %lld subsessions or files", count))
            .accessibilityLabel(expanded ? L10n.tr("Collapse subsessions and files") : L10n.tr("Expand subsessions and files"))
            .accessibilityValue(L10n.tr("%lld total, %@", count, expanded ? L10n.tr("Expanded") : L10n.tr("Collapsed")))
        }
    }
}
