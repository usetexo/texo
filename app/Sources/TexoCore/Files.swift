import Foundation

///
public enum Files {
    public static let previewLimit = 256 * 1024

    public static let markdownPreviewLimit = 8 * 1024 * 1024

    public static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]

    public nonisolated static func isMarkdown(_ name: String) -> Bool {
        markdownExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    public nonisolated static func previewLimit(for name: String) -> Int {
        isMarkdown(name) ? markdownPreviewLimit : previewLimit
    }


    ///
    public nonisolated static func list(_ directory: String) throws -> [FileEntry] {
        //
        //
        //
        let names = try FileManager.default.contentsOfDirectory(atPath: directory)
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
            .isHiddenKey,
        ]
        let base = normalize(directory)
        let prefix = base == "/" ? "/" : base + "/"
        return names.map { name in
            let path = prefix + name
            return entry(path: path, keys: keys)
        }
    }

    private nonisolated static func entry(path: String, keys: Set<URLResourceKey>) -> FileEntry {
        let name = (path as NSString).lastPathComponent
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys)
        return FileEntry(
            path: path,
            name: name,
            isDirectory: values?.isDirectory ?? false,
            isSymlink: values?.isSymbolicLink ?? false,
            size: values?.fileSize ?? 0,
            modified: values?.contentModificationDate ?? .distantPast,
            isHidden: (values?.isHidden ?? false) || name.hasPrefix(".")
        )
    }

    nonisolated static func preview(at path: String) -> FilePreview? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return preview(of: entry(path: path, keys: [.isDirectoryKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey, .isHiddenKey]))
    }

    ///
    public nonisolated static func arrange(
        _ entries: [FileEntry], showsHidden: Bool
    ) -> [FileEntry] {
        entries
            .filter { showsHidden || !$0.isHidden }
            .sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
    }


    public nonisolated static func parent(of path: String) -> String? {
        let trimmed = normalize(path)
        guard trimmed != "/" else { return nil }
        let up = (trimmed as NSString).deletingLastPathComponent
        return up.isEmpty ? "/" : up
    }

    public nonisolated static func normalize(_ path: String) -> String {
        var p = path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    public nonisolated static func isInside(_ path: String, root: String) -> Bool {
        let (path, root) = (normalize(path), normalize(root))
        if path == root { return true }
        return path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    public nonisolated static func breadcrumbs(from root: String, to path: String) -> [FileEntry] {
        let (root, path) = (normalize(root), normalize(path))
        guard isInside(path, root: root) else {
            return [FileEntry(directory: path, name: (path as NSString).lastPathComponent)]
        }
        var chain: [String] = []
        var cursor = path
        while cursor != root, let up = parent(of: cursor) {
            chain.append(cursor)
            cursor = up
        }
        chain.append(root)
        return chain.reversed().map { p in
            FileEntry(directory: p, name: displayName(of: p))
        }
    }

    public nonisolated static func displayName(of path: String) -> String {
        let path = normalize(path)
        if path == NSHomeDirectory() { return "~" }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? "/" : name
    }

    public nonisolated static func shortenHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    public nonisolated static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && isDirectory.boolValue
    }

    ///
    public nonisolated static func directory(containing path: String) -> String {
        if isDirectory(path) { return normalize(path) }
        return parent(of: path) ?? normalize(path)
    }


    ///
    public nonisolated static func classify(
        name: String, size: Int, head: Data
    ) -> FilePreview {
        if size == 0 { return .empty }
        let ext = (name as NSString).pathExtension.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if wordExtensions.contains(ext) { return .word }
        if size > previewLimit(for: name) { return .tooLarge(size: size) }
        if head.contains(0) { return .binary(size: size) }
        guard let text = String(data: head, encoding: .utf8) else { return .binary(size: size) }
        return .text(text)
    }

    public nonisolated static func preview(of entry: FileEntry) -> FilePreview {
        if entry.isDirectory {
            let count = (try? list(entry.path).count) ?? 0
            return .directory(count: count)
        }
        guard let handle = FileHandle(forReadingAtPath: entry.path) else {
            return .unreadable("读不了这个文件")
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: previewLimit(for: entry.name))) ?? Data()
        return classify(name: entry.name, size: entry.size, head: head)
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "heif", "tiff", "tif", "bmp", "webp", "icns", "ico",
    ]

    private static let wordExtensions: Set<String> = ["doc", "docx"]

    private static let textLinkExtensions: Set<String> = [
        "txt", "log", "csv", "json", "xml", "yaml", "yml", "toml", "diff", "patch",
        "swift", "kt", "java", "rs", "go", "py", "js", "jsx", "ts", "tsx", "css", "vue",
    ]

    static func hasKnownFileExtension(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return markdownExtensions.contains(ext) || renderedExtensions.contains(ext)
            || imageExtensions.contains(ext) || mediaExtensions.contains(ext)
            || wordExtensions.contains(ext) || textLinkExtensions.contains(ext)
    }


    ///
    /// See [`openTarget(path:)`].
    ///
    ///
    ///
    ///
    public nonisolated static func openTarget(name: String, preview: FilePreview) -> FileOpenTarget {
        if case .directory = preview { return .files }
        let ext = (name as NSString).pathExtension.lowercased()
        if wordExtensions.contains(ext) {
            if case .unreadable = preview { return .web }
            return .files
        }
        if renderedExtensions.contains(ext) { return .web }
        if mediaExtensions.contains(ext) { return .web }
        if imageExtensions.contains(ext) { return .web }
        switch preview {
        case .text, .empty, .word: return .files
        case .image: return .web
        case .unreadable: return .web
        case .tooLarge: return .web
        case .binary: return .system
        case .directory: return .files
        }
    }

    public nonisolated static func openTarget(path: String) -> FileOpenTarget {
        let name = (path as NSString).lastPathComponent
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        guard exists else { return openTarget(name: name, preview: .unreadable("找不到这个文件")) }
        if isDirectory.boolValue {
            return openTarget(name: name, preview: .directory(count: 0))
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
        let entry = FileEntry(path: path, name: name, isDirectory: false, size: size)
        return openTarget(name: name, preview: preview(of: entry))
    }


    ///
    ///
    public nonisolated static func splitLocation(_ path: String, fragment: String? = nil) -> FileLocation {
        if let fragment, let line = fragmentLine(fragment) {
            return FileLocation(path: path, line: line)
        }
        if let hash = path.lastIndex(of: "#"),
           let line = fragmentLine(String(path[path.index(after: hash)...])),
           hash != path.startIndex
        {
            return FileLocation(path: String(path[..<hash]), line: line)
        }
        guard let match = path.wholeMatch(of: /(?<file>.*?[^\/:]):(?<line>\d+)(?:[:\-]\d+)?/),
              let line = Int(match.output.line), line > 0
        else { return FileLocation(path: path, line: nil) }
        return FileLocation(path: String(match.output.file), line: line)
    }

    ///
    public nonisolated static func locate(path: String, fragment: String? = nil) -> FileLocation {
        let manager = FileManager.default
        if manager.fileExists(atPath: path) {
            return FileLocation(path: path, line: fragment.flatMap(fragmentLine))
        }
        let split = splitLocation(path, fragment: fragment)
        guard split.path != path, manager.fileExists(atPath: split.path) else {
            return FileLocation(path: path, line: nil)
        }
        return split
    }

    private nonisolated static func fragmentLine(_ fragment: String) -> Int? {
        guard let match = fragment.wholeMatch(of: /L(?<line>\d+)(?:C\d+)?(?:-L?\d+(?:C\d+)?)?/),
              let line = Int(match.output.line), line > 0
        else { return nil }
        return line
    }

    private static let renderedExtensions: Set<String> = [
        "html", "htm", "xhtml", "svg", "pdf",
    ]

    private static let mediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "webm", "mkv", "mp3", "m4a", "aac", "wav", "flac",
        "heic", "heif",
    ]


    public nonisolated static func humanSize(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(bytes) / 1024
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return value >= 10
            ? String(format: "%.0f %@", value, units[unit])
            : String(format: "%.1f %@", value, units[unit])
    }
}

