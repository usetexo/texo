import AppKit
import TexoCore
import SwiftUI

struct SavedPromptsButton: View {
    @Binding var draft: String
    let canEdit: Bool
    let style: AgentPaneStyle
    @StateObject private var prompts = SavedPromptsViewModel()
    @State private var expanded = false

    var body: some View {
        Button { expanded.toggle() } label: {
            Image(systemName: prompts.feedbackError == nil ? "text.badge.star" : "exclamationmark.circle")
                .font(.system(size: MacType.body))
        }
        .buttonStyle(RoundButtonStyle(fill: .clear, tint: style.muted, diameter: 28))
        .accessibilityLabel(prompts.feedbackError == nil ? "Saved Prompt" : "Saved prompt needs attention")
        .accessibilityIdentifier("agent-saved-prompts")
        .help(prompts.feedbackError == nil ? L10n.tr("Save, manage, and use prompts") : L10n.tr("Saved prompts need attention. Click for details."))
        .popover(isPresented: $expanded, arrowEdge: .bottom) {
            SavedPromptsPopover(prompts: prompts, draft: $draft, canEdit: canEdit) { expanded = false }
                .foregroundStyle(style.foreground)
                .tint(style.primary)
        }
    }
}

struct SavedPromptsPopover: View {
    @ObservedObject var prompts: SavedPromptsViewModel
    @Binding var draft: String
    let canEdit: Bool
    var dismiss: () -> Void
    @State private var deleting: SavedPromptRow?
    @State private var listHeight: CGFloat = 52
    @FocusState private var editingContent: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            if prompts.editing { editor } else { library }
        }
        .frame(width: 360)
        .background(AppTheme.canvas)
        .onChange(of: prompts.editing) { _, editing in editingContent = editing }
        .onAppear { editingContent = prompts.editing }
        .confirmSheet(
            item: $deleting, title: { L10n.tr("Delete saved prompt “%@”?", $0.title) },
            message: { _ in "This cannot be undone." }, action: "Delete"
        ) { row in
            prompts.delete(row.id)
        }
    }

    private var header: some View {
        HStack(spacing: DesignTokens.Space.small) {
            if prompts.editing {
                SavedPromptIconButton(symbol: "chevron.left", label: "Back to Saved Prompts", action: prompts.cancelEditing)
            }
            Text(L10n.tr(prompts.editing ? "Save Prompt" : "Saved Prompt"))
                .font(.system(size: MacType.list, weight: .medium))
                .help("Stored on this Mac and shared across sessions")
            Spacer(minLength: 0)
            LocalFeedbackButton(title: "Saved prompt needs attention", error: prompts.feedbackError,
                                recoveryTitle: "Reload", recover: prompts.reload)
            if !prompts.editing {
                SavedPromptIconButton(symbol: "plus", label: "New Prompt") { prompts.create(from: "") }
            }
            SavedPromptIconButton(symbol: "xmark", label: "Close Saved Prompts", action: dismiss)
        }
        .padding(.horizontal, 12).padding(.vertical, DesignTokens.Space.small)
    }

    private var library: some View {
        VStack(spacing: 0) {
            HStack(spacing: DesignTokens.Space.small) {
                Image(systemName: "magnifyingglass").font(.system(size: MacType.caption)).foregroundStyle(AppTheme.mutedText)
                TextField("Search Prompts", text: $prompts.query)
                    .textFieldStyle(.plain).font(.system(size: MacType.secondary))
                    .accessibilityLabel("Search Saved Prompts")
            }
            .padding(.horizontal, DesignTokens.Space.treeIndent).frame(height: 32)
            .background(AppTheme.text.opacity(MacTint.wash), in: RoundedRectangle(cornerRadius: MacRadius.medium))
            .padding(.horizontal, 12).padding(.bottom, DesignTokens.Space.tight)
            if prompts.rows.isEmpty {
                emptyLibrary
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        ForEach(prompts.rows) { row in
                            SavedPromptItem(row: row, canEdit: canEdit, select: {
                                if let text = prompts.appending(row.id, to: draft) { draft = text; dismiss() }
                            }, edit: { prompts.edit(row.id) }, delete: { deleting = row })
                        }
                    }
                    .padding(.horizontal, DesignTokens.Space.small)
                    .onGeometryChange(for: CGFloat.self) { min($0.size.height, 280) } action: { listHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(listHeight, 44), 280))
                .padding(.bottom, DesignTokens.Space.tight)
            }
            separator
            HStack(spacing: 8) {
                Button { prompts.create(from: draft) } label: {
                    Text("Save Current Input")
                        .font(.system(size: MacType.caption, weight: .medium))
                        .padding(.vertical, 8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("save-prompt-draft")
                Spacer(minLength: 0)
                Text("Fills the composer when chosen").font(.system(size: MacType.footnote)).foregroundStyle(AppTheme.mutedText)
            }
            .padding(.horizontal, DesignTokens.Space.treeIndent).padding(.vertical, 2)
        }
    }

    private var emptyLibrary: some View {
        VStack(spacing: DesignTokens.Space.small) {
            if prompts.query.isEmpty {
                Image(systemName: "text.quote").font(.system(size: AppTheme.IconSize.xl, weight: .light))
                    .foregroundStyle(AppTheme.faintText).padding(.bottom, 2)
                Text(L10n.tr("No saved prompts yet")).font(.system(size: MacType.secondary, weight: .medium))
                Text(L10n.tr("Save a frequently used instruction to select it here."))
                    .font(.system(size: MacType.caption)).foregroundStyle(AppTheme.mutedText)
            } else {
                Text("No matches").font(.system(size: MacType.secondary)).foregroundStyle(AppTheme.mutedText)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, prompts.query.isEmpty ? 24 : 20)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            TextEditor(text: $prompts.text)
                .font(.system(size: MacType.list)).lineSpacing(4)
                .scrollContentBackground(.hidden)
                .focused($editingContent)
                .padding(8).frame(height: 180)
                .background(AppTheme.text.opacity(MacTint.wash), in: RoundedRectangle(cornerRadius: MacRadius.large))
                .overlay(RoundedRectangle(cornerRadius: MacRadius.large).stroke(AppTheme.text.opacity(MacTint.hover), lineWidth: 1))
                .accessibilityLabel("Prompt Content")
            if prompts.showsName {
                HStack(spacing: DesignTokens.Space.small) {
                    Image(systemName: "tag").font(.system(size: MacType.caption)).foregroundStyle(AppTheme.mutedText)
                    TextField("Name (optional)", text: $prompts.title)
                        .textFieldStyle(.plain).font(.system(size: MacType.secondary))
                        .accessibilityLabel("Prompt Name (optional)")
                }
                .padding(.horizontal, DesignTokens.Space.small).frame(height: 30)
                .background(AppTheme.text.opacity(MacTint.wash), in: RoundedRectangle(cornerRadius: MacRadius.medium))
            }
            HStack {
                if !prompts.showsName {
                    Button { prompts.showsName = true } label: {
                        Label("Add Name", systemImage: "tag").font(.system(size: MacType.caption))
                    }
                    .buttonStyle(.plain).foregroundStyle(AppTheme.mutedText)
                }
                Spacer(minLength: 8)
                Button("Cancel", action: prompts.cancelEditing)
                    .font(.system(size: MacType.secondary)).buttonStyle(.plain).foregroundStyle(AppTheme.mutedText)
                    .padding(.horizontal, 8).frame(height: 28)
                Button { prompts.save() } label: {
                    Text("Save").font(.system(size: MacType.secondary, weight: .medium)).foregroundStyle(AppTheme.onControlPrimary)
                        .padding(.horizontal, DesignTokens.Space.regular).frame(height: 28)
                        .background(AppTheme.controlPrimary, in: RoundedRectangle(cornerRadius: MacRadius.medium))
                }
                .buttonStyle(.plain).disabled(!prompts.canSave).opacity(prompts.canSave ? 1 : 0.4)
                .accessibilityIdentifier("save-prompt-confirm")
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 12)
    }

    private var separator: some View { AppTheme.hairline.frame(height: MacLine.hairline) }
}

