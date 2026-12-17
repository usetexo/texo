import AppKit
import TexoCore
import Foundation
import OSLog
import SwiftUI
import CEFBridge

///
///
///
///
///
@MainActor
final class WebDownloads: NSObject, ObservableObject {
    private static let logger = Logger(
        subsystem: "com.usetexo.app", category: "WebDownloads"
    )

    static let shared = WebDownloads()

    @Published private(set) var items: [Item] = []
    @Published private(set) var openRequests = 0

    let directory: URL

    private var cancelled: Set<UUID> = []
    private var chromiumIdentities: [UInt32: UUID] = [:]
    private var chromiumLive: [UUID: CTXChromiumDownload] = [:]
    // Presentation may say cancelled (and the row may be cleared) before the
    // engine has actually finished cancellation. Keep the original identity
    // with the accepted object until its own terminal callback.
    private struct AcceptedOrigin { let source: SourceIdentity? }
    private var acceptedOrigins: [UUID: AcceptedOrigin] = [:]

    init(directory: URL? = nil) {
        self.directory = directory
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        super.init()
    }

    struct SourceIdentity: Equatable {
        let profile:String
        let authority:BrowserAuthority
        let ownerEpoch:String
        let ownerResource:String
        let engine:String
    }
    struct Item: Identifiable, Equatable {
        let id: UUID
        ///
        let sessionID: String
        /// Captured at the original pane construction/adoption. Never rebuild
        /// this from a session's later profile, focused account or transferred UI.
        let origin:SourceIdentity?
        var filename: String
        var source: String
        var destination: URL?
        var state: State
        var received: Int64 = 0
        var total: Int64 = -1

        init(id:UUID,sessionID:String,origin:SourceIdentity?=nil,filename:String,source:String,destination:URL?=nil,state:State,received:Int64=0,total:Int64 = -1) {
            self.id=id;self.sessionID=sessionID;self.origin=origin;self.filename=filename;self.source=source;self.destination=destination;self.state=state;self.received=received;self.total=total
        }

        enum State: Equatable {
            case running
            case finished
            case cancelled
            case failed(String)
        }

        var isRunning: Bool { state == .running }

        var fraction: Double? {
            guard total > 0 else { return nil }
            return min(1, max(0, Double(received) / Double(total)))
        }
    }


    var hasRunning: Bool { items.contains(where: \.isRunning) }
    var runningCount: Int { items.count(where: \.isRunning) }

    ///
    func hasRunning(inSession id: String) -> Bool {
        items.contains { $0.isRunning && $0.sessionID == id }
    }
    func hasRunning(profile:String) -> Bool {
        let profile = profile.lowercased()
        return acceptedOrigins.values.contains { $0.source == nil || $0.source?.profile.lowercased() == profile }
            || items.contains { $0.isRunning && ($0.origin == nil || $0.origin?.profile.lowercased() == profile) }
    }