public struct FileEntry: Identifiable, Equatable, Sendable {
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let size: Int
    public let modified: Date
    public let isHidden: Bool

    public var id: String { path }

    public init(
        path: String, name: String, isDirectory: Bool, isSymlink: Bool = false,
        size: Int = 0, modified: Date = .distantPast, isHidden: Bool = false
    ) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.modified = modified
        self.isHidden = isHidden
    }

    init(directory path: String, name: String) {
        self.init(path: path, name: name, isDirectory: true)
    }
}

public enum FileOpenTarget: Equatable, Sendable {
    case files
    case web
    case system
}

public enum FilePreview: Equatable, Sendable {
    case empty
    case text(String)
    case image
    case word
    case binary(size: Int)
    case tooLarge(size: Int)
    case directory(count: Int)
    case unreadable(String)
}

public struct FileLocation: Equatable, Sendable {
    public var path: String
    public var line: Int?

    public init(path: String, line: Int?) {
        self.path = path
        self.line = line
    }
}

public struct LineRequest: Equatable, Sendable {
    public let line: Int
    public let serial: Int
}

///
@MainActor
public final class FileBrowser: ObservableObject {
    public let root: String

    @Published public private(set) var directory: String
    @Published public private(set) var entries: [FileEntry] = []
    @Published public private(set) var failure: String?
    @Published public private(set) var selected: String?
    @Published public private(set) var preview: FilePreview?

