import TexoCore
import SwiftUI

struct AgentSubtasksView: View {
    let batch: AgentSubtasks
    let expanded: Bool
    let expandedTasks: Set<Int>
    let expandedInstructions: Set<Int>
    let style: AgentPaneStyle
    let visualizationRemote: String?
    let imageDirectory: String?
    var detailsState: AgentMarkdownDetailsState? = nil
    var detailsPrefix = "subtasks"
    let toggle: () -> Void
    let toggleTask: (Int) -> Void
    let toggleInstructions: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            Button(action: toggle) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "person.2").foregroundStyle(style.muted)
                        .padding(.top, 2)
                    Text(batch.tasks.count == 1 ? L10n.tr("Subsession · %@", batch.tasks[0].title) : "Subsession")
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Text(MetricTypography.label(batch.tasks.count == 1 ? batch.tasks[0].status.label : batch.summary,
                                                size: style.smallSize, weight: .medium))
                        .foregroundStyle(style.muted)
                        .multilineTextAlignment(.trailing)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: MacType.footnote, weight: .medium)).foregroundStyle(style.muted)
                        .padding(.top, 2)
                }
                .font(style.small.weight(.medium)).foregroundStyle(style.foreground)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .help(expanded ? "Collapse Subsession" : "Expand Subsession Result")

            if expanded {
                ForEach(batch.tasks) { task in
                    if batch.tasks.count > 1 {
                        Button { toggleTask(task.id) } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: expandedTasks.contains(task.id) ? "chevron.down" : "chevron.right")
                                    .font(.system(size: MacIcon.small, weight: .medium)).padding(.top, 2)
                                Text(task.title).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                                Text(task.status.label).foregroundStyle(style.muted).fixedSize()
                            }
                            .font(style.small).foregroundStyle(style.foreground).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(expandedTasks.contains(task.id) ? "Expanded" : "Collapsed")
                    }
                    if batch.tasks.count == 1 || expandedTasks.contains(task.id) {
                        taskBody(task)
                            .padding(.leading, batch.tasks.count > 1 ? DesignTokens.Space.regular : 0)
                    } else if let failure = task.failureSummary {
                        failureLine(failure).padding(.leading, DesignTokens.Space.regular)
                    }
                }
            } else if let failure = batch.tasks.first(where: { $0.status == .failed })?.failureSummary {
                failureLine(failure)
            }
        }
        .padding(DesignTokens.Space.treeIndent)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.card, in: RoundedRectangle(cornerRadius: style.radius))
        .overlay(RoundedRectangle(cornerRadius: style.radius).strokeBorder(style.border))
    }

    private func failureLine(_ text: String) -> some View {
        Text(text).font(style.small).foregroundStyle(style.muted).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func taskBody(_ task: AgentSubtasks.Task) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !task.result.isEmpty {
                AgentMarkdownView(text: task.result, bodySize: style.smallSize, lineSpacing: 4,
                                  blockSpacing: 8, itemSpacing: 3, foreground: style.foreground,
                                  strongWeight: style.strongWeight, typeface: style.typeface,
                                  strongForeground: style.strongForeground,
                                  visualizationRemote: visualizationRemote, imageDirectory: imageDirectory,
                                  detailsState: detailsState, detailsPrefix: detailsPrefix + "/subtask-\(task.id)")
            } else {
                Text(L10n.tr(task.status == .running ? "Running subsession…"
                     : task.status == .completed ? "Subsession finished without returning a message."
                     : task.status == .interrupted ? "Subsession stopped without returning a result." : "No result yet."))
                    .font(style.small).foregroundStyle(style.muted)
            }
            if !task.prompt.isEmpty {
                Button { toggleInstructions(task.id) } label: {
                    Label("Task Description", systemImage: expandedInstructions.contains(task.id) ? "chevron.down" : "chevron.right")
                        .font(style.small).foregroundStyle(style.muted).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expandedInstructions.contains(task.id) ? "Expanded" : "Collapsed")
                if expandedInstructions.contains(task.id) {
                    AgentPlainText(text: task.prompt, typeface: style.typeface, size: style.smallSize)
                        .lineSpacing(4).foregroundStyle(style.muted).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}
