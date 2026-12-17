import Foundation

/// Editing view mode for the Markdown text editor.
public enum MarkdownEditMode: String, Codable, Equatable, Sendable, CaseIterable {
    case livePreview
    case source

    public var label: String {
        switch self {
        case .livePreview: L10n.tr("Rich text")
        case .source: L10n.tr("Source")
        }
    }
}

/// Formatting commands supported by the toolbar and keyboard shortcuts.
public enum MarkdownFormatAction: Equatable, Sendable {
    case heading(Int) // 0 = paragraph, 1...6 = H1...H6
    case bold
    case italic
    case strikethrough
    case inlineCode
    case highlight
    case link
    case blockquote
    case bulletList
    case orderedList
    case taskList
    case codeBlock
    case horizontalRule
    case toggleTaskCheckbox(lineUTF16: Int)
}

/// Resulting text and UTF-16 selection after an editing command.
public struct MarkdownEditResult: Equatable, Sendable {
    public var text: String
    public var selectedRange: NSRange

    public init(text: String, selectedRange: NSRange) {
        self.text = text
        self.selectedRange = selectedRange
    }
}

/// Word / character / line metrics displayed in the editor footer.
public struct MarkdownEditorStats: Equatable, Sendable {
    public let words: Int
    public let characters: Int
    public let lines: Int

    private struct RawStats: Decodable {
        let words: Int
        let lines: Int
    }

    public static func compute(_ text: String) -> MarkdownEditorStats {
        let raw: RawStats = LayoutKernel.reduce("md_stats", ["text": text])
        return MarkdownEditorStats(words: raw.words, characters: text.count, lines: raw.lines)
    }
}

// MARK: - Syntax Highlighting / Live Preview AST (UTF-16 Ranges)

public enum MarkdownLineKind: Equatable, Sendable {
    case paragraph
    case heading(level: Int, markerRange: NSRange)
    case blockquote(markerRange: NSRange, depth: Int)
    case bulletList(markerRange: NSRange, indent: Int)
    case orderedList(markerRange: NSRange, indent: Int)
    case taskList(markerRange: NSRange, checkboxRange: NSRange, checked: Bool, indent: Int)
    case codeFence(opening: Bool, language: String?)
    case codeLine
    case horizontalRule
    case tableRow
}

public struct MarkdownLineBlock: Equatable, Sendable {
    public let lineRange: NSRange        // excluding trailing \n
    public let fullLineRange: NSRange    // including trailing \n if present
    public let kind: MarkdownLineKind

    public init(lineRange: NSRange, fullLineRange: NSRange, kind: MarkdownLineKind) {
        self.lineRange = lineRange
        self.fullLineRange = fullLineRange
        self.kind = kind
    }
}

public enum MarkdownInlineKind: Equatable, Sendable {
    case bold
    case italic
    case boldItalic
    case strikethrough
    case inlineCode
    case highlight
    case link(url: String)
}

public struct MarkdownInlineSpan: Equatable, Sendable {
    public let kind: MarkdownInlineKind
    public let fullRange: NSRange
    public let openingMarker: NSRange
    public let contentRange: NSRange
    public let closingMarker: NSRange

    public init(kind: MarkdownInlineKind, fullRange: NSRange,
                openingMarker: NSRange, contentRange: NSRange, closingMarker: NSRange) {
        self.kind = kind
        self.fullRange = fullRange
        self.openingMarker = openingMarker
        self.contentRange = contentRange
        self.closingMarker = closingMarker
    }
}

public struct MarkdownBlockDecoration: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case codeBlock
        case blockquote
        case horizontalRule
    }
    public let kind: Kind
    public let range: NSRange

    public init(kind: Kind, range: NSRange) {
        self.kind = kind
        self.range = range
    }
}

public struct MarkdownHighlightPlan: Equatable, Sendable {
    public let blocks: [MarkdownLineBlock]
    public let inlines: [MarkdownInlineSpan]
    public let decorations: [MarkdownBlockDecoration]

    public init(blocks: [MarkdownLineBlock], inlines: [MarkdownInlineSpan], decorations: [MarkdownBlockDecoration]) {
        self.blocks = blocks
        self.inlines = inlines
        self.decorations = decorations
    }
}

/// Shared Rust Markdown parser (`texo-layout::markdown`) producing exact UTF-16 ranges.
public enum MarkdownSyntaxHighlighter {
    private struct RawBlock: Decodable {
        let start: Int
        let contentEnd: Int
        let fullEnd: Int
        let kind: String
        let level: Int?
        let markerStart: Int?
        let markerEnd: Int?
        let depth: Int?
        let indent: Int?
        let checkboxStart: Int?
        let checkboxEnd: Int?
        let checked: Bool?
        let opening: Bool?
        let language: String?
    }

