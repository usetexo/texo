import TexoCore
import SwiftUI

///
///
///
enum AttentionInboxPlacement: String, CaseIterable {
    case firstRow
    case aboveList
    case floatingMiddle
    case centeredRow
    case hidden
}

struct AttentionInboxEntry: View, Equatable {
    nonisolated static func == (a: AttentionInboxEntry, b: AttentionInboxEntry) -> Bool {
        a.counts == b.counts && a.elsewhere == b.elsewhere
            && a.centered == b.centered && a.floating == b.floating
    }

    let model: WorkspaceModel
    let counts: InboxCounts
    private var count: Int { counts.total }
    let elsewhere: Int
    var centered = false
    var floating = false
    @State private var showing = false

    var body: some View {
        NativeControlMount(make: { NativeInboxButton(frame: .zero) }) { button in
            button.configure(counts: counts, elsewhere: elsewhere, centered: centered, floating: floating)
            button.toolTip = helpText(count: count, elsewhere: elsewhere)
            button.open = { showing.toggle() }
        }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            AttentionInboxView(model: model) { showing = false }
        }
    }

    private func helpText(count: Int, elsewhere: Int) -> String {
        var parts: [String] = []
        parts.append(count > 0 ? L10n.tr("Waiting in this workspace: %lld (⌘J for next)", count) : "Nothing is waiting on you in this workspace")
        if elsewhere > 0 { parts.append(L10n.tr("Waiting in other workspaces: %lld", elsewhere)) }
        return parts.joined(separator: "；")
    }
}

struct AttentionCountBadge: View {
    let count: Int
    var high = false

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: MacType.micro, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(AppTheme.sidebar)
            .padding(.horizontal, count > 9 ? 3 : 0)
            .frame(minWidth: 13, minHeight: 13)
            .background(Capsule().fill(high ? AppTheme.priorityHigh : AppTheme.stateWaiting))
    }
}

///
///
///
struct AttentionInboxView: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.windowState) private var windowState
    private var window: WindowState { windowState ?? model.activeWindow }
    let dismiss: () -> Void

    static let rowsBeforeScrolling = 8
    static let scrollHeight: CGFloat = 400

    var body: some View {
        let queue = model.attentionQueue(in: window)
        let elsewhere = model.attentionElsewhere(in: window)
        VStack(alignment: .leading, spacing: 0) {
            header(count: queue.count)
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
            if queue.isEmpty {
                Text("Nothing is waiting on you in this workspace")
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.mutedText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, DesignTokens.Space.regular)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    let grouped = AttentionQueue.hasExplicitPriority(in: queue)
                    let sections = grouped ? AttentionQueue.sections(from: queue) : []
                    let rows = VStack(alignment: .leading, spacing: 2) {
                        if grouped {
                            ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                                prioritySectionHeader(section, isFirst: index == 0)
                                ForEach(section.entries) { entry in
                                    rowView(entry, now: context.date)
                                }
                            }
                        } else {
                            ForEach(queue) { entry in
                                rowView(entry, now: context.date)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    if queue.count <= Self.rowsBeforeScrolling {
                        rows
                    } else {
                        ScrollView { rows }.frame(height: Self.scrollHeight)
                    }
                }
            }
            if !elsewhere.isEmpty {
                Rectangle().fill(AppTheme.hairline).frame(height: 1)
                elsewhereSection(elsewhere)
            }
        }
        .frame(width: 320)
        .background(MacShell.glass ? Color.clear : AppTheme.surface)
    }

    private func rowView(_ entry: AttentionEntry, now: Date) -> some View {
        AttentionInboxRow(
            entry: entry, machineLabel: model.remoteLabel(forSession: entry.session),
            now: now,
            selected: model.selectedSessionID(in: window) == entry.id
        ) {
            model.reveal(entry.session)
            dismiss()
        }
    }

    private func prioritySectionHeader(_ section: AttentionPrioritySection, isFirst: Bool) -> some View {
        HStack(spacing: DesignTokens.Space.tight) {
            if section.priority != .none {
                PriorityGlyph(priority: section.priority)
            }
            Text(section.title)
                .font(.system(size: MacType.footnote, weight: .semibold))
                .foregroundStyle(section.priority.inboxTint)
            Text("\(section.entries.count)")
                .font(.system(size: MacType.footnote, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(AppTheme.mutedText)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, isFirst ? 3 : 7)
        .padding(.bottom, 2)
    }

    private func header(count: Int) -> some View {
        HStack(spacing: DesignTokens.Space.small) {
            Text(count > 0 ? L10n.tr("Waiting for me · %lld", count) : "Waiting on Me")
                .font(.system(size: MacType.secondary, weight: .semibold))
                .foregroundStyle(AppTheme.text)
            Text(model.workspaces[model.workspaceID(of: window)]?.name ?? "")
                .font(.system(size: MacType.caption))
                .foregroundStyle(AppTheme.mutedText)
                .lineLimit(1)
            Spacer()
            if count > 0 {
                Text("By Priority · ⌘J")
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.mutedText)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    private func elsewhereSection(_ rows: [(workspace: Workspace, count: Int, high: Bool)]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Other Workspaces")
                .font(.system(size: MacType.footnote, weight: .medium))
                .foregroundStyle(AppTheme.mutedText)
                .padding(.horizontal, 12)
                .padding(.top, DesignTokens.Space.small)
                .padding(.bottom, 2)
            ForEach(rows, id: \.workspace.id) { row in
                AttentionElsewhereRow(name: row.workspace.name, count: row.count, high: row.high) {
                    model.switchTo(workspace: row.workspace.id, in: window)
                    dismiss()
                }
            }
        }
        .padding(.bottom, DesignTokens.Space.tight)
    }
}

struct AttentionElsewhereRow: View {
    let name: String
    let count: Int
    let high: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack")
                    .font(.system(size: MacType.caption, weight: .medium))
                    .foregroundStyle(AppTheme.mutedText)
                    .frame(width: 16)
                Text(name)
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                AttentionCountBadge(count: count, high: high)
                    .accessibilityLabel(high ? L10n.tr("Waiting: %lld, including high priority", count) : L10n.tr("Waiting: %lld", count))
                Image(systemName: "arrow.right")
                    .font(.system(size: MacIcon.small, weight: .semibold))
                    .foregroundStyle(AppTheme.mutedText)
            }
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .padding(.vertical, DesignTokens.Space.tight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: MacRadius.small).fill(hovering ? AppTheme.surfaceHover : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, DesignTokens.Space.small)
        .onHover { hovering = $0 }
        .help(L10n.tr("Switch to “%@”", name))
    }
}

