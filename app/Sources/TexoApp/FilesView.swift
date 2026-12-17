import AppKit
import TexoCore
import SwiftUI

///
///
///
///
struct FilesView: View {
    @ObservedObject var browser: FileBrowser
    var onNewTerminal: (String) -> Void
    var onEditFile: ((String) -> Void)? = nil
    var editsInline = false
    @State private var toolbarAnchor = MenuAnchor()
    @State private var viewerAnchor = MenuAnchor()

    private var inlineDocument: MarkdownDocumentModel? {
        guard editsInline, browser.lineRequest == nil, let path = browser.viewing else { return nil }
        switch browser.preview {
        case .text, .empty: return MarkdownDocumentModel.document(for: path)
        default: return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if browser.viewing != nil {
                let document = inlineDocument
                viewerBar(document: document)
                Divider()
                if let document {
                    MarkdownDocumentEditor(document: document)
                        .onChange(of: browser.preview) { _, _ in document.reloadFromDiskIfClean() }
                } else {
                    PreviewPane(browser: browser)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                toolbar
                Divider()
                listing
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Model owns invalidation and I/O. A preview watches only its file;
        // returning to the list installs the directory subscription again.
        .task(id: browser.viewing ?? browser.directory) {
            await browser.observe()
        }
        .background {
            Button("") {
                if browser.viewing != nil {
                    browser.closeViewing()
                } else {
                    Task { await browser.goUp() }
                }
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
            .hidden()
            .disabled(browser.viewing == nil && !browser.canGoUp)
            Button("") { Task { await browser.refresh() } }
                .keyboardShortcut("r")
                .hidden()
        }
    }


    private var toolbar: some View {
        HStack(spacing: DesignTokens.Space.small) {
            Button {
                Task { await browser.goUp() }
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: MacType.caption, weight: .semibold))
            }
            .buttonStyle(.plain)
            .disabled(!browser.canGoUp)
            .foregroundStyle(browser.canGoUp ? AppTheme.mutedText : AppTheme.faintText)
            .help("Go Up (⌘↑)")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(browser.breadcrumbs.enumerated()), id: \.element.id) { i, crumb in
                        if i > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: MacIcon.micro))
                                .foregroundStyle(AppTheme.faintText)
                        }
                        Button {
                            Task { await browser.go(to: crumb.path) }
                        } label: {
                            Text(crumb.name)
                                .font(.system(size: MacType.secondary))
                                .foregroundStyle(
                                    i == browser.breadcrumbs.count - 1 ? AppTheme.text : AppTheme.mutedText
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Spacer(minLength: 4)

            Button {
                toolbarAnchor.popUp(SnapshotMenu(of: toolbarMenu()))
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: MacType.secondary))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .foregroundStyle(AppTheme.mutedText)
            .background(MenuAnchorView(anchor: toolbarAnchor))
        }
        .padding(.horizontal, DesignTokens.Space.treeIndent)
        .padding(.vertical, DesignTokens.Space.tight)
    }

    private func toolbarMenu() -> NSMenu {
        let menu = TexoMenu.make()
        menu.addSection("View")
        menu.addActionItem(title: "Show Hidden Files", checked: browser.showsHidden) {
            browser.showsHidden.toggle()
        }
        menu.addSection("Folder")
        menu.addActionItem(title: "New Terminal Here") { onNewTerminal(browser.directory) }
        menu.addActionItem(title: "Show in Finder") { reveal(browser.directory) }
        return menu
    }