private struct SavedPromptItem: View {
    let row: SavedPromptRow
    let canEdit: Bool
    let select: () -> Void
    let edit: () -> Void
    let delete: () -> Void
    @State private var hovered = false
    @State private var anchor = MenuAnchor()

    var body: some View {
        HStack(spacing: 2) {
            Button(action: select) {
                VStack(alignment: .leading, spacing: 4) {
                    if let heading = row.heading {
                        Text(heading).font(.system(size: MacType.caption, weight: .medium))
                            .foregroundStyle(AppTheme.mutedText).lineLimit(1)
                    }
                    Text(row.preview).font(.system(size: MacType.list)).lineSpacing(3).lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .padding(.leading, DesignTokens.Space.treeIndent).padding(.vertical, 8).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!canEdit)
            .accessibilityLabel(L10n.tr("Use %@", row.title)).help("Inserts into the composer; edit before sending")
            Button {
                anchor.popUp(SnapshotMenu(of: manageMenu()))
            } label: {
                Image(systemName: "ellipsis").font(.system(size: MacType.secondary, weight: .medium))
                    .frame(width: 24, height: 28)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .tint(AppTheme.mutedText)
            .foregroundStyle(hovered ? AppTheme.mutedText : AppTheme.faintText)
            .background(MenuAnchorView(anchor: anchor))
            .accessibilityLabel(L10n.tr("Manage %@", row.title)).help(L10n.tr("Edit or delete"))
            .padding(.trailing, DesignTokens.Space.tight)
        }
        .background(AppTheme.text.opacity(hovered ? MacTint.hover : 0), in: RoundedRectangle(cornerRadius: MacRadius.medium))
        .onHover { hovered = $0 }
    }

    private func manageMenu() -> NSMenu {
        let menu = TexoMenu.make()
        menu.addSection("Prompt")
        menu.addActionItem(title: "Edit") { edit() }
        menu.addSection("Danger Zone")
        menu.addActionItem(title: "Delete") { delete() }
        return menu
    }
}

private struct SavedPromptIconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: MacType.caption, weight: .medium))
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(AppTheme.mutedText)
        .background(AppTheme.text.opacity(hovered ? MacTint.hover : 0), in: RoundedRectangle(cornerRadius: MacRadius.small))
        .onHover { hovered = $0 }
        .accessibilityLabel(label).help(label)
    }
}