    private struct RawInline: Decodable {
        let kind: String
        let fullStart: Int
        let fullEnd: Int
        let openEnd: Int
        let closeStart: Int
        let url: String?
    }

    private struct RawDecoration: Decodable {
        let kind: String
        let start: Int
        let end: Int
    }

    private struct RawPlan: Decodable {
        let blocks: [RawBlock]
        let inlines: [RawInline]
        let decorations: [RawDecoration]
    }

    public static func parse(_ text: String) -> MarkdownHighlightPlan {
        if text.isEmpty {
            return MarkdownHighlightPlan(blocks: [], inlines: [], decorations: [])
        }
        let raw: RawPlan = LayoutKernel.reduce("md_parse", [
            "text": text,
            "includeTrailingEmpty": false,
        ])
        let blocks: [MarkdownLineBlock] = raw.blocks.map { b in
            let lineRange = NSRange(location: b.start, length: b.contentEnd - b.start)
            let fullLineRange = NSRange(location: b.start, length: b.fullEnd - b.start)
            let mStart = b.markerStart ?? b.start
            let mEnd = b.markerEnd ?? mStart
            let marker = NSRange(location: mStart, length: mEnd - mStart)
            let kind: MarkdownLineKind = switch b.kind {
            case "heading": .heading(level: b.level ?? 1, markerRange: marker)
            case "blockquote": .blockquote(markerRange: marker, depth: b.depth ?? 1)
            case "bulletList": .bulletList(markerRange: marker, indent: b.indent ?? 0)
            case "orderedList": .orderedList(markerRange: marker, indent: b.indent ?? 0)
            case "taskList":
                .taskList(
                    markerRange: marker,
                    checkboxRange: NSRange(
                        location: b.checkboxStart ?? mStart,
                        length: (b.checkboxEnd ?? mStart) - (b.checkboxStart ?? mStart)
                    ),
                    checked: b.checked ?? false,
                    indent: b.indent ?? 0
                )
            case "codeFence": .codeFence(opening: b.opening ?? false, language: b.language)
            case "codeLine": .codeLine
            case "horizontalRule": .horizontalRule
            case "tableRow": .tableRow
            default: .paragraph
            }
            return MarkdownLineBlock(lineRange: lineRange, fullLineRange: fullLineRange, kind: kind)
        }
        let inlines: [MarkdownInlineSpan] = raw.inlines.compactMap { s in
            let kind: MarkdownInlineKind? = switch s.kind {
            case "bold": .bold
            case "italic": .italic
            case "boldItalic": .boldItalic
            case "strikethrough": .strikethrough
            case "inlineCode": .inlineCode
            case "highlight": .highlight
            case "link": .link(url: s.url ?? "")
            default: nil
            }
            guard let kind else { return nil }
            return MarkdownInlineSpan(
                kind: kind,
                fullRange: NSRange(location: s.fullStart, length: s.fullEnd - s.fullStart),
                openingMarker: NSRange(location: s.fullStart, length: s.openEnd - s.fullStart),
                contentRange: NSRange(location: s.openEnd, length: s.closeStart - s.openEnd),
                closingMarker: NSRange(location: s.closeStart, length: s.fullEnd - s.closeStart)
            )
        }
        let decorations: [MarkdownBlockDecoration] = raw.decorations.compactMap { d in
            let kind: MarkdownBlockDecoration.Kind? = switch d.kind {
            case "codeBlock": .codeBlock
            case "blockquote": .blockquote
            case "horizontalRule": .horizontalRule
            default: nil
            }
            guard let kind else { return nil }
            return MarkdownBlockDecoration(kind: kind, range: NSRange(location: d.start, length: d.end - d.start))
        }
        return MarkdownHighlightPlan(blocks: blocks, inlines: inlines, decorations: decorations)
    }
}

// MARK: - Formatting & Smart Editing Commands

public enum MarkdownEditorCommands {
    private struct EditPayload: Decodable {
        let text: String
        let selectionStart: Int
        let selectionEnd: Int
    }

    private struct OptionalEditPayload: Decodable {
        let handled: Bool
        let text: String?
        let selectionStart: Int?
        let selectionEnd: Int?
    }

