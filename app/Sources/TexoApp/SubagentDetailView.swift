import AppKit
import TexoCore
import SwiftUI

/// Full-pane inspector for a subagent opened from the sidebar tree.
/// Renders live Antigravity `transcript.jsonl` steps when available locally,
/// and falls back cleanly to the runtime's background-task snapshot for other providers.
struct SubagentDetailView: View {
    let task: AgentBackgroundTask
    let parentTitle: String
    let isLocalSession: Bool
    let onBack: () -> Void

    @State private var transcript: AntigravitySubagentTranscript?
    @State private var promptExpanded = false
    @State private var copiedID = false
    @State private var expandedThinking: Set<Int> = []
    @State private var expandedToolOutputs: Set<Int> = []

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
            content
        }
        .background(AppTheme.canvas)
        .task(id: pollIdentity) {
            await pollTranscript()
        }
        .onChange(of: task.id) { _, _ in
            transcript = nil
            promptExpanded = false
            expandedThinking = []
            expandedToolOutputs = []
        }
    }

    private var pollIdentity: String {
        "\(task.id)|\(isLocalSession)|\(task.state)|\(task.lastMessage.count)"
    }

    private var header: some View {
        HStack(spacing: DesignTokens.Space.small) {
            Button(action: onBack) {
                HStack(spacing: DesignTokens.Space.tight) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: MacType.caption, weight: .semibold))
                    Text("Back to Parent Session")
                        .font(.system(size: MacType.secondary, weight: .medium))
                }
                .foregroundStyle(AppTheme.mutedText)
                .padding(.horizontal, 8)
                .padding(.vertical, DesignTokens.Space.tight)
                .background(
                    RoundedRectangle(cornerRadius: MacRadius.medium)
                        .fill(AppTheme.surfaceHover.opacity(0.65))
                )
            }
            .buttonStyle(.plain)
            .help(L10n.tr("Return to %@ (⌘1)", parentTitle))

            Divider().frame(height: 16)

            Image(systemName: "sparkles")
                .font(.system(size: MacType.secondary, weight: .medium))
                .foregroundStyle(statusColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(task.displayTitle)
                    .font(.system(size: MacType.list, weight: .semibold))
                    .foregroundStyle(AppTheme.text)
                    .lineLimit(1)
                Text(L10n.tr("Subsession · From %@", parentTitle))
                    .font(.system(size: MacType.footnote))
                    .foregroundStyle(AppTheme.mutedText)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            statusBadge

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(task.id, forType: .string)
                copiedID = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedID = false
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: copiedID ? "checkmark" : "doc.on.doc")
                        .font(.system(size: MacType.footnote))
                    Text(shortID)
                        .font(.system(size: MacType.footnote, design: .monospaced))
                }
                .foregroundStyle(AppTheme.mutedText)
                .padding(.horizontal, DesignTokens.Space.small)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: MacRadius.small)
                        .strokeBorder(AppTheme.hairline, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(L10n.tr("Copy subsession ID: %@", task.id))
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
    }

    private var statusBadge: some View {
        HStack(spacing: DesignTokens.Space.tight) {
            if task.state == "running" || task.state == "starting" {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
            } else {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
            }
            Text(task.statusLabel)
                .font(.system(size: MacType.caption, weight: .medium))
                .foregroundStyle(statusColor)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(statusColor.opacity(0.12))
        )
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Space.treeIndent) {
                if task.needsReply || task.isFailed {
                    attentionCard
                }

                if !task.prompt.isEmpty {
                    promptCard
                }

                if let transcript, !transcript.entries.isEmpty {
                    transcriptSection(transcript)
                } else {
                    snapshotSection
                }

                if task.isLive {
                    liveFooter
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, DesignTokens.Space.regular)
            .frame(maxWidth: .infinity)
        }
    }

    private var attentionCard: some View {
        let isError = task.isFailed
        let tint = statusColor
        let title = isError ? L10n.tr("Execution error") : task.statusLabel
        let message = isError
            ? (task.errorMessage ?? task.detailMessage)
            : (task.displayRequestSummary ?? L10n.tr("Waiting for the parent session or user to respond"))
        return VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            Label(title, systemImage: isError ? DesignTokens.State.blocked.symbol : DesignTokens.State.waiting.symbol)
                .font(.system(size: MacType.secondary, weight: .semibold))
                .foregroundStyle(tint)
            if !message.isEmpty {
                Text(message)
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.text)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: MacRadius.medium)
                .fill(tint.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: MacRadius.medium)
                        .strokeBorder(tint.opacity(0.28), lineWidth: 1)
                )
        )
    }

    private var promptCard: some View {
        let defaultOpen = (transcript?.entries.isEmpty ?? true)
        let isOpen = promptExpanded || defaultOpen
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    promptExpanded.toggle()
                }
            } label: {
                HStack(spacing: DesignTokens.Space.small) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: MacType.footnote, weight: .semibold))
                        .foregroundStyle(AppTheme.mutedText)
                        .frame(width: 12)
                    Text(L10n.tr("Original task"))
                        .font(.system(size: MacType.secondary, weight: .semibold))
                        .foregroundStyle(AppTheme.mutedText)
                    Spacer()
                    if !isOpen {
                        Text(singleLinePreview(task.prompt))
                            .font(.system(size: MacType.caption))
                            .foregroundStyle(AppTheme.mutedText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                Text(task.prompt)
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: MacRadius.medium)
                .fill(AppTheme.surfaceHover.opacity(0.45))
                .overlay(
                    RoundedRectangle(cornerRadius: MacRadius.medium)
                        .strokeBorder(AppTheme.hairline, lineWidth: 1)
                )
        )
    }

    @ViewBuilder
    private func transcriptSection(_ transcript: AntigravitySubagentTranscript) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            HStack {
                Text(L10n.tr("Execution transcript"))
                    .font(.system(size: MacType.caption, weight: .semibold))
                    .foregroundStyle(AppTheme.mutedText)
                Text(L10n.tr("Steps: %lld", transcript.entries.count))
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.mutedText)
                if transcript.truncated {
                    Text(L10n.tr("· Recent excerpt"))
                        .font(.system(size: MacType.caption))
                        .foregroundStyle(AppTheme.mutedText)
                }
                Spacer()
            }

            ForEach(filteredEntries(transcript.entries)) { entry in
                transcriptRow(entry)
            }
        }
    }

    private func filteredEntries(_ entries: [AntigravitySubagentTranscript.Entry]) -> [AntigravitySubagentTranscript.Entry] {
        let normalizedPrompt = task.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            // Avoid repeating the exact same assignment prompt right under the prompt card.
            if entry.role == .prompt, entry.id == 0,
               let text = entry.content?.trimmingCharacters(in: .whitespacesAndNewlines),
               !normalizedPrompt.isEmpty, text == normalizedPrompt
            {
                return false
            }
            return true
        }
    }

    @ViewBuilder
    private func transcriptRow(_ entry: AntigravitySubagentTranscript.Entry) -> some View {
        switch entry.role {
        case .prompt:
            VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                Label(L10n.tr("Input message"), systemImage: "person.fill")
                    .font(.system(size: MacType.caption, weight: .semibold))
                    .foregroundStyle(AppTheme.accent)
                if let text = entry.content {
                    Text(text)
                        .font(.system(size: MacType.secondary))
                        .foregroundStyle(AppTheme.text)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: MacRadius.medium)
                    .fill(AppTheme.accent.opacity(0.08))
            )

        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: DesignTokens.Space.small) {
                    Image(systemName: "sparkles")
                        .font(.system(size: MacType.caption))
                        .foregroundStyle(AppTheme.accent)
                    Text(L10n.tr(entry.model ?? "Subsession"))
                        .font(.system(size: MacType.caption, weight: .semibold))
                        .foregroundStyle(AppTheme.mutedText)
                    if let out = entry.outputTokens, out > 0 {
                        Text(L10n.tr("· %lld tokens", out))
                            .font(.system(size: MacType.footnote, design: .monospaced))
                            .foregroundStyle(AppTheme.mutedText)
                    }
                    Spacer()
                }

                if let thinking = entry.thinking {
                    let isOpen = expandedThinking.contains(entry.id)
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            if isOpen { expandedThinking.remove(entry.id) }
                            else { expandedThinking.insert(entry.id) }
                        } label: {
                            HStack(spacing: DesignTokens.Space.tight) {
                                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                                    .font(.system(size: MacIcon.small, weight: .semibold))
                                Text("Reasoning")
                                    .font(.system(size: MacType.caption, weight: .medium))
                            }
                            .foregroundStyle(AppTheme.mutedText)
                        }
                        .buttonStyle(.plain)

                        if isOpen {
                            Text(thinking)
                                .font(.system(size: MacType.secondary))
                                .foregroundStyle(AppTheme.mutedText)
                                .textSelection(.enabled)
                                .padding(.leading, 12)
                                .padding(.top, 2)
                        }
                    }
                }

                if let text = entry.content {
                    Text(text)
                        .font(.system(size: MacType.list))
                        .foregroundStyle(AppTheme.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !entry.toolCalls.isEmpty {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.tight) {
                        ForEach(entry.toolCalls) { call in
                            HStack(alignment: .top, spacing: DesignTokens.Space.small) {
                                Image(systemName: "wrench.and.screwdriver")
                                    .font(.system(size: MacType.footnote))
                                    .foregroundStyle(AppTheme.mutedText)
                                    .padding(.top, 2)
                                Text(ToolDisplayName.title(call.name))
                                    .font(.system(size: MacType.caption, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(AppTheme.text)
                                if let summary = call.summary {
                                    Text(ToolDisplayName.summary(summary, name: call.name))
                                        .font(.system(size: MacType.caption, design: .monospaced))
                                        .foregroundStyle(AppTheme.mutedText)
                                        .lineLimit(2)
                                        .truncationMode(.tail)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, DesignTokens.Space.tight)
                            .background(
                                RoundedRectangle(cornerRadius: MacRadius.medium)
                                    .fill(AppTheme.surfaceHover.opacity(0.6))
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: MacRadius.medium)
                    .fill(AppTheme.surfaceHover.opacity(0.28))
                    .overlay(
                        RoundedRectangle(cornerRadius: MacRadius.medium)
                            .strokeBorder(AppTheme.hairline, lineWidth: 1)
                    )
            )

        case .toolOutput:
            let isOpen = expandedToolOutputs.contains(entry.id)
            VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
                Button {
                    if isOpen { expandedToolOutputs.remove(entry.id) }
                    else { expandedToolOutputs.insert(entry.id) }
                } label: {
                    HStack(spacing: DesignTokens.Space.small) {
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: MacIcon.small, weight: .semibold))
                            .foregroundStyle(AppTheme.mutedText)
                        Image(systemName: "terminal")
                            .font(.system(size: MacType.footnote))
                            .foregroundStyle(AppTheme.mutedText)
                        Text(entry.content.map(singleLinePreview) ?? L10n.tr("Tool output"))
                            .font(.system(size: MacType.caption, design: .monospaced))
                            .foregroundStyle(AppTheme.mutedText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isOpen, let text = entry.content {
                    Text(text)
                        .font(.system(size: MacType.caption, design: .monospaced))
                        .foregroundStyle(AppTheme.text)
                        .textSelection(.enabled)
                        .padding(.top, 2)
                }

                if !entry.media.isEmpty {
                    HStack(spacing: DesignTokens.Space.small) {
                        ForEach(entry.media) { item in
                            Label(URL(string: item.uri)?.lastPathComponent ?? item.mimeType, systemImage: "photo")
                                .font(.system(size: MacType.footnote))
                                .foregroundStyle(AppTheme.accent)
                                .padding(.horizontal, DesignTokens.Space.small)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(AppTheme.accent.opacity(0.1)))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .padding(.vertical, DesignTokens.Space.small)
            .background(
                RoundedRectangle(cornerRadius: MacRadius.medium)
                    .fill(AppTheme.surfaceHover.opacity(0.22))
            )

        case .error:
            VStack(alignment: .leading, spacing: 4) {
                Label(L10n.tr("Step failed"), systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: MacType.caption, weight: .semibold))
                    .foregroundStyle(AppTheme.stateFailed)
                if let text = entry.content {
                    Text(text)
                        .font(.system(size: MacType.secondary))
                        .foregroundStyle(AppTheme.text)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DesignTokens.Space.treeIndent)
            .background(
                RoundedRectangle(cornerRadius: MacRadius.medium)
                    .fill(AppTheme.stateFailed.opacity(0.08))
            )

        case .system:
            if let text = entry.content {
                Text(text)
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.mutedText)
                    .textSelection(.enabled)
                    .padding(.horizontal, 8)
            }
        }
    }

    private var snapshotSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr("Latest activity"))
                .font(.system(size: MacType.caption, weight: .semibold))
                .foregroundStyle(AppTheme.mutedText)

            Text(task.detailMessage.isEmpty ? L10n.tr("No output yet") : task.detailMessage)
                .font(.system(size: MacType.list))
                .foregroundStyle(task.detailMessage.isEmpty ? AppTheme.mutedText : AppTheme.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DesignTokens.Space.regular)
                .background(
                    RoundedRectangle(cornerRadius: MacRadius.medium)
                        .fill(AppTheme.surfaceHover.opacity(0.32))
                        .overlay(
                            RoundedRectangle(cornerRadius: MacRadius.medium)
                                .strokeBorder(AppTheme.hairline, lineWidth: 1)
                        )
                )

            Text(L10n.tr("Status updates come from the parent session. Return there to send further instructions."))
                .font(.system(size: MacType.caption))
                .foregroundStyle(AppTheme.mutedText)
        }
    }

    private var liveFooter: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.8)
            Text(L10n.tr("Subsession running…"))
                .font(.system(size: MacType.caption, weight: .medium))
                .foregroundStyle(AppTheme.mutedText)
            if !task.activitySummary.isEmpty, task.activitySummary != "暂无动态" {
                Text(task.activitySummary)
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.mutedText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
        }
        .padding(.top, 4)
    }

    private func pollTranscript() async {
        guard isLocalSession, AntigravitySubagentTranscript.validConversationID(task.id) else {
            transcript = nil
            return
        }
        let taskID = task.id
        while !Task.isCancelled {
            let loaded = await Task.detached(priority: .utility) {
                AntigravitySubagentTranscript.load(conversationID: taskID)
            }.value
            if !Task.isCancelled, loaded != transcript {
                transcript = loaded
            }
            guard task.isLive else { break }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private var shortID: String {
        task.id.count > 12 ? String(task.id.prefix(10)) + "…" : task.id
    }

    private var statusColor: Color { AppTheme.subagentInk(task) }

    private func singleLinePreview(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
