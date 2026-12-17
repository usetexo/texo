import AppKit
import SwiftUI
import TexoCore

///
///
@MainActor
final class MarkdownDocumentModel: ObservableObject {
    enum Status: Equatable {
        case saved
        case editing
        case failed(String)
    }

    let path: String
    let id = UUID()
    @Published private(set) var content: String
    @Published private(set) var status: Status = .saved
    @Published var mode: MarkdownEditMode
    private var saved: String
    private var pending: Task<Void, Never>?
    private let store = EditorDocumentStore()

    var isMarkdown: Bool { Files.isMarkdown(path) }

    init(path: String, text: String) {
        self.path = path
        content = text
        saved = text
        mode = Files.isMarkdown(path) ? .livePreview : .source
    }

    func update(_ text: String) {
        guard text != content else { return }
        content = text
        status = .editing
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func reloadFromDiskIfClean() {
        guard content == saved, let text = try? store.readLocalFile(at: path), text != saved else { return }
        content = text
        saved = text
        status = .saved
    }

    func flush() {
        pending?.cancel()
        pending = nil
        guard content != saved else { return }
        do {
            try store.writeLocalFile(content, to: path)
            saved = content
            status = .saved
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    var statusText: String {
        switch status {
        case .saved: L10n.tr("Saved")
        case .editing: L10n.tr("Editing…")
        case let .failed(message): L10n.tr("Save failed: %@", message)
        }
    }


    private static var documents: [String: MarkdownDocumentModel] = [:]

    static func document(for path: String) -> MarkdownDocumentModel? {
        let key = Files.normalize(path)
        if let existing = documents[key] { return existing }
        guard isEditable(key), let text = try? EditorDocumentStore().readLocalFile(at: key) else { return nil }
        let made = MarkdownDocumentModel(path: key, text: text)
        documents[key] = made
        return made
    }

    @discardableResult
    static func flushAll() -> Bool {
        for document in documents.values { document.flush() }
        return documents.values.allSatisfy { $0.content == $0.saved }
    }

    static func isEditable(_ path: String) -> Bool {
        let normalized = Files.normalize(path)
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir)
            && !isDir.boolValue
            && FileManager.default.isWritableFile(atPath: normalized)
    }
}

struct MarkdownDocumentControls: View {
    @ObservedObject var document: MarkdownDocumentModel

    var body: some View {
        HStack(spacing: DesignTokens.Space.small) {
            Text(document.statusText)
                .font(.system(size: MacType.caption))
                .foregroundStyle(isFailed ? AppTheme.stateFailed : AppTheme.mutedText)
                .lineLimit(1)
                .help(document.statusText)
            if document.isMarkdown {
                Picker("", selection: $document.mode) {
                    Text("Edit").tag(MarkdownEditMode.livePreview)
                    Text(L10n.tr("Source")).tag(MarkdownEditMode.source)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help(L10n.tr("Edit the formatted document or switch to the Markdown source"))
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = document.status { return true }
        return false
    }
}

struct MarkdownDocumentEditor: View {
    @ObservedObject var document: MarkdownDocumentModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        MarkdownRichTextView(
            documentID: document.id,
            text: document.content,
            mode: document.mode,
            focusRequest: 0,
            onTextChange: { document.update($0) },
            onOpenURL: { openURL($0) },
            onBindView: { _ in }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.canvas)
        .onDisappear { document.flush() }
    }
}