    public static func apply(
        _ action: MarkdownFormatAction, to text: String, selection: NSRange
    ) -> MarkdownEditResult {
        var args: [String: Any] = [
            "text": text,
            "selectionStart": selection.location,
            "selectionEnd": selection.location + selection.length,
        ]
        switch action {
        case .bold: args["action"] = "bold"
        case .italic: args["action"] = "italic"
        case .strikethrough: args["action"] = "strikethrough"
        case .inlineCode: args["action"] = "inlineCode"
        case .highlight: args["action"] = "highlight"
        case .link: args["action"] = "link"
        case let .heading(level): args["action"] = "heading"; args["level"] = level
        case .blockquote: args["action"] = "blockquote"
        case .bulletList: args["action"] = "bulletList"
        case .orderedList: args["action"] = "orderedList"
        case .taskList: args["action"] = "taskList"
        case .codeBlock: args["action"] = "codeBlock"
        case .horizontalRule: args["action"] = "horizontalRule"
        case let .toggleTaskCheckbox(lineUTF16): args["action"] = "toggleTask"; args["offset"] = lineUTF16
        }
        let res: EditPayload = LayoutKernel.reduce("md_apply", args)
        return MarkdownEditResult(
            text: res.text,
            selectedRange: NSRange(location: res.selectionStart, length: res.selectionEnd - res.selectionStart)
        )
    }

    public static func handleNewline(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let res: OptionalEditPayload = LayoutKernel.reduce("md_handle_newline", [
            "text": text,
            "selectionStart": selection.location,
            "selectionEnd": selection.location + selection.length,
        ])
        guard res.handled, let updated = res.text, let s = res.selectionStart, let e = res.selectionEnd else {
            return nil
        }
        return MarkdownEditResult(text: updated, selectedRange: NSRange(location: s, length: e - s))
    }

    public static func handleIndent(in text: String, selection: NSRange, outdent: Bool) -> MarkdownEditResult? {
        let res: OptionalEditPayload = LayoutKernel.reduce("md_handle_indent", [
            "text": text,
            "selectionStart": selection.location,
            "selectionEnd": selection.location + selection.length,
            "outdent": outdent,
        ])
        guard res.handled, let updated = res.text, let s = res.selectionStart, let e = res.selectionEnd else {
            return nil
        }
        return MarkdownEditResult(text: updated, selectedRange: NSRange(location: s, length: e - s))
    }

    public static func toggleTaskAtOffset(_ utf16Offset: Int, in text: String) -> MarkdownEditResult? {
        guard utf16Offset >= 0 else { return nil }
        let res: OptionalEditPayload = LayoutKernel.reduce("md_toggle_task", [
            "text": text,
            "offset": utf16Offset,
        ])
        guard res.handled, let updated = res.text, let s = res.selectionStart, let e = res.selectionEnd else {
            return nil
        }
        return MarkdownEditResult(text: updated, selectedRange: NSRange(location: s, length: e - s))
    }
}

// MARK: - Document Model & Persistence Store

public struct EditorDocument: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var content: String
    public var filePath: String?
    public var savedContent: String?
    public var mode: MarkdownEditMode
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String = "",
        content: String = "",
        filePath: String? = nil,
        savedContent: String? = nil,
        mode: MarkdownEditMode = .livePreview,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.content = content
        self.filePath = filePath
        self.savedContent = savedContent
        self.mode = mode
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// True when bound to a file on disk and modified since last save.
    public var hasUnsavedFileChanges: Bool {
        guard filePath != nil else { return false }
        return content != (savedContent ?? "")
    }

    /// True when this is an unsaved draft with content or a modified bound file.
    public var isDirty: Bool {
        if filePath != nil { return hasUnsavedFileChanges }
        return !content.isEmpty
    }

    /// Human-readable tab title: filename -> explicit title -> first heading/line -> fallback.
    public var displayTitle: String {
        if let filePath, !filePath.isEmpty {
            let base = (filePath as NSString).lastPathComponent
            if !base.isEmpty { return base }
        }
        let explicit = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return explicit }
        for rawLine in content.split(separator: "\n", maxSplits: 12, omittingEmptySubsequences: true) {
            var line = String(rawLine).trimmingCharacters(in: .whitespaces)
            while line.hasPrefix("#") || line.hasPrefix(">") || line.hasPrefix("-") || line.hasPrefix("*") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if !line.isEmpty {
                return line.count > 28 ? String(line.prefix(28)) + "…" : line
            }
        }
        return "未命名文档"
    }
}

public struct EditorLedger: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var documents: [EditorDocument] = []
    public var selectedID: UUID?

    public init(version: Int = 1, documents: [EditorDocument] = [], selectedID: UUID? = nil) {
        self.version = version
        self.documents = documents
        self.selectedID = selectedID
    }
}

public struct EditorStoreError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

/// Persists multi-tab editor drafts in `$TEXO_HOME/editor-documents.json` and handles local file I/O.
public struct EditorDocumentStore: Sendable {
    public static let maxLocalFileBytes = 4 * 1024 * 1024
    public let url: URL

    public init(url: URL = URL(fileURLWithPath: Paths.root()).appendingPathComponent("editor-documents.json")) {
        self.url = url
    }