    ///
    ///
    ///
    ///
    @Published public private(set) var viewing: String?

    @Published public private(set) var lineRequest: LineRequest?
    private var lineSerial = 0

    @Published public var showsHidden = false {
        didSet {
            if showsHidden != oldValue {
                arrange()
                if let selected, !entries.contains(where: { $0.path == selected }) {
                    self.selected = nil; preview = nil; viewing = nil
                }
            }
        }
    }

    private var raw: [FileEntry] = []
    public private(set) var listingReadCount = 0
    public private(set) var previewReadCount = 0
    private var refreshTask: Task<Void, Never>?
    private var refreshID: UUID?
    private var refreshDirectory: String?
    private var refreshPending = false

    private var pendingSelection: String?

    public init(path: String, line: Int? = nil) {
        let directory = Files.directory(containing: path)
        root = directory
        self.directory = directory
        if Files.normalize(path) != directory {
            pendingSelection = path
            viewing = path
            if let line { reveal(line: line) }
        }
    }

    public func reveal(line: Int) {
        lineSerial += 1
        lineRequest = LineRequest(line: line, serial: lineSerial)
    }

    public var canGoUp: Bool { Files.normalize(directory) != Files.normalize(root) }

    public var breadcrumbs: [FileEntry] { Files.breadcrumbs(from: root, to: directory) }

    public var selectedEntry: FileEntry? { entries.first { $0.path == selected } }

    /// Subscription lifetime follows the visible panel. Native notifications
    /// coalesce bursts; FileActivity's shared reconciliation covers missed events.
    public func observe(activity: FileActivity = .shared) async {
        let directory = directory, viewed = viewing
        let changes = viewed.map { activity.changes(files: [URL(fileURLWithPath: $0)], minimumInterval: 0.5) }
            ?? activity.changes(directories: [URL(fileURLWithPath: directory)], minimumInterval: 0.5)
        for await _ in changes {
            guard !Task.isCancelled, self.directory == directory, viewing == viewed else { return }
            if let viewed, pendingSelection == nil, selected == viewed { await refreshViewing(viewed) }
            else { await refresh() }
        }
    }

    private func arrange() {
        let next = Files.arrange(raw, showsHidden: showsHidden)
        if entries != next { entries = next }
    }

    private func refreshViewing(_ path: String) async {
        previewReadCount += 1
        let next = await Task.detached(priority: .utility) { Files.preview(at: path) }.value
        guard !Task.isCancelled, viewing == path, selected == path else { return }
        if let next {
            if preview != next { preview = next }
        } else {
            selected = nil; preview = nil; viewing = nil
        }
    }