    var overallFraction: Double? {
        let running = items.filter(\.isRunning)
        guard !running.isEmpty, running.allSatisfy({ $0.total > 0 }) else { return nil }
        let total = running.reduce(Int64(0)) { $0 + $1.total }
        let received = running.reduce(Int64(0)) { $0 + $1.received }
        guard total > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(total)))
    }


    ///
    /// See [`update(_:)`].
    func adopt(_ download: CTXChromiumDownload, from sessionID: String,origin:SourceIdentity?=nil) {
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
        } catch {
            Self.logger.error(
                "下载目录建不出来：\(error.localizedDescription, privacy: .public)"
            )
            download.cancel()
            return
        }
        let id = UUID()
        let destination = vacantURL(named: Self.sanitize(download.suggestedName))
        items.insert(
            Item(
                id: id,
                sessionID: sessionID,
                origin:origin,
                filename: destination.lastPathComponent,
                source: download.url,
                destination: destination,
                state: .running,
                received: download.receivedBytes,
                total: download.totalBytes > 0 ? download.totalBytes : -1
            ),
            at: 0
        )
        chromiumIdentities[download.identifier] = id
        chromiumLive[id] = download
        acceptedOrigins[id] = AcceptedOrigin(source: origin)
        trim()
        openRequests += 1
        download.accept(toPath: destination.path)
        Self.logger.notice("开始下载 \(download.url, privacy: .public)")
    }

    func update(_ download: CTXChromiumDownload) {
        guard let id = chromiumIdentities[download.identifier] else { return }
        let finished = download.isComplete || download.isCanceled || download.isInterrupted
        update(id) { item in
            item.received = download.receivedBytes
            item.total = download.totalBytes > 0 ? download.totalBytes : -1
            if download.isComplete {
                item.state = .finished
                if item.total <= 0 { item.total = item.received }
            } else if download.isCanceled {
                item.state = .cancelled
            } else if download.isInterrupted {
                item.state = .failed(L10n.tr("Download interrupted"))
            }
        }
        if finished {
            cancelled.remove(id)
            chromiumIdentities.removeValue(forKey: download.identifier)
            chromiumLive.removeValue(forKey: id)
            acceptedOrigins.removeValue(forKey: id)
            if download.isComplete {
                Self.logger.notice("下载完成 \(self.items.first(where: { $0.id == id })?.filename ?? "", privacy: .public)")
            }
        }
    }

    func cancel(_ id: UUID) {
        guard let download = chromiumLive[id] else { return }
        cancelled.insert(id)
        update(id) { $0.state = .cancelled }
        download.cancel()
    }

    func reveal(_ item: Item) {
        guard let url = item.destination, FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func open(_ item: Item) {
        guard let url = item.destination, FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    ///
    func revealDirectory() {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }

    func clearFinished() {
        items.removeAll { !$0.isRunning }
    }

    func seedForShot(_ preview: [Item]) {
        items = preview
    }

    private static let limit = 50

    private func trim() {
        guard items.count > Self.limit else { return }
        var keep: [Item] = []
        for item in items where keep.count < Self.limit || item.isRunning {
            keep.append(item)
        }
        items = keep
    }


    ///
    static func sanitize(_ suggested: String) -> String {
        var name = suggested
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = L10n.tr("Downloaded file") }
        let ext = (name as NSString).pathExtension
        var stem = (name as NSString).deletingPathExtension
        while stem.utf8.count + ext.utf8.count + 1 > 250, !stem.isEmpty {
            stem.removeLast()
        }
        if stem.isEmpty { stem = L10n.tr("Downloaded file") }
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    ///
    ///
    private func vacantURL(named name: String) -> URL {
        let fm = FileManager.default
        let first = directory.appendingPathComponent(name)
        guard fm.fileExists(atPath: first.path) else { return first }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for n in 2 ... 999 {
            let candidate = directory.appendingPathComponent(
                ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            )
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        let unique = UUID().uuidString.prefix(8)
        return directory.appendingPathComponent(
            ext.isEmpty ? "\(stem) \(unique)" : "\(stem) \(unique).\(ext)"
        )
    }


    private func update(_ id: UUID, _ mutate: (inout Item) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[i])
    }
}


///
///
///
///
struct WebDownloadsControl: View {
    @ObservedObject var downloads: WebDownloads
    var isActive: Bool = true

    let source: WebPaneView
    @State private var anchor = WebDownloadAnchor()
    @State private var showing = false

    var body: some View {
        WebToolbar(source: source, pane: source.pane, downloads: downloads, anchor: anchor) { showing.toggle() }
        .onChange(of: downloads.openRequests) { _, _ in
            guard isActive else { return }
            showing = true
        }
        .onChange(of: isActive) { _, active in
            if !active { showing = false }
        }
        .popover(isPresented: $showing, attachmentAnchor: .rect(.rect(anchor.frame)), arrowEdge: .bottom) {
            WebDownloadsList(downloads: downloads)
        }
    }
}

struct WebDownloadsList: View {
    @ObservedObject var downloads: WebDownloads

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if downloads.items.isEmpty {
                empty
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(downloads.items) { item in
                            WebDownloadRow(downloads: downloads, item: item)
                            if item.id != downloads.items.last?.id {
                                Divider().padding(.leading, 40)
                            }
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 340)
    }

    ///
    private var empty: some View {
        Button { downloads.revealDirectory() } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: AppTheme.IconSize.md))
                    .foregroundStyle(AppTheme.mutedText)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("Open downloads folder in Finder"))
                        .font(.system(size: MacType.secondary))
                        .foregroundStyle(AppTheme.text)
                    Text(L10n.tr("No downloads this session"))
                        .font(.system(size: MacType.footnote))
                        .foregroundStyle(AppTheme.mutedText)
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, DesignTokens.Space.small)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var header: some View {
        HStack {
            Text(L10n.tr("Downloads"))
                .font(.system(size: MacType.secondary, weight: .semibold))
                .foregroundStyle(AppTheme.text)
            Spacer()
            Text(downloads.directory.path.replacingOccurrences(
                of: NSHomeDirectory(), with: "~"
            ))
            .font(.system(size: MacType.footnote))
            .foregroundStyle(AppTheme.mutedText)
            .lineLimit(1)
            .truncationMode(.head)
            if downloads.items.contains(where: { !$0.isRunning }) {
                NativeControlMount(make: { NativeCompactTextButton(title: "Clear") }) { button in
                    button.toolTip = L10n.tr("Clear this list. Downloaded files stay on disk.")
                    button.onPress = {
                        guard EditConfirmation.ask(L10n.tr("Clear finished downloads?"), detail: L10n.tr("Files stay in the downloads folder. Active transfers continue."), action: "Clear") else { return }
                        downloads.clearFinished()
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, DesignTokens.Space.small)
    }
}

private struct WebDownloadRow: View {
    @ObservedObject var downloads: WebDownloads
    let item: WebDownloads.Item

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: AppTheme.IconSize.md))
                .foregroundStyle(tint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.filename)
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(status)
                    .font(.system(size: MacType.footnote))
                    .foregroundStyle(item.isFailed ? AppTheme.stateFailed : AppTheme.mutedText)
                    .lineLimit(2)
                if item.isRunning, let fraction = item.fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 4)
            actions
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { downloads.reveal(item) }
    }

    @ViewBuilder
    private var actions: some View {
        if item.isRunning {
            iconButton("xmark.circle", help: "Cancel") { downloads.cancel(item.id) }
        } else if case .finished = item.state {
            iconButton("magnifyingglass", help: L10n.tr("Show in Finder")) { downloads.reveal(item) }
            iconButton("arrow.up.forward.app", help: "Open") { downloads.open(item) }
        }
    }

    private func iconButton(
        _ symbol: String, help: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: MacType.secondary))
        }
        .buttonStyle(.plain)
        .foregroundStyle(AppTheme.mutedText)
        .help(help)
    }

    private var icon: String {
        switch item.state {
        case .running: "arrow.down.circle"
        case .finished: "doc"
        case .cancelled: "slash.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private var tint: Color {
        switch item.state {
        case .running: AppTheme.accent
        case .finished: AppTheme.mutedText
        case .cancelled: AppTheme.mutedText
        case .failed: AppTheme.stateFailed
        }
    }

    private var status: String {
        switch item.state {
        case .running:
            if item.total > 0 {
                return "\(Files.humanSize(Int(item.received))) / \(Files.humanSize(Int(item.total)))"
            }
            return item.received > 0 ? L10n.tr("Received %@", Files.humanSize(Int(item.received))) : L10n.tr("Starting…")
        case .finished:
            return item.total > 0 ? Files.humanSize(Int(item.total)) : "Completed"
        case .cancelled:
            return "Cancelled"
        case let .failed(reason):
            return reason
        }
    }
}

private extension WebDownloads.Item {
    var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }
}