    public func loadLedger() throws -> EditorLedger {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return EditorLedger()
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw EditorStoreError(L10n.tr("Could not read the editor draft: %@", error.localizedDescription))
        }
        guard !data.isEmpty else { return EditorLedger() }
        let ledger: EditorLedger
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            ledger = try decoder.decode(EditorLedger.self, from: data)
        } catch {
            throw EditorStoreError(L10n.tr("The draft file is damaged. The original is preserved at %@.", url.path))
        }
        guard ledger.version == 1 else {
            throw EditorStoreError(L10n.tr("This draft comes from a newer Texo version. Update Texo and try again."))
        }
        return ledger
    }

    public func saveLedger(_ ledger: EditorLedger) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(ledger)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: tmp, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }

    public func readLocalFile(at path: String) throws -> String {
        let normalized = Files.normalize(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir) else {
            throw EditorStoreError(L10n.tr("File not found: %@", normalized))
        }
        guard !isDir.boolValue else {
            throw EditorStoreError(L10n.tr("Cannot edit a folder: %@", normalized))
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: normalized)
        if let size = (attrs[.size] as? NSNumber)?.intValue, size > Self.maxLocalFileBytes {
            throw EditorStoreError(L10n.tr("This file exceeds the 4 MB limit for the built-in editor."))
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: normalized))
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        if let text = String(data: data, encoding: .utf16) {
            return text
        }
        throw EditorStoreError(L10n.tr("The editor requires a UTF-8 text file."))
    }

    public func writeLocalFile(_ content: String, to path: String) throws {
        let normalized = Files.normalize(path)
        let targetURL = URL(fileURLWithPath: normalized)
        let dir = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = content.data(using: .utf8) else {
            throw EditorStoreError(L10n.tr("Could not encode UTF-8 text."))
        }
        try data.write(to: targetURL, options: .atomic)
    }
}


public enum DocumentFiles {
    public static func directory(root: String = Paths.root()) -> URL {
        URL(fileURLWithPath: root).appendingPathComponent("documents", isDirectory: true)
    }

    public static func uniqueURL(in directory: URL, base: String, ext: String = "md") -> URL {
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var url = directory.appendingPathComponent(base + suffix)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base) \(number)\(suffix)")
            number += 1
        }
        return url
    }

    public static func safeBase(_ title: String) -> String {
        var base = title.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.hasSuffix("…") { base.removeLast() }
        while base.hasPrefix(".") { base.removeFirst() }
        if base.count > 60 { base = String(base.prefix(60)) }
        return base.isEmpty || base == "未命名文档" ? "未命名" : base
    }
}

///
///
public enum EditorDraftMigration {
    public struct Outcome: Equatable, Sendable {
        public var written: [String] = []
        public var ledgerMovedTo: String?
        public var error: String?
        public init(written: [String] = [], ledgerMovedTo: String? = nil, error: String? = nil) {
            self.written = written
            self.ledgerMovedTo = ledgerMovedTo
            self.error = error
        }
    }

    public static func run(
        store: EditorDocumentStore = EditorDocumentStore(),
        documents directory: URL = DocumentFiles.directory()
    ) -> Outcome {
        var outcome = Outcome()
        guard FileManager.default.fileExists(atPath: store.url.path) else { return outcome }
        let ledger: EditorLedger
        do { ledger = try store.loadLedger() } catch {
            outcome.error = error.localizedDescription
            return outcome
        }
        var written: [URL] = []
        do {
            for document in ledger.documents where document.isDirty
                && !(document.filePath == nil && document.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let target: URL
                if let path = document.filePath, !path.isEmpty {
                    let name = (path as NSString).lastPathComponent
                    let ext = (name as NSString).pathExtension
                    let stem = (name as NSString).deletingPathExtension
                    target = DocumentFiles.uniqueURL(
                        in: directory, base: DocumentFiles.safeBase(stem) + "（未保存的修改）", ext: ext)
                } else {
                    target = DocumentFiles.uniqueURL(in: directory, base: DocumentFiles.safeBase(document.displayTitle))
                }
                guard let data = document.content.data(using: .utf8) else {
                    throw EditorStoreError(L10n.tr("Could not encode %@ as UTF-8 text.", document.displayTitle))
                }
                try data.write(to: target, options: .withoutOverwriting)
                written.append(target)
            }
            var moved = store.url.deletingLastPathComponent().appendingPathComponent("editor-documents.migrated.json")
            if FileManager.default.fileExists(atPath: moved.path) {
                moved = store.url.deletingLastPathComponent()
                    .appendingPathComponent("editor-documents.migrated-\(Int(Date().timeIntervalSince1970)).json")
            }
            try FileManager.default.moveItem(at: store.url, to: moved)
            outcome.written = written.map(\.path)
            outcome.ledgerMovedTo = moved.path
        } catch {
            for url in written { try? FileManager.default.removeItem(at: url) }
            outcome.error = error.localizedDescription
        }
        return outcome
    }
}
