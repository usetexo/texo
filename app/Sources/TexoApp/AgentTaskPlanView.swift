import TexoCore
import SwiftUI

struct AgentTaskPlanView: View {
    let plan: AgentTaskPlan
    let expanded: Bool
    let style: AgentPaneStyle
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            Button(action: toggle) {
                HStack(spacing: 8) {
                    Image(systemName: plan.isComplete ? "checkmark.circle" : "checklist")
                    Text(L10n.tr(plan.isComplete ? "Task Completed" : "Task Progress"))
                    Text("\(plan.completedCount)/\(plan.steps.count)").monospacedDigit()
                        .foregroundStyle(style.muted)
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: MacType.footnote, weight: .medium)).foregroundStyle(style.muted)
                }
                .font(style.small.weight(.medium))
                .foregroundStyle(style.foreground)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("%@ · %lld of %lld complete", plan.isComplete ? L10n.tr("Task completed") : L10n.tr("Task progress"), plan.completedCount, plan.steps.count))
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .help(expanded ? "Collapse Task List" : "Expand Task List")

            if expanded {
                if let explanation = plan.explanation {
                    AgentPlainText(text: explanation, typeface: style.typeface, size: style.smallSize)
                        .foregroundStyle(style.muted).textSelection(.enabled)
                }
                ForEach(Array(plan.steps.enumerated()), id: \.offset) { _, step in
                    stepRow(step)
                }
            } else if let current = plan.current {
                stepRow(current)
            } else if !plan.isComplete, let next = plan.steps.first(where: { $0.status == .pending }) {
                stepRow(next)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.messageSurface, in: RoundedRectangle(cornerRadius: style.radius))
        .overlay(RoundedRectangle(cornerRadius: style.radius).strokeBorder(style.muted.opacity(0.15)))
    }

    private func stepRow(_ step: AgentTaskPlan.Step) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Space.small) {
            Image(systemName: step.status == .completed ? "checkmark.circle.fill"
                  : step.status == .inProgress ? "circle.inset.filled" : "circle")
                .font(.system(size: style.smallSize))
                .foregroundStyle(step.status == .inProgress ? AppTheme.stateBusy : style.muted)
                .frame(width: 15).padding(.top, 2)
                .accessibilityLabel(step.status == .completed ? "Completed" : step.status == .inProgress ? "In Progress" : "To-dos")
            AgentPlainText(text: step.step, typeface: style.typeface, size: style.smallSize)
                .foregroundStyle(step.status == .completed ? style.muted : style.foreground)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if step.status == .inProgress {
                Text("In Progress").font(.system(size: max(10, style.smallSize - 1)))
                    .foregroundStyle(AppTheme.stateBusy).fixedSize()
            }
        }
    }
}
