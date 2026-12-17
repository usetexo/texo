import TexoCore
import SwiftUI

/// Sidebar row for an agent's subagent, styled as a sibling of subsession rows
/// under the parent's hierarchy guide lines.
struct SubagentRow: View {
    let task: AgentBackgroundTask

    static func hasSubtitle(for task: AgentBackgroundTask) -> Bool {
        (task.isLive || task.needsReply || task.isFailed) && subtitleText(for: task) != nil
    }

    private static func subtitleText(for task: AgentBackgroundTask) -> String? {
        let summary = task.activitySummary
        guard !summary.isEmpty, summary != "暂无动态" else { return nil }
        return summary
    }

    var body: some View {
        let subtitle = Self.hasSubtitle(for: task) ? Self.subtitleText(for: task) : nil
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: leadingIcon)
                    .font(.system(size: MacType.caption, weight: .medium))
                    .foregroundStyle(statusColor)
                    .frame(width: 16, height: 16)

                Text(task.displayTitle)
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(SidebarRowMetrics.titlePriority)

                Spacer(minLength: 4)

                trailingIndicator
            }
            .frame(height: SidebarRowMetrics.height)

            if let subtitle {
                Text(subtitle)
                    .font(.system(size: MacType.footnote))
                    .foregroundStyle(AppTheme.mutedText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 24)
                    .frame(height: SidebarRowMetrics.metadataHeight, alignment: .topLeading)
            }
        }
        .help(tooltip)
    }

    @ViewBuilder
    private var trailingIndicator: some View {
        if task.isFailed {
            Image(systemName: DesignTokens.State.blocked.symbol).foregroundStyle(statusColor)
        } else if task.needsReply || task.state == "waiting" {
            HStack(spacing: 4) {
                Text(task.statusLabel)
                    .font(.system(size: MacType.footnote))
                    .foregroundStyle(AppTheme.stateWaiting)
                    .lineLimit(1)
                Circle()
                    .fill(AppTheme.stateWaiting)
                    .frame(width: 6, height: 6)
            }
        } else if task.state == "running" || task.state == "starting" {
            HStack(spacing: 4) {
                Text(task.statusLabel)
                    .font(.system(size: MacType.footnote))
                    .foregroundStyle(AppTheme.mutedText)
                    .lineLimit(1)
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
            }
        } else if task.state == "completed" {
            Image(systemName: DesignTokens.State.passed.symbol)
                .font(.system(size: MacType.caption))
                .foregroundStyle(statusColor)
        } else if task.isInterrupted || task.state == "stopped" {
            Image(systemName: DesignTokens.State.paused.symbol)
                .font(.system(size: MacType.caption))
                .foregroundStyle(AppTheme.mutedText)
        } else {
            Text(task.statusLabel)
                .font(.system(size: MacType.footnote))
                .foregroundStyle(AppTheme.mutedText)
                .lineLimit(1)
        }
    }

    private var leadingIcon: String {
        task.displayState?.symbol ?? "arrow.triangle.branch"
    }

    private var statusColor: Color { AppTheme.subagentInk(task) }

    private var titleColor: Color {
        if task.isFailed || task.needsReply || task.state == "waiting" { return statusColor }
        if task.state == "completed" || task.state == "stopped" || task.isInterrupted {
            return AppTheme.mutedText
        }
        return AppTheme.text
    }

    private var tooltip: String {
        var lines = ["\(task.displayTitle)（\(task.statusLabel)）"]
        let summary = task.activitySummary
        if !summary.isEmpty, summary != "暂无动态" {
            lines.append(summary)
        }
        return lines.joined(separator: "\n")
    }
}
