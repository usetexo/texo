import SwiftUI
import TexoCore

struct UndoNoticeBar: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        if let notice = model.undoNotice {
            HStack(spacing: 8) {
                Text(notice.message)
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Button("Undo") { model.performUndo() }
                    .buttonStyle(.plain)
                    .font(.system(size: MacType.secondary, weight: .semibold))
                    .foregroundStyle(AppTheme.accentInk)
                    .accessibilityIdentifier("undo-notice-action")
                Button { model.dismissUndo() } label: {
                    Image(systemName: "xmark").font(.system(size: MacType.footnote, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.mutedText)
                .help("Collapse")
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.medium))
            .overlay(RoundedRectangle(cornerRadius: MacRadius.medium).strokeBorder(AppTheme.hairline))
            .shadow(MacElevation.raised)
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(notice.id)
        }
    }
}
