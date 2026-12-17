import TexoCore
import SwiftUI

/// A small overview anchored to the composer. Long prompts and control forms only
/// appear after selecting a worker; disconnected snapshots remain readable.
struct AgentBackgroundTasksPopover: View {
    let tasks: [AgentBackgroundTask]
    let cwd: String?
    let canControl: Bool
    @ObservedObject var model: AgentBackgroundTasksViewModel
    let control: (AgentBackgroundTaskAction) -> Bool
    var canStopReadOnly: Bool = false
    var stopReadOnlyTask: ((String) -> Bool)? = nil
    var style: AgentPaneStyle = .current

    var body: some View {
        Group {
            if let task = tasks.first(where: { $0.id == model.selectedTaskID }) {
                detail(task)
            } else {
                overview
            }
        }
        .font(style.small)
        .foregroundStyle(style.foreground)
        .frame(width: 440)
        .onChange(of: tasks.map(\.id)) { _, _ in
            model.reconcile(tasks)
        }
    }

    private var overview: some View {
        let ordered = AgentBackgroundTask.ordered(tasks)
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                HStack {
                    Text("Subsession").font(style.font(14, .semibold))
                    Text("\(tasks.count)").foregroundStyle(style.muted)
                    Spacer()
                    if let summary = AgentBackgroundTask.attentionSummary(tasks) {
                        Label(summary, systemImage: "exclamationmark.circle")
                            .font(style.tiny).foregroundStyle(AppTheme.stateWaiting)
                    }
                }
                if let cwd {
                    Text((cwd as NSString).lastPathComponent)
                        .font(style.tiny).foregroundStyle(style.muted).lineLimit(1).help(cwd)
                }
            }
            .padding(16)
            Divider()
            if tasks.isEmpty {
                Text("No subsessions")
                    .foregroundStyle(style.muted)
                    .frame(maxWidth: .infinity).padding(.vertical, 28)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(ordered) { task in
                            taskRow(task)
                            if task.id != ordered.last?.id {
                                Divider().padding(.horizontal, 16)
                            }
                        }
                    }
                }
                .frame(height: min(CGFloat(tasks.count) * 66, 330))
                .scrollBounceBehavior(.basedOnSize)
            }
            Divider()
            if !model.unresolved.isEmpty {
                DisclosureGroup(L10n.tr("Pending controls: %lld", model.unresolved.count)) {
                    ForEach(model.unresolved){record in Button(L10n.tr("Check %@", record.id)){_ = control(.query(record.request))}.disabled(!canControl)}
                }.font(style.tiny).padding(.horizontal,16).padding(.vertical,8)
            }
            if !model.recovery.isEmpty {
                DisclosureGroup("Original Control and Kept Draft") {
                    ScrollView {
                        VStack(alignment:.leading,spacing:12) {
                            ForEach(model.recovery){saved in
                                VStack(alignment:.leading,spacing:4) {
                                    Text(saved.record.id).textSelection(.enabled)
                                    Text(L10n.tr(saved.record.phase=="rejected" ? "Control didn't take effect":"Result unconfirmed")).foregroundStyle(style.muted)
                                    if let draft=saved.draft {Text(draft).textSelection(.enabled)}
                                }.frame(maxWidth:.infinity,alignment:.leading)
                            }
                        }
                    }.frame(maxHeight:120)
                }.font(style.tiny).padding(.horizontal,16).padding(.vertical,8)
            }
            Label("Select a subsession for details", systemImage: "info.circle")
                .font(style.tiny).foregroundStyle(style.muted)
                .help("View subsession status, recent activity, and the original prompt. Unconfirmed means the latest state hasn't arrived.")
                .padding(.horizontal, 16).padding(.vertical, DesignTokens.Space.small)
        }
    }

    private func taskRow(_ task: AgentBackgroundTask) -> some View {
        Button { model.selectedTaskID = task.id } label: {
            HStack(spacing: DesignTokens.Space.small) {
                VStack(alignment: .leading, spacing: DesignTokens.Space.tight) {
                    HStack(spacing: DesignTokens.Space.small) {
                        Text(task.displayTitle).font(style.font(13, .medium))
                            .lineLimit(1).help(task.displayTitle)
                        Spacer(minLength: 0)
                        status(task).fixedSize()
                    }
                    Text(task.activitySummary)
                        .font(style.tiny).foregroundStyle(style.muted)
                        .lineLimit(1).help(task.activitySummary)
                }
                Image(systemName: "chevron.right").font(.system(size: MacType.footnote))
                    .foregroundStyle(style.muted)
            }
            .frame(maxWidth: .infinity, minHeight: 65, alignment: .leading)
            .padding(.horizontal, 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(style)
        .accessibilityIdentifier("background-task-\(task.id)")
    }

    private func detail(_ task: AgentBackgroundTask) -> some View {
        let target=model.targets[task.id]
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Button { model.selectedTaskID = nil } label: {
                    Label("All Subsessions", systemImage: "chevron.left")
                        .font(style.small).foregroundStyle(style.muted)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("background-tasks-back")
                HStack(alignment: .top, spacing: 12) {
                    Text(task.displayTitle).font(style.font(14, .medium)).lineLimit(2)
                    Spacer(minLength: 0)
                    status(task).fixedSize()
                }
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if task.needsReply {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(task.statusLabel, systemImage: "exclamationmark.circle")
                                .foregroundStyle(AppTheme.stateWaiting)
                            Text(L10n.tr(task.displayRequestSummary ?? "Waiting for Input")).textSelection(.enabled)
                            if task.showsApprovalControls,let target {
                                HStack {
                                    Button("Approve Once") {
                                        _ = control(.approve(target))
                                    }
                                    Button("Decline") {
                                        _ = control(.deny(target))
                                    }
                                }
                                .disabled(!canControl || model.blocked(task))
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                        Text("Recent Activity").font(style.tiny).foregroundStyle(style.muted)
                        Text(L10n.tr(task.detailMessage.isEmpty ? "No activity yet" : task.detailMessage))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    DisclosureGroup("Original Prompt and Identifiers") {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(L10n.tr(task.prompt.isEmpty ? "No prompt provided" : task.prompt))
                            Text("\(task.statusLabel) · \(task.id)").font(.system(size: MacType.caption, design: .monospaced))
                                .foregroundStyle(style.muted)
                        }
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                    }
                    .font(style.tiny)
                }
                .padding(16)
            }
            .frame(height: 240)
            .scrollBounceBehavior(.basedOnSize)
            if !task.supportsControl || target==nil {
                Divider()
                HStack(spacing: 8) {
                    Text("Status syncs from the provider; send further instructions in the main conversation")
                        .font(style.tiny).foregroundStyle(style.muted)
                    Spacer(minLength: 0)
                    if task.supportsStopOnly, let stopReadOnlyTask {
                        Button("Stop") { _ = stopReadOnlyTask(task.id) }
                            .disabled(!canStopReadOnly)
                    }
                }
                .padding(16)
            } else if task.isLive,let target {
                Divider()
                controls(task,target:target).padding(16)
            }
        }
        .id(task.id)
    }

    private func controls(_ task: AgentBackgroundTask,target:AgentTaskControlTarget) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !canControl {
                Text("Reply to or stop the subsession once the connection returns").font(style.tiny).foregroundStyle(style.muted)
            }
            HStack(spacing: 8) {
                TextField(task.replyPlaceholder, text: Binding(
                    get: { model.drafts[task.id] ?? "" }, set: { value in model.setDraft(value,target:target) }
                ))
                .textFieldStyle(.roundedBorder)
                Button("Send") { send(to: task,target:target) }
                    .disabled((model.drafts[task.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || task.requestID != nil && (!["approval_required","user_input_required"].contains(task.requestKind ?? "") || (task.requestSequence ?? 0)==0))
                Button("Stop") {_ = control(.stop(target))}
            }
            .disabled(!canControl || model.blocked(task))
            HStack {
                Text(L10n.tr(model.latest[task.id].map {r in r.phase=="confirmed" ? "Original input confirmed" : r.phase=="admitted" ? "Accepted; waiting for original input confirmation" : r.phase=="rejected" ? "Control didn't take effect; draft kept" : r.phase=="unknown" ? "Result unconfirmed; verify the original request only" : "Waiting for the runtime to accept"} ?? " "))
                    .font(style.tiny).foregroundStyle(style.muted)
                Spacer(minLength:0)
                if let record=model.latest[task.id],record.unresolved {Button("Verify Original Request"){_ = control(.query(record.request))}.disabled(!canControl)}
            }.frame(minHeight:18)
            if let record=model.latest[task.id],let original=record.originalDraft,record.phase=="rejected" || record.phase=="unknown" {
                DisclosureGroup("Original Request and Draft") {Text(original).textSelection(.enabled);Text(record.id).font(style.tiny).textSelection(.enabled)}.font(style.tiny)
            }
            if !model.journalReady {Button("Verify Original Log"){model.retryJournal()}}
        }
    }

    private func send(to task: AgentBackgroundTask,target:AgentTaskControlTarget) {
        guard canControl else { return }
        _ = control(.send(target,model.drafts[task.id] ?? ""))
    }

    private func status(_ task: AgentBackgroundTask) -> some View {
        Label(task.statusLabel, systemImage: statusIcon(task))
            .font(style.tiny)
            .foregroundStyle(task.needsReply || task.state == "waiting" || task.isInterrupted || task.isFailed || task.isPartial
                             ? AppTheme.stateWaiting : task.state == "running" || task.state == "starting"
                             ? AppTheme.stateBusy : style.muted)
    }

    private func statusIcon(_ task: AgentBackgroundTask) -> String {
        if task.needsReply || task.isInterrupted { return "exclamationmark.circle" }
        if task.isFailed { return "xmark.circle" }
        if task.isPartial { return "clock" }
        switch task.state {
        case "running", "starting": return "arrow.triangle.2.circlepath"
        case "waiting": return "clock"
        case "idle": return "pause.circle"
        case "stopped": return "stop.circle"
        case "completed": return "checkmark.circle"
        case "failed": return "xmark.circle"
        default: return "questionmark.circle"
        }
    }
}