struct AttentionInboxRow: View {
    let entry: AttentionEntry
    let machineLabel: String?
    let now: Date
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                SessionIcon(program: entry.session.brandProgram, kind: entry.session.kind, favicon: nil)
                    .frame(width: 16, height: 16)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: DesignTokens.Space.small) {
                        if entry.priority != .none {
                            AttentionPriorityBadge(priority: entry.priority)
                        }
                        Text(entry.session.displayName)
                            .font(.system(size: MacType.list))
                            .foregroundStyle(
                                entry.seen || entry.priority == .low ? AppTheme.mutedText : AppTheme.text
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if entry.needsTerminal {
                            Text("Terminal")
                                .font(.system(size: MacType.footnote, weight: .medium))
                                .foregroundStyle(AppTheme.mutedText)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: MacRadius.small).fill(AppTheme.surfaceSelected)
                                )
                                .help("This one can only be answered on the terminal side")
                        }
                        Spacer(minLength: 0)
                        if let age = AttentionQueue.age(since: entry.since, now: now) {
                            Text(age)
                                .font(.system(size: MacType.caption))
                                .monospacedDigit()
                                .foregroundStyle(AppTheme.mutedText)
                        }
                    }
                    HStack(spacing: DesignTokens.Space.tight) {
                        Circle().fill(color).frame(width: 6, height: 6)
                        Text(entry.label)
                            .font(.system(size: MacType.caption))
                            .foregroundStyle(AppTheme.mutedText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let machineLabel {
                            Text("· \(machineLabel)")
                                .font(.system(size: MacType.caption))
                                .foregroundStyle(AppTheme.mutedText)
                                .lineLimit(1)
                        }
                    }
                    if let handoff = entry.session.handoff {
                        Text(handoff)
                            .font(.system(size: MacType.caption))
                            .foregroundStyle(AppTheme.mutedText)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .padding(.vertical, DesignTokens.Space.tight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: MacRadius.small)
                    .fill(selected ? AppTheme.surfaceSelected : hovering ? AppTheme.surfaceHover : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, DesignTokens.Space.small)
        .onHover { hovering = $0 }
        .accessibilityLabel(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        var parts = [entry.session.displayName]
        if entry.priority != .none { parts.append(L10n.tr("Priority: %@", entry.priority.label)) }
        parts.append(entry.label)
        if let machineLabel { parts.append(machineLabel) }
        return parts.joined(separator: "，")
    }

    private var color: Color {
        switch entry.kind {
        case .review, .input: AppTheme.stateWaiting
        case .failed: AppTheme.stateFailed
        }
    }
}

struct AttentionPriorityBadge: View {
    let priority: SidebarLayout.Priority
    var count: Int? = nil

    var body: some View {
        if priority != .none {
            let tint = priority.inboxTint
            HStack(spacing: DesignTokens.Space.tight) {
                if count == nil { PriorityGlyph(priority: priority) }
                Text(priority.label + (count.map { $0 > 99 ? "99+" : String($0) } ?? ""))
                    .font(.system(size: MacType.footnote, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .fixedSize()
            .padding(.horizontal, count == nil ? 5 : 2)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: MacRadius.small, style: .continuous).fill(tint.opacity(MacTint.fill)))
            .layoutPriority(1)
            .help(L10n.tr("Priority: %@", priority.label))
        }
    }
}

private extension SidebarLayout.Priority {
    var inboxTint: Color {
        switch self {
        case .high: AppTheme.priorityHigh
        case .normal: AppTheme.priorityNormal
        case .low: AppTheme.priorityLow
        case .none: AppTheme.mutedText
        }
    }
}