    ///
    private func viewerBar(document: MarkdownDocumentModel?) -> some View {
        HStack(spacing: DesignTokens.Space.small) {
            Button { browser.closeViewing() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: MacType.caption, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppTheme.mutedText)
            .help("Back to Folder (⌘↑)")

            Text((browser.viewing.map { ($0 as NSString).lastPathComponent }) ?? "")
                .font(.system(size: MacType.secondary))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            if let path = browser.viewing {
                if let document {
                    MarkdownDocumentControls(document: document)
                } else if let onEditFile, isEditablePreview {
                    Button {
                        onEditFile(path)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.and.pencil")
                                .font(.system(size: MacType.caption))
                            Text("Edit")
                                .font(.system(size: MacType.caption))
                        }
                        .foregroundStyle(AppTheme.accentSoft)
                        .padding(.horizontal, DesignTokens.Space.small)
                        .padding(.vertical, 2)
                        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: MacRadius.small))
                    }
                    .buttonStyle(.plain)
                    .help("Edit")
                }
                Button {
                    viewerAnchor.popUp(SnapshotMenu(of: viewerMenu(path: path)))
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: MacType.secondary))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .foregroundStyle(AppTheme.mutedText)
                .background(MenuAnchorView(anchor: viewerAnchor))
            }
        }
        .padding(.horizontal, DesignTokens.Space.treeIndent)
        .padding(.vertical, DesignTokens.Space.tight)
    }

    private var isEditablePreview: Bool {
        switch browser.preview {
        case .text, .empty: true
        default: false
        }
    }

    private func viewerMenu(path: String) -> NSMenu {
        let menu = TexoMenu.make()
        menu.addSection("File")
        if inlineDocument == nil, let onEditFile, isEditablePreview {
            menu.addActionItem(title: "Edit") { onEditFile(path) }
        }
        menu.addActionItem(title: "Open with Default App") { openExternally(path) }
        menu.addActionItem(title: "Show in Finder") { reveal(path) }
        menu.addSection("Path")
        menu.addActionItem(title: "Copy Path") { copyPath(path) }
        return menu
    }

    private func entryMenu(_ entry: FileEntry) -> NSMenu {
        let menu = TexoMenu.make()
        if entry.isDirectory {
            menu.addSection("Folder")
            menu.addActionItem(title: "Open") { Task { await browser.open(entry) } }
            menu.addActionItem(title: "New Terminal Here") { onNewTerminal(entry.path) }
        } else {
            menu.addSection("File")
            menu.addActionItem(title: "Open with Default App") { openExternally(entry.path) }
        }
        menu.addSection("Actions")
        menu.addActionItem(title: "Show in Finder") { reveal(entry.path) }
        menu.addActionItem(title: "Copy Path") { copyPath(entry.path) }
        return menu
    }


    @ViewBuilder
    private var listing: some View {
        if let failure = browser.failure {
            hint(failure)
        } else if browser.entries.isEmpty {
            hint(browser.showsHidden ? "This folder is empty" : "This folder is empty (hidden files not shown)")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(browser.entries) { entry in
                        EntryRow(entry: entry, selected: browser.selected == entry.path)
                            .equatable()
                            .onTapGesture(count: 2) { Task { await browser.open(entry) } }
                            .onTapGesture { Task { await browser.open(entry) } }
                            .hostedNativeContextMenu { entryMenu(entry) }
                    }
                }
                .padding(DesignTokens.Space.small)
            }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(AppTheme.mutedText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }


    private func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private func openExternally(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    private func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
}


private struct EntryRow: View, Equatable {
    nonisolated static func == (a: EntryRow, b: EntryRow) -> Bool {
        a.entry == b.entry && a.selected == b.selected
    }

    let entry: FileEntry
    let selected: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            //
            Group {
                if entry.isDirectory, !entry.isSymlink {
                    FolderMark(size: 14, open: false)
                } else {
                    Image(systemName: glyph)
                        .font(.system(size: glyphSize))
                        .foregroundStyle(entry.isDirectory ? AppTheme.accent : AppTheme.mutedText)
                }
            }
            .frame(width: 14)

            Text(entry.name)
                .foregroundStyle(entry.isHidden ? AppTheme.mutedText : AppTheme.text)

            Spacer(minLength: 8)

            if !entry.isDirectory {
                Text(Files.humanSize(entry.size))
                    .foregroundStyle(AppTheme.mutedText)
                    .monospacedDigit()
            }
            Text(Self.stamp.string(from: entry.modified))
                .foregroundStyle(AppTheme.mutedText)
                .monospacedDigit()
                .frame(width: 96, alignment: .trailing)
        }
        .font(.system(size: MacType.secondary))
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: MacRadius.small).fill(AppTheme.surfaceHover)
            } else if hovering {
                RoundedRectangle(cornerRadius: MacRadius.small).fill(AppTheme.surfaceHover)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(entry.path)
    }

    private var glyph: String {
        if entry.isSymlink { return "arrow.turn.up.right" }
        return entry.isDirectory ? "folder.fill" : "doc.text.fill"
    }

    ///
    ///
    ///
    private var glyphSize: CGFloat {
        switch glyph {
        case "folder.fill": 12
        case "doc.text.fill": 12.5
        default: 11
        }
    }

    @MainActor private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}


private struct PreviewPane: View {
    @ObservedObject var browser: FileBrowser

    var body: some View {
        Group {
            switch browser.preview {
            case nil:
                Color.clear
            case .empty:
                hint("Empty file")
            case let .text(body):
                if isMarkdown, browser.lineRequest == nil {
                    MarkdownDocumentView(text: body)
                } else {
                    CodeTextView(text: body, lineRequest: browser.lineRequest)
                }
            case .image:
                image
            case .word:
                if let entry = browser.selectedEntry {
                    WordDocumentView(entry: entry)
                }
            case let .directory(count):
                hint(count == 0 ? "Empty folder" : L10n.tr("Folder · Items: %lld", count))
            case let .binary(size):
                hint(L10n.tr("Binary file · %@", Files.humanSize(size)))
            case let .tooLarge(size):
                hint(L10n.tr("File too large to preview (%@)", Files.humanSize(size)))
            case let .unreadable(why):
                hint(why)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var isMarkdown: Bool {
        guard let path = browser.selected else { return false }
        return Files.isMarkdown(path)
    }

    @ViewBuilder
    private var image: some View {
        if let path = browser.selected, let nsImage = NSImage(contentsOfFile: path) {
            Image(nsImage: nsImage)
                .resizable()
                .scaledToFit()
                .padding(8)
        } else {
            hint("This image can't be read")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(AppTheme.mutedText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