    ///
    public func refresh() async {
        if let refreshTask, refreshDirectory == directory {
            refreshPending = true
            await refreshTask.value
            return
        }
        refreshTask?.cancel()
        let id = UUID(), directory = directory
        refreshID = id; refreshDirectory = directory; refreshPending = true
        let task = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.directory == directory, self.refreshPending {
                self.refreshPending = false
                await self.refreshOnce()
            }
            if self.refreshID == id {
                self.refreshTask = nil; self.refreshID = nil; self.refreshDirectory = nil
            }
        }
        refreshTask = task
        await task.value
    }

    private func refreshOnce() async {
        let directory = self.directory
        listingReadCount += 1
        let listed = await Task.detached(priority: .utility) { () -> Listing in
            do {
                return .ok(try Files.list(directory))
            } catch {
                return .failed(Self.describe(error))
            }
        }.value
        guard !Task.isCancelled, directory == self.directory else { return }

        switch listed {
        case let .ok(items):
            raw = items
            if failure != nil { failure = nil }
        case let .failed(message):
            raw = []
            if failure != message { failure = message }
        }
        arrange()

        if let pending = pendingSelection {
            pendingSelection = nil
            if let hit = raw.first(where: { Files.normalize($0.path) == Files.normalize(pending) }) {
                if hit.isHidden, !showsHidden { showsHidden = true }
                await select(hit)
                return
            }
        }
        if let selected, !entries.contains(where: { $0.path == selected }) {
            self.selected = nil
            preview = nil
            viewing = nil
        } else if selected != nil {
            await loadPreview()
        }
    }

    public func select(_ entry: FileEntry) async {
        selected = entry.path
        await loadPreview()
    }

    ///
    public func open(_ entry: FileEntry) async {
        guard entry.isDirectory else {
            lineRequest = nil
            await select(entry)
            viewing = entry.path
            return
        }
        await go(to: entry.path)
    }

    public func closeViewing() {
        viewing = nil
        lineRequest = nil
    }

    public func goUp() async {
        guard canGoUp, let up = Files.parent(of: directory) else { return }
        let leaving = Files.normalize(directory)
        await go(to: up)
        if let hit = entries.first(where: { Files.normalize($0.path) == leaving } ) {
            await select(hit)
        }
    }

    public func go(to path: String) async {
        let target = Files.normalize(path)
        guard Files.isInside(target, root: root) else { return }
        guard target != Files.normalize(directory) else { return }
        directory = target
        selected = nil
        preview = nil
        viewing = nil
        lineRequest = nil
        raw = []
        entries = []
        await refresh()
    }

    private func loadPreview() async {
        guard let entry = selectedEntry else {
            preview = nil
            return
        }
        let path = entry.path
        previewReadCount += 1
        let loaded = await Task.detached(priority: .userInitiated) {
            Files.preview(of: entry)
        }.value
        guard !Task.isCancelled, selected == path else { return }
        if preview != loaded { preview = loaded }
    }

    private enum Listing: Sendable {
        case ok([FileEntry])
        case failed(String)
    }

    private nonisolated static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return switch ns.code {
        case NSFileReadNoPermissionError: "没有权限读这个目录"
        case NSFileReadNoSuchFileError: "这个目录不在了"
        default: ns.localizedDescription
        }
    }
}

public extension Array where Element == Session {
    ///
    ///
    func fileSession(at path: String) -> Session? {
        let target = Files.normalize(URL(fileURLWithPath: path).standardizedFileURL.path)
        return first { session in
            guard case let .file(open) = session.kind, !session.archived else { return false }
            return Files.normalize(URL(fileURLWithPath: open).standardizedFileURL.path) == target
        }
    }
}

public extension Session {
    ///
    var directory: String? {
        switch kind {
        case let .terminal(_, cwd, _, _): cwd.isEmpty ? nil : cwd
        case let .agentStream(_, cwd, _, _): cwd.isEmpty ? nil : cwd
        case let .file(path): Files.directory(containing: path)
        case .web, .page: nil
        }
    }
}
