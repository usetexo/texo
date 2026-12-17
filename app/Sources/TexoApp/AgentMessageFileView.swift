import TexoCore
import AppKit
import SwiftUI

struct AgentMessageFileView: View {
    let file: TranscriptRowSnapshot.FileSlot
    let style: AgentPaneStyle
    var pasteboard: NSPasteboard = .general
    @Environment(\.openURL) private var openURL
    @Environment(\.remoteFiles) private var remoteFiles
    @StateObject private var actions = AgentAttachmentActionsViewModel()

    private var openable: Bool { file.url != nil || file.remote != nil }

    var body: some View {
        Button(action: open) {
            label.padding(DesignTokens.Space.treeIndent).padding(.trailing, 24)
                .contentShape(RoundedRectangle(cornerRadius: style.radius))
        }
        .buttonStyle(.plain)
        .disabled(!openable || actions.opening)
        .background(style.card, in: RoundedRectangle(cornerRadius: style.radius))
        .overlay(RoundedRectangle(cornerRadius: style.radius).stroke(style.border, lineWidth: 1).allowsHitTesting(false))
        .overlay(alignment: .trailing) {
            ZStack {
                if openable && actions.error == nil {
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: MacType.footnote)).foregroundStyle(style.muted)
                        .allowsHitTesting(false)
                }
                LocalFeedbackButton(title: "Couldn't open the attachment", error: actions.error,
                    recoveryTitle: "Retry Opening", recover: open)
            }
            .frame(width: 24, height: 24).padding(.trailing, DesignTokens.Space.small)
            .allowsHitTesting(actions.error != nil)
        }
        .help(file.name + "\n" + (file.unavailableReason
            ?? (file.remote == nil ? "Click to open; right-click to copy the path or link"
                : L10n.tr("Attachment on %@. Click to retrieve and open it on this Mac.", file.remote?.remote ?? L10n.tr("Remote")))))
        .accessibilityLabel(L10n.tr("Open attachment: %@", file.name))
        .hostedNativeContextMenu { attachmentMenu() }
    }

    private var label: some View {
        HStack(alignment: .center, spacing: DesignTokens.Space.small) {
            Image(systemName: kind.icon)
                .font(.system(size: AppTheme.IconSize.lg, weight: .regular))
                .foregroundStyle(style.muted)
                .frame(width: 36, height: 40)
                .background(style.messageSurface, in: RoundedRectangle(cornerRadius: MacRadius.medium))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(file.name)
                    .font(style.font(style.bodySize - 1))
                    .foregroundStyle(style.foreground)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                Text(kind.label)
                    .font(style.tiny)
                    .foregroundStyle(style.muted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @MainActor
    private func attachmentMenu() -> NSMenu {
        let menu = TexoMenu.make("Attachment")
        menu.addSection("Open")
        menu.addActionItem(title: L10n.tr("Open Attachment"), enabled: openable && !actions.opening) {
            open()
        }
        menu.addSection("Copy")
        menu.addActionItem(title: L10n.tr("Copy File Path"), enabled: file.url != nil) {
            if let url = file.url { copy(url.path) }
        }
        menu.addActionItem(title: L10n.tr("Copy File Link"), enabled: file.url != nil) {
            if let url = file.url { copy(url.absoluteString) }
        }
        menu.addActionItem(title: L10n.tr("Copy File Name")) {
            copy(file.name)
        }
        if let reason = file.unavailableReason {
            menu.addSection("Details")
            menu.addDisabledLabel(reason)
        }
        return menu
    }

    private func open() {
        Task { if let url = await actions.open(file, remoteFiles: remoteFiles) { openURL(url) } }
    }

    private func copy(_ value: String) {
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }

    private var kind: (icon: String, label: String) {
        let ext = (file.name as NSString).pathExtension.lowercased()
        switch ext {
        case "zip", "7z", "rar", "tar", "gz", "bz2", "xz":
            return ("doc.zipper", L10n.tr("%@ archive", ext.uppercased()))
        case "md", "markdown": return ("doc.text", L10n.tr("Markdown document"))
        case "pdf": return ("doc.richtext", "PDF Document")
        case "doc", "docx", "rtf": return ("doc.richtext", L10n.tr("%@ document", ext.uppercased()))
        case "xls", "xlsx", "csv", "tsv": return ("tablecells", L10n.tr("%@ spreadsheet", ext.uppercased()))
        case "ppt", "pptx": return ("rectangle.on.rectangle", L10n.tr("%@ presentation", ext.uppercased()))
        default: return ("doc", ext.isEmpty ? "Files" : L10n.tr("%@ file", ext.uppercased()))
        }
    }
}
