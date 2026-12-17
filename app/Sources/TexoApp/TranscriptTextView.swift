import AppKit
import TexoCore
import SwiftUI

///
///
///
struct TranscriptTextView: NSViewRepresentable {
    let model: AgentStreamModel
    var layout = AgentTranscriptLayout()
    var revision: UInt64 = 0
    var expanded: Expanded = .init()
    var onToggle: (Toggle) -> Void = { _ in }
    var onOpenImage: (AgentImagePreviewItem) -> Void = { _ in }
    var bodySize: CGFloat = 14
    var foreground: NSColor = .textColor

    struct Expanded: Equatable {
        var groups: [UInt64: Bool] = [:]
        var tools: [UInt64: Bool] = [:]
        var reasoning: [UInt64: Bool] = [:]
        var plans: [UInt64: Bool] = [:]
        var subtasks: [UInt64: Bool] = [:]
        var subtaskDetails: [String: Bool] = [:]
        var subtaskInstructions: [String: Bool] = [:]
    }

    enum Toggle: Equatable {
        case group(UInt64)
        case tool(UInt64)
        case reasoning(UInt64)
        case plan(UInt64)
        case subtasks(UInt64)
        case subtask(UInt64, Int)
        case subtaskInstructions(UInt64, Int)
        case image(String)
        case link(String)
    }

    static func url(for toggle: Toggle) -> URL? {
        switch toggle {
        case .group(let id): URL(string: "texo-group://\(id)")
        case .tool(let id): URL(string: "texo-tool://\(id)")
        case .reasoning(let id): URL(string: "texo-think://\(id)")
        case .plan(let id): URL(string: "texo-plan://\(id)")
        case .subtasks(let id): URL(string: "texo-subtasks://\(id)")
        case .subtask(let id, let task): URL(string: "texo-subtask://\(id)/\(task)")
        case .subtaskInstructions(let id, let task): URL(string: "texo-subtask-instructions://\(id)/\(task)")
        case .image(let id): URL(string: "texo-image://\(id)")
        case .link(let s): URL(string: s)
        }
    }

    static func toggle(for url: URL) -> Toggle? {
        let rest = url.host ?? ""
        switch url.scheme {
        case "texo-group": return UInt64(rest).map { .group($0) }
        case "texo-tool": return UInt64(rest).map { .tool($0) }
        case "texo-think": return UInt64(rest).map { .reasoning($0) }
        case "texo-plan": return UInt64(rest).map { .plan($0) }
        case "texo-subtasks": return UInt64(rest).map { .subtasks($0) }
        case "texo-subtask", "texo-subtask-instructions":
            guard let id = UInt64(rest), let task = Int(url.lastPathComponent) else { return nil }
            return url.scheme == "texo-subtask" ? .subtask(id, task) : .subtaskInstructions(id, task)
        case "texo-image": return .image(rest)
        default: return .link(url.absoluteString)
        }
    }
    var background: NSColor = .clear

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSScrollView {
        let scroll = TranscriptNativeScrollView()
        scroll.verticalScrollElasticity = .automatic
        let text = NSTextView(usingTextLayoutManager: true)
        text.minSize = NSSize(width: 0, height: 0)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.frame = NSRect(x: 0, y: 0, width: 600, height: 10)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = background != .clear
        text.backgroundColor = background
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainerInset = NSSize(width: 0, height: 8)
        text.linkTextAttributes = [.cursor: NSCursor.pointingHand]

        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        text.delegate = context.coordinator
        context.coordinator.text = text
        context.coordinator.model = model
        context.coordinator.layout = layout
        context.coordinator.watchScrolling(scroll)
        context.coordinator.onToggle = onToggle
        context.coordinator.onOpenImage = onOpenImage
        context.coordinator.apply(
            rows: model.displayRows, revision: revision, expanded: expanded, bodySize: bodySize,
            foreground: foreground
        )
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: NSViewRepresentableContext<Self>) {
        context.coordinator.onToggle = onToggle
        context.coordinator.onOpenImage = onOpenImage
        context.coordinator.apply(
            rows: model.displayRows, revision: revision, expanded: expanded, bodySize: bodySize,
            foreground: foreground
        )
    }

    func makeCoordinator() -> Keeper { Keeper() }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Keeper) {
        coordinator.stop()
    }

    @MainActor
    final class Keeper: NSObject, NSTextViewDelegate {
        var text: NSTextView?
        var model: AgentStreamModel?
        var layout: AgentTranscriptLayout?
        var onToggle: (Toggle) -> Void = { _ in }
        var onOpenImage: (AgentImagePreviewItem) -> Void = { _ in }
        static let remoteImageLoadScheme = "texo-load-remote-image"
        private var images: [AgentMarkdownImage: Result<NSImage, Error>] = [:]
        private var imageJobs: [AgentMarkdownImage: Task<Void, Never>] = [:]
        private var imageRows: [AgentMarkdownImage: Set<UInt64>] = [:]
        private var imageVersions: [UInt64: Int] = [:]
        private var approvedRemoteImages: Set<AgentMarkdownImage> = []
        private var pendingRemoteImages: [String: AgentMarkdownImage] = [:]
        private let localDetailsState = AgentMarkdownDetailsState()
        private var detailsState: AgentMarkdownDetailsState { model?.markdownDetailsState ?? localDetailsState }
        private var detailsDefaults: [UInt64: [String: Bool]] = [:]
        private var detailsVersions: [UInt64: Int] = [:]
        private var lastRender: (rows: [AgentTranscriptRow], revision: UInt64, expanded: Expanded, size: CGFloat, color: NSColor)?
        private var scrollController: TranscriptScrollController?

        func watchScrolling(_ scroll: NSScrollView) {
            guard scrollController == nil, let model, let layout else { return }
            let controller = TranscriptScrollController(model: model, atBottom: { [weak self, weak scroll] in
                guard let self, let scroll, let end = self.contentEndY() else { return false }
                return scroll.contentView.bounds.maxY >= end - 2
            })
            controller.captureAnchor = { [weak self] in
                guard let self else { return nil }
                return self.captureHistoryAnchor(validIDs: Set(self.placed.map { $0.mark.id }))
            }
            controller.canConfirmVisibleTail = { [weak self] in
                // TextKit can lay out a distant tail fragment in isolation.
                // Its provisional Y must not end reading or force tail layout
                // while restoring history near the top of a long document.
                guard let layout = self?.text?.textLayoutManager,
                      let content = layout.textContentManager,
                      let viewport = layout.textViewportLayoutController.viewportRange else { return false }
                return viewport.endLocation.compare(content.documentRange.endLocation) == .orderedSame
            }
            controller.anchorY = { [weak self] anchor in
                guard let self, let text = self.text, let location = self.characterLocation(for: anchor) else { return nil }
                return Self.historyCharacterY(location, in: text)
            }
            controller.anchorExists = { [weak self] id in self?.placed.contains(where: { $0.mark.id == id }) ?? false }
            controller.revealAnchor = { [weak self] anchor in
                guard let self, let text = self.text, let index = self.characterLocation(for: anchor),
                      let layout = text.textLayoutManager, let content = layout.textContentManager,
                      let location = content.location(content.documentRange.location, offsetBy: index) else { return }
                layout.textViewportLayoutController.relocateViewport(to: location)
            }
            controller.endY = { [weak self] in self?.contentEndY() }
            controller.hasMessages = { [weak self] in !(self?.model?.snapshots.isEmpty ?? true) }
            controller.revealEnd = { [weak self] in
                guard let text = self?.text, let length = text.textContentStorage?.textStorage?.length else { return }
                text.scrollRangeToVisible(NSRange(location: length, length: 0))
            }
            scrollController = controller
            layout.history.controller = controller
            (scroll as? TranscriptNativeScrollView)?.onWindowChanged = { [weak controller, weak scroll] in
                guard let controller, let scroll else { return }
                if scroll.window == nil { controller.stop() }
                else { controller.watch(scroll) }
            }
            controller.watch(scroll)
        }

        func stop() {
            imageJobs.values.forEach { $0.cancel() }
            imageJobs.removeAll()
            lastRender = nil
            scrollController?.stop()
            if layout?.history.controller === scrollController { layout?.history.controller = nil }
            scrollController = nil
        }

        func textView(_ view: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let storage = view.textStorage, charIndex < storage.length,
               let attachment = storage.attribute(.attachment, at: charIndex, effectiveRange: nil) as? AgentMarkdownImageAttachment,
               let image = attachment.image {
                let file = attachment.fileURL
                let name = attachment.name
                Task { @MainActor [weak self] in
                    let original: NSImage?
                    if let file { original = await AgentImageFileService().original(at: file) } else { original = nil }
                    self?.onOpenImage(AgentImagePreviewItem(image: original ?? image, name: name, fileURL: file))
                }
                return true
            }
            let url: URL? = (link as? URL) ?? (link as? String).flatMap { URL(string: $0) }
            if let url, url.scheme == Self.remoteImageLoadScheme,
               let token = url.host, let source = pendingRemoteImages[token] {
                approvedRemoteImages.insert(source)
                images.removeValue(forKey: source)
                for id in imageRows[source] ?? [] { imageVersions[id, default: 0] += 1 }
                if let last = lastRender {
                    apply(rows: last.rows, revision: last.revision, expanded: last.expanded, bodySize: last.size,
                          foreground: last.color)
                }
                return true
            }
            if let url, url.scheme == "texo-markdown-details", let row = UInt64(url.host ?? ""),
               let fallback = detailsDefaults[row]?[url.lastPathComponent], let lastRender {
                let key = url.lastPathComponent
                let stateKey = "\(row)/\(key)"
                layout?.preserveReadingPosition()
                detailsState.set(!detailsState.value(stateKey, default: fallback), for: stateKey)
                detailsVersions[row, default: 0] += 1
                apply(rows: lastRender.rows, revision: lastRender.revision, expanded: lastRender.expanded, bodySize: lastRender.size,
                      foreground: lastRender.color)
                return true
            }
            guard let url, let toggle = TranscriptTextView.toggle(for: url) else { return false }
            onToggle(toggle)
            return true
        }
        ///
        private struct Mark: Equatable {
            let id: UInt64
            let size: Int
            let open: Int
            var attention = CollapsedAttention()
            var expandedTools: [AgentStreamMessage]? = nil
            var plan: AgentTaskPlan? = nil
            var subtasks: AgentSubtasks? = nil
            var notification: TranscriptRowSnapshot.Notification? = nil
            var imageVersion: Int = 0
            var detailsVersion: Int = 0
            var deliveryStatus: AgentStreamMessage.DeliveryStatus? = nil
        }

        private var placed: [(mark: Mark, length: Int)] = []

        func apply(
            rows: [AgentTranscriptRow], revision: UInt64, expanded: Expanded, bodySize: CGFloat,
            foreground: NSColor
        ) {
            lastRender = (rows, revision, expanded, bodySize, foreground)
            guard let text, let storage = text.textContentStorage?.textStorage else { return }
            let notifications = model?.notificationPresentations(for: rows) ?? [:]
            let marks = rows.map {
                var mark = Mark(id: $0.id, size: Self.size(of: $0), open: Self.openness(of: $0, expanded), plan: Self.plan(of: $0), subtasks: Self.subtasks(of: $0), notification: notifications[$0.id], imageVersion: imageVersions[$0.id] ?? 0, detailsVersion: detailsVersions[$0.id] ?? 0, deliveryStatus: Self.deliveryStatus(of: $0))
                if case .tools(let group) = $0 {
                    mark.attention = AgentStreamModel.toolAttention(in: group.lazy.compactMap(\.tool))
                    if expanded.groups[$0.id] == true { mark.expandedTools = group }
                }
                return mark
            }

            var shared = 0
            while shared < placed.count, shared < marks.count,
                  placed[shared].mark == marks[shared] { shared += 1 }
            if shared == placed.count, shared == marks.count {
                scrollController?.contentChanged(revision: revision)
                return
            }

            let prefix = min(placed.prefix(shared).reduce(0) { $0 + $1.length }, storage.length)
            let tail = storage.length - prefix

            let replacement = NSMutableAttributedString()
            var lengths: [Int] = []
            for (index, row) in rows.dropFirst(shared).enumerated() {
                let piece = Self.render(row, expanded: expanded, bodySize: bodySize, foreground: foreground, attention: marks[shared + index].attention, notification: notifications[row.id],
                                        details: { key, fallback in
                    self.detailsDefaults[row.id, default: [:]][key] = fallback
                    return (self.detailsState.value("\(row.id)/\(key)", default: fallback),
                            URL(string: "texo-markdown-details://\(row.id)/\(key)"))
                }) { source, paragraph in
                    self.renderImage(source, rowID: row.id, size: bodySize, color: foreground, paragraph: paragraph)
                }
                let spaced = NSMutableAttributedString(attributedString: piece)
                Self.setBoundarySpacing(spaced, before: 0, after: AgentContentSpacing.component)
                lengths.append(spaced.length)
                replacement.append(spaced)
            }
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: prefix, length: tail), with: replacement)
            storage.endEditing()

            placed = Array(placed.prefix(shared))
            for (index, length) in lengths.enumerated() {
                placed.append((mark: marks[shared + index], length: length))
            }
            scrollController?.contentChanged(revision: revision)
        }

        private func renderImage(_ source: AgentMarkdownImage, rowID: UInt64, size: CGFloat, color: NSColor,
                                 paragraph: NSMutableParagraphStyle) -> NSAttributedString {
            imageRows[source, default: []].insert(rowID)
            let remote = model?.agentRemote
            let url = (try? source.resolvedURL(directory: model?.cwd, remote: remote)) ?? source.destination
            if case .success(let image)? = images[source] {
                let attachment = AgentMarkdownImageAttachment(image: image, name: source.name)
                attachment.fileURL = url.isFileURL && remote == nil ? url : nil
                let result = NSMutableAttributedString(attachment: attachment)
                result.addAttributes([.link: url, .paragraphStyle: paragraph], range: NSRange(location: 0, length: result.length))
                result.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph]))
                return result
            }
            if case .failure(let error)? = images[source] {
                let label = L10n.tr("Could not load image: %@ (%@)", source.name, error.localizedDescription)
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: size), .foregroundColor: color,
                    .paragraphStyle: paragraph,
                ]
                if !source.isRemoteHTTP { attrs[.link] = url }
                return NSAttributedString(string: label + "\n", attributes: attrs)
            }
            if source.isRemoteHTTP && !approvedRemoteImages.contains(source) {
                let token = Self.remoteImageToken(for: source)
                pendingRemoteImages[token] = source
                let label = L10n.tr("Remote image from %@ — Click to load", source.remoteHostDisplay)
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: size), .foregroundColor: color,
                    .paragraphStyle: paragraph,
                ]
                if let loadURL = URL(string: "\(Self.remoteImageLoadScheme)://\(token)") {
                    attrs[.link] = loadURL
                }
                return NSAttributedString(string: label + "\n", attributes: attrs)
            }
            let label = L10n.tr("Loading image: %@", source.name)
            if imageJobs[source] == nil {
                let directory = model?.cwd
                let files = model?.remoteFiles ?? UnavailableRemoteFiles()
                let allowRemote = approvedRemoteImages.contains(source)
                imageJobs[source] = Task { @MainActor [weak self] in
                    let result: Result<NSImage, Error>
                    do {
                        result = .success(try await AgentMarkdownImageLoader.load(
                            source, directory: directory, remote: remote,
                            files: files, allowRemoteFetch: allowRemote
                        ).nsImage)
                    } catch { result = .failure(error) }
                    guard !Task.isCancelled, let self else { return }
                    self.images[source] = result
                    self.imageJobs[source] = nil
                    for id in self.imageRows[source] ?? [] { self.imageVersions[id, default: 0] += 1 }
                    if let last = self.lastRender {
                        self.apply(rows: last.rows, revision: last.revision, expanded: last.expanded, bodySize: last.size,
                                   foreground: last.color)
                    }
                }
            }
            return NSAttributedString(string: label + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: color,
                .paragraphStyle: paragraph, .link: url,
            ])
        }

        private static func remoteImageToken(for source: AgentMarkdownImage) -> String {
            var hash: UInt64 = 0xCBF2_9CE4_8422_2325
            for byte in (source.destination.absoluteString + "\0" + source.name).utf8 {
                hash ^= UInt64(byte)
                hash = hash.multipliedReportingOverflow(by: 0x100_0000_01B3).partialValue
            }
            return String(hash, radix: 16)
        }

        private typealias HistoryAnchor = TranscriptViewportAnchor

        private func captureHistoryAnchor(validIDs: Set<UInt64>) -> HistoryAnchor? {
            guard let text, let scroll = text.enclosingScrollView,
                  let storage = text.textContentStorage?.textStorage, storage.length > 0 else { return nil }
            text.textLayoutManager?.textViewportLayoutController.layoutViewport()
            let point = NSPoint(x: text.textContainerOrigin.x + 1,
                               y: max(text.textContainerOrigin.y + 1, scroll.contentView.bounds.minY + 1))
            let hit = text.characterIndexForInsertion(at: point)
            guard hit != NSNotFound else { return nil }
            let index = min(storage.length - 1, hit)
            var start = 0
            for row in placed {
                defer { start += row.length }
                guard start + row.length > index, validIDs.contains(row.mark.id) else { continue }
                let character = max(0, index - start)
                guard let y = Self.historyCharacterY(start + character, in: text) else { return nil }
                return HistoryAnchor(id: row.mark.id, character: character, offset: y - scroll.contentView.bounds.minY)
            }
            return nil
        }

        private func characterLocation(for anchor: TranscriptViewportAnchor) -> Int? {
            guard let index = placed.firstIndex(where: { $0.mark.id == anchor.id }) else { return nil }
            return placed.prefix(index).reduce(0) { $0 + $1.length }
                + min(anchor.character, max(0, placed[index].length - 1))
        }

        private func contentEndY() -> CGFloat? {
            guard let text, let length = text.textContentStorage?.textStorage?.length else { return nil }
            guard length > 0 else { return text.frame.maxY }
            guard let layout = text.textLayoutManager, let content = layout.textContentManager,
                  let location = content.location(content.documentRange.location, offsetBy: length - 1),
                  let range = NSTextRange(location: location, end: location) else { return nil }
            layout.ensureLayout(for: range)
            return layout.textLayoutFragment(for: location).map {
                // Fragment coordinates start inside the top inset. Keep the matching
                // bottom inset visible when the user reaches the native document end.
                $0.layoutFragmentFrame.maxY + 2 * text.textContainerInset.height
            }
        }

        static func historyCharacterY(_ index: Int, in text: NSTextView) -> CGFloat? {
            guard let layout = text.textLayoutManager, let content = layout.textContentManager,
                  let location = content.location(content.documentRange.location, offsetBy: index),
                  let range = NSTextRange(location: location, end: location) else { return nil }
            layout.ensureLayout(for: range)
            var y: CGFloat?
            layout.enumerateTextSegments(in: range, type: .standard, options: .rangeNotRequired) { _, frame, _, _ in
                y = frame.minY + text.textContainerOrigin.y
                return false
            }
            return y ?? layout.textLayoutFragment(for: location).map { $0.layoutFragmentFrame.minY + text.textContainerInset.height }
        }

        private static func openness(of row: AgentTranscriptRow, _ expanded: Expanded) -> Int {
            switch row {
            case .tools(let group):
                var bits = (expanded.groups[group.first?.id ?? 0] ?? false) ? 1 : 0
                for (i, m) in group.enumerated()
                where expanded.tools[m.id] ?? expanded.reasoning[m.id] ?? false {
                    bits |= 1 << min(i + 1, 30)
                }
                return bits
            case .reasoning(let m):
                return (expanded.reasoning[m.id] ?? false) ? 1 : 0
            case .plan(let m):
                return (expanded.plans[m.id] ?? m.plan?.defaultExpanded ?? false) ? 1 : 0
            case .subtasks(let m):
                var bits = (expanded.subtasks[m.id] ?? false) ? 1 : 0
                for task in m.subtasks?.tasks ?? [] {
                    let key = AgentStreamModel.subtaskKey(m.id, task.id)
                    if expanded.subtaskDetails[key] ?? false { bits |= 1 << (task.id + 1) }
                    if expanded.subtaskInstructions[key] ?? false { bits |= 1 << (task.id + 5) }
                }
                return bits
            default:
                return 0
            }
        }

        private static func size(of row: AgentTranscriptRow) -> Int {
            switch row {
            case .user(let m), .assistant(let m), .notice(let m), .plan(let m), .subtasks(let m), .error(let m), .reasoning(let m):
                m.text.utf8.count
            case .tools(let g):
                g.count + g.reduce(0) { $0 + $1.images.count }
            }
        }

        private static func plan(of row: AgentTranscriptRow) -> AgentTaskPlan? {
            if case .plan(let message) = row { return message.plan }
            return nil
        }

        private static func deliveryStatus(of row: AgentTranscriptRow) -> AgentStreamMessage.DeliveryStatus? {
            if case .user(let message) = row { return message.deliveryStatus }
            return nil
        }

        private static func subtasks(of row: AgentTranscriptRow) -> AgentSubtasks? {
            if case .subtasks(let message) = row { return message.subtasks }
            return nil
        }

        ///
        private static func render(
            _ row: AgentTranscriptRow, expanded: Expanded, bodySize: CGFloat, foreground: NSColor,
            attention: CollapsedAttention,
            notification: TranscriptRowSnapshot.Notification?,
            details: (String, Bool) -> (Bool, URL?),
            image: (AgentMarkdownImage, NSMutableParagraphStyle) -> NSAttributedString
        ) -> NSAttributedString {
            let muted = foreground.withAlphaComponent(0.62)
            switch row {
            case .user(let m):
                let p = NSMutableParagraphStyle()
                p.alignment = .right
                p.paragraphSpacing = 12
                p.lineSpacing = 2
                p.firstLineHeadIndent = 80
                p.headIndent = 80
                let out = NSMutableAttributedString(attributedString: blocks(of: m.text, size: bodySize, color: foreground, paragraph: p,
                              background: NSColor.textColor.withAlphaComponent(0.07), image: image, details: details))
                if let status = m.deliveryStatus {
                    out.append(plain(status.label, size: bodySize - 2, color: muted, paragraph: p))
                }
                return out
            case .assistant(let m):
                return blocks(of: m.text, size: bodySize, color: foreground, paragraph: body(), background: nil, image: image, details: details)
            case .reasoning(let m):
                let open = expanded.reasoning[m.id] ?? false
                let head = switchLine(open ? L10n.tr("Collapse reasoning") : L10n.tr("Reasoning"), to: .reasoning(m.id),
                                      size: bodySize - 2, color: muted)
                guard open else { return head }
                let all = NSMutableAttributedString(attributedString: head)
                all.append(plain(m.text, size: bodySize - 2, color: muted, paragraph: quoteStyle()))
                return all
            case .notice(let m):
                if let title = m.browserActivity {
                    let out = NSMutableAttributedString()
                    if let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: "Browser")?
                        .withSymbolConfiguration(.init(pointSize: bodySize - 3, weight: .regular))?
                        .withSymbolConfiguration(.init(paletteColors: [muted])) {
                        let attachment = NSTextAttachment()
                        attachment.image = globe
                        out.append(NSAttributedString(attachment: attachment))
                        out.append(NSAttributedString(string: " "))
                    }
                    out.append(plain(title, size: bodySize - 2, color: muted, paragraph: body()))
                    out.addAttribute(.paragraphStyle, value: body(), range: NSRange(location: 0, length: out.length))
                    return out
                }
                if let team = m.teamMessage {
                    let out = NSMutableAttributedString(attributedString: plain(
                        L10n.tr("Team message · ") + team.kind + (team.status.map { " · " + $0 } ?? ""),
                        size: bodySize - 2, color: team.isFailure ? NSColor(AppTheme.stateWaiting) : muted, paragraph: body()))
                    out.append(plain(team.source, size: bodySize - 3, color: muted, paragraph: body()))
                    out.append(blocks(of: team.body, size: bodySize - 2, color: foreground, paragraph: body(), background: nil,
                                      image: image, details: details, prefix: "team-body"))
                    out.append(plain(AgentTeamMessage.provenance + (team.needsReview ? L10n.tr(" · Result unverified") : ""),
                                     size: bodySize - 3, color: muted, paragraph: body()))
                    out.append(blocks(of: team.details, size: bodySize - 2, color: muted, paragraph: body(), background: nil,
                                      image: image, details: details, prefix: "team-record"))
                    return out
                }
                if let notification {
                    let mark = notification.isFailure ? "! " : notification.symbol == "checkmark.circle" ? "✓ " : "○ "
                    let color: NSColor = notification.isFailure ? NSColor(AppTheme.stateFailed) : muted
                    let out = NSMutableAttributedString(attributedString: plain(mark + notification.title, size: bodySize - 2, color: color, paragraph: body()))
                    out.append(plain(notification.summary, size: bodySize - 2, color: foreground, paragraph: quoteStyle()))
                    return out
                }
                return plain(m.text, size: bodySize - 2, color: muted, paragraph: body())
            case .subtasks(let m):
                guard let batch = m.subtasks else { return NSAttributedString() }
                let open = expanded.subtasks[m.id] ?? false
                let title = batch.tasks.count == 1
                    ? L10n.tr("Subsession · %@ · %@", batch.tasks[0].title, batch.tasks[0].status.label)
                    : L10n.tr("Subsession · %@", batch.summary)
                let out = NSMutableAttributedString(attributedString: switchLine(title, to: .subtasks(m.id), size: bodySize - 2, color: muted))
                guard open else {
                    if let failure = batch.tasks.first(where: { $0.status == .failed })?.failureSummary {
                        out.append(plain(failure, size: bodySize - 2, color: muted, paragraph: quoteStyle()))
                    }
                    return out
                }
                for task in batch.tasks {
                    let key = AgentStreamModel.subtaskKey(m.id, task.id)
                    let taskOpen = batch.tasks.count == 1 || (expanded.subtaskDetails[key] ?? false)
                    if batch.tasks.count > 1 {
                        out.append(switchLine("\(task.title) · \(task.status.label)", to: .subtask(m.id, task.id), size: bodySize - 2, color: muted, indent: 12))
                    }
                    guard taskOpen else {
                        if let failure = task.failureSummary {
                            out.append(plain(failure, size: bodySize - 2, color: muted, paragraph: quoteStyle()))
                        }
                        continue
                    }
                    if !task.result.isEmpty {
                        out.append(blocks(of: task.result, size: bodySize - 2, color: foreground, paragraph: quoteStyle(), background: nil, image: image, details: details, prefix: "subtask-\(task.id)"))
                    } else {
                        let text = task.status == .running ? "Running subsession…" : task.status == .completed ? "Subsession finished without returning a message." : task.status == .interrupted ? "Subsession stopped without returning a result." : "No result yet."
                        out.append(plain(text, size: bodySize - 2, color: muted, paragraph: quoteStyle()))
                    }
                    if !task.prompt.isEmpty {
                        out.append(switchLine("Task Description", to: .subtaskInstructions(m.id, task.id), size: bodySize - 2, color: muted, indent: 12))
                        if expanded.subtaskInstructions[key] ?? false {
                            out.append(plain(task.prompt, size: bodySize - 2, color: muted, paragraph: quoteStyle()))
                        }
                    }
                }
                return out
            case .plan(let m):
                guard let plan = m.plan else { return NSAttributedString(string: "") }
                let open = expanded.plans[m.id] ?? plan.defaultExpanded
                let title = (plan.isComplete ? "Task Completed" : "Task Progress") + " · \(plan.completedCount)/\(plan.steps.count) " + (open ? "⌃" : "⌄")
                let out = NSMutableAttributedString(attributedString: switchLine(title, to: .plan(m.id), size: bodySize - 1, color: foreground))
                if open, let explanation = plan.explanation {
                    out.append(plain(explanation, size: bodySize - 2, color: muted, paragraph: quoteStyle()))
                }
                let steps = open ? plan.steps : (plan.current ?? plan.steps.first(where: { $0.status == .pending })).map { [$0] } ?? []
                for step in steps {
                    let mark = step.status == .completed ? "✓ " : step.status == .inProgress ? "◉ " : "○ "
                    let label = step.status == .inProgress ? L10n.tr(" · In progress") : ""
                    out.append(plain(mark + step.step + label, size: bodySize - 2,
                                     color: step.status == .completed ? muted : foreground, paragraph: quoteStyle()))
                }
                return out
            case .error(let m):
                return plain(m.text, size: bodySize - 2, color: NSColor(AgentPaneStyle.current.attention), paragraph: body())
            case .tools(let group):
                return tools(group, attention: attention, expanded: expanded, bodySize: bodySize, foreground: foreground, image: image)
            }
        }

        private static func tools(
            _ group: [AgentStreamMessage], attention: CollapsedAttention, expanded: Expanded, bodySize: CGFloat, foreground: NSColor,
            image: (AgentMarkdownImage, NSMutableParagraphStyle) -> NSAttributedString
        ) -> NSAttributedString {
            let muted = foreground.withAlphaComponent(0.62)
            let key = group.first?.id ?? 0
            let open = expanded.groups[key] ?? false
            let headline = open ? "Collapse" : AgentStreamModel.headline(for: group)
            let label = open ? nil : attention.label
            let title = headline + (label.map { " · " + $0 } ?? "")
            let out = NSMutableAttributedString(
                attributedString: switchLine(title, to: .group(key), size: bodySize - 2, color: muted)
            )
            if let label {
                let range = NSRange(location: (title as NSString).length - (label as NSString).length,
                                    length: (label as NSString).length)
                out.addAttributes([.foregroundColor: NSColor(attention.kind == .failed ? AppTheme.stateFailed : AppTheme.stateWaiting),
                                   .font: NSFont.monospacedDigitSystemFont(ofSize: bodySize - 2, weight: .medium)], range: range)
            }
            // Captured images are results, so keep them visible when the activity
            // log is collapsed. Reuse the Markdown image loader and preview.
            for reference in group.flatMap(\.images) {
                if let source = reference.markdownImage { out.append(image(source, body())) }
            }
            guard open else { return out }
            for m in group {
                if m.role == .reasoning {
                    guard !AgentStreamModel.isBlankThought(m) else { continue }
                    let thinking = expanded.reasoning[m.id] ?? false
                    out.append(switchLine(L10n.tr("· Reasoning: ") + firstLine(m.text.trimmingCharacters(in: .whitespacesAndNewlines)),
                                          to: .reasoning(m.id), size: bodySize - 2, color: muted, indent: 12))
                    if thinking {
                        out.append(plain(m.text, size: bodySize - 2, color: muted, paragraph: quoteStyle()))
                    }
                    continue
                }
                guard let tool = m.tool else { continue }
                let signal = AgentStreamModel.toolSignal(tool)
                let mark = switch signal {
                case .failed: "✗ "
                case .approval: L10n.tr("Approval required · ")
                case .question: L10n.tr("Question · ")
                default: "· "
                }
                let title = mark + ToolDisplayName.title(tool.name) + (tool.summary.isEmpty ? "" : "：" + ToolDisplayName.summary(firstLine(tool.summary), name: tool.name))
                out.append(switchLine(title, to: .tool(m.id), size: bodySize - 2,
                                      color: signal == .failed ? NSColor(AppTheme.stateFailed) : signal != nil ? NSColor(AppTheme.stateWaiting) : muted, indent: 12))
                guard expanded.tools[m.id] ?? false else { continue }
                let detail = TranscriptRowSnapshot.ToolCall.detail(name: tool.name, summary: tool.summary,
                                                                   rawArguments: tool.rawArguments, output: tool.output)
                guard !detail.isEmpty else { continue }
                out.append(NSAttributedString(string: detail + "\n", attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: bodySize - 2, weight: .regular),
                    .foregroundColor: muted, .paragraphStyle: quoteStyle(),
                    .backgroundColor: NSColor.textColor.withAlphaComponent(0.05),
                ]))
            }
            return out
        }

        private static func firstLine(_ s: String) -> String {
            s.components(separatedBy: "\n").first ?? s
        }

        private static func switchLine(
            _ title: String, to toggle: Toggle, size: CGFloat, color: NSColor, indent: CGFloat = 0
        ) -> NSAttributedString {
            let p = body()
            p.paragraphSpacing = 4
            p.paragraphSpacingBefore = 4
            p.firstLineHeadIndent = indent
            p.headIndent = indent
            var attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: color, .paragraphStyle: p,
            ]
            if let url = TranscriptTextView.url(for: toggle) { attrs[.link] = url }
            return NSAttributedString(string: title + "\n", attributes: attrs)
        }

        private static func quoteStyle() -> NSMutableParagraphStyle {
            let p = body()
            p.firstLineHeadIndent = 20
            p.headIndent = 20
            return p
        }

        private static func body() -> NSMutableParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacing = 10
            p.lineSpacing = 2
            return p
        }

        private static func plain(
            _ s: String, size: CGFloat, color: NSColor, paragraph: NSParagraphStyle
        ) -> NSAttributedString {
            NSAttributedString(string: s + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: color,
                .paragraphStyle: paragraph,
            ])
        }

        private static func setBoundarySpacing(_ text: NSMutableAttributedString, before: CGFloat? = nil, after: CGFloat? = nil) {
            guard text.length > 0 else { return }
            let string = text.string as NSString
            func set(_ index: Int, before: CGFloat?, after: CGFloat?) {
                let p = (text.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)?
                    .mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                if let before { p.paragraphSpacingBefore = before }
                if let after { p.paragraphSpacing = max(0, after - p.lineSpacing) }
                text.addAttribute(.paragraphStyle, value: p, range: string.paragraphRange(for: NSRange(location: index, length: 0)))
            }
            if let before { set(0, before: before, after: nil) }
            if let after { set(text.length - 1, before: nil, after: after) }
        }

        private static func blocks(
            of source: String, size: CGFloat, color: NSColor,
            paragraph: NSMutableParagraphStyle, background: NSColor?,
            image: (AgentMarkdownImage, NSMutableParagraphStyle) -> NSAttributedString,
            details: (String, Bool) -> (Bool, URL?) = { _, fallback in (fallback, nil) },
            prefix: String = "body"
        ) -> NSAttributedString {
            let out = NSMutableAttributedString()
            let parsed = AgentMarkdown.parse(source)
            for (index, block) in parsed.enumerated() {
                let start = out.length
                switch block {
                case .details(let value):
                    let key = prefix + ".\(index)"
                    let (open, link) = details(key, value.defaultExpanded)
                    let heading = NSMutableAttributedString(attributedString: inline(
                        (open ? "▾ " : "▸ ") + value.summary,
                        font: .systemFont(ofSize: size), color: color, paragraph: paragraph,
                        background: background))
                    if let link { heading.addAttribute(.link, value: link, range: NSRange(location: 0, length: heading.length)) }
                    out.append(heading)
                    if open {
                        let p = paragraph.mutableCopy() as! NSMutableParagraphStyle
                        p.firstLineHeadIndent += 16
                        p.headIndent += 16
                        out.append(blocks(of: value.body, size: size, color: color, paragraph: p,
                                          background: background, image: image, details: details, prefix: key))
                    }
                case .image(let source):
                    out.append(image(source, paragraph))
                case .fileCitation(let citation):
                    let card = NSMutableAttributedString(attachment: AgentFileCardAttachment(citation: citation))
                    card.addAttributes([.link: citation.url, .toolTip: citation.path, .paragraphStyle: paragraph],
                                       range: NSRange(location: 0, length: card.length))
                    card.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph]))
                    out.append(card)
                case .heading(let level, let text):
                    let p = paragraph.mutableCopy() as! NSMutableParagraphStyle
                    p.paragraphSpacingBefore = 8
                    out.append(inline(text, font: .systemFont(ofSize: size + CGFloat(max(0, 4 - level)), weight: .semibold),
                                      color: color, paragraph: p, background: background))
                case .visualization(let source):
                    out.append(inline(L10n.tr("[Interactive preview: %@](%@)", source.name, source.url.absoluteString),
                                      font: .systemFont(ofSize: size), color: color,
                                      paragraph: paragraph, background: background))
                case .paragraph(let text):
                    out.append(inline(text, font: .systemFont(ofSize: size), color: color,
                                      paragraph: paragraph, background: background))
                case .code(let text), .flowchart(let text, _):
                    let p = paragraph.mutableCopy() as! NSMutableParagraphStyle
                    p.firstLineHeadIndent = 10
                    p.headIndent = 10
                    out.append(NSAttributedString(string: text + "\n", attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular),
                        .foregroundColor: color, .paragraphStyle: p,
                        .backgroundColor: NSColor.textColor.withAlphaComponent(0.06),
                    ]))
                case .bullets(let items):
                    for item in items {
                        out.append(inline("• " + item, font: .systemFont(ofSize: size), color: color,
                                          paragraph: listStyle(paragraph), background: background))
                    }
                case .ordered(let start, let items):
                    for (i, item) in items.enumerated() {
                        out.append(inline("\(start + i). " + item, font: .systemFont(ofSize: size),
                                          color: color, paragraph: listStyle(paragraph), background: background))
                    }
                case .quote(let text):
                    let p = listStyle(paragraph)
                    out.append(inline(text, font: .systemFont(ofSize: size), color: color.withAlphaComponent(0.75),
                                      paragraph: p, background: background))
                case .rule:
                    out.append(plain("———", size: size, color: color.withAlphaComponent(0.3), paragraph: paragraph))
                case .table(let head, let rows):
                    let columns = max(head.count, rows.map(\.count).max() ?? 0)
                    let width = max(120, min(220, 640 / CGFloat(max(1, columns))))
                    let p = paragraph.mutableCopy() as! NSMutableParagraphStyle
                    p.tabStops = (1...max(1, columns)).map {
                        NSTextTab(textAlignment: .left, location: width * CGFloat($0), options: [:])
                    }
                    p.defaultTabInterval = width
                    p.paragraphSpacing = 2
                    func row(_ cells: [String], bold: Bool) -> NSAttributedString {
                        let line = NSMutableAttributedString()
                        for (i, cell) in cells.enumerated() {
                            if i > 0 {
                                line.append(NSAttributedString(string: "\t", attributes: [.paragraphStyle: p]))
                            }
                            let piece = inline(cell, font: bold
                                ? .systemFont(ofSize: size, weight: .semibold) : .systemFont(ofSize: size),
                                color: color, paragraph: p, background: background)
                            line.append(piece.attributedSubstring(from: NSRange(location: 0, length: max(0, piece.length - 1))))
                        }
                        line.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: p]))
                        return line
                    }
                    out.append(row(head, bold: true))
                    for r in rows { out.append(row(r, bold: false)) }
                }
                if out.length > start {
                    let piece = NSMutableAttributedString(attributedString: out.attributedSubstring(from: NSRange(location: start, length: out.length - start)))
                    let previousComponent = index > 0 && AgentContentSpacing.isComponent(parsed[index - 1])
                    let nextComponent = index + 1 < parsed.count && AgentContentSpacing.isComponent(parsed[index + 1])
                    let component = AgentContentSpacing.isComponent(block)
                    setBoundarySpacing(piece, before: previousComponent || component ? 0 : nil,
                                       after: component || nextComponent ? AgentContentSpacing.component : nil)
                    out.replaceCharacters(in: NSRange(location: start, length: out.length - start), with: piece)
                }
            }
            if out.length == 0 { return plain("", size: size, color: color, paragraph: paragraph) }
            return out
        }

        private static func listStyle(_ base: NSMutableParagraphStyle) -> NSMutableParagraphStyle {
            let p = base.mutableCopy() as! NSMutableParagraphStyle
            p.paragraphSpacing = 3
            p.firstLineHeadIndent = 8
            p.headIndent = 20
            return p
        }

        private static func inline(
            _ source: String, font: NSFont, color: NSColor,
            paragraph: NSParagraphStyle, background: NSColor?
        ) -> NSAttributedString {
            let parsed = AgentMarkdown.inline(source)
            let out = NSMutableAttributedString()
            for run in parsed.runs {
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
                ]
                if let background { attrs[.backgroundColor] = background }
                if let intent = run.inlinePresentationIntent {
                    if intent.contains(.stronglyEmphasized) {
                        attrs[.font] = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
                    }
                    if intent.contains(.code) {
                        attrs[.font] = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
                        attrs[.backgroundColor] = NSColor.textColor.withAlphaComponent(0.08)
                    }
                }
                if let link = run.link {
                    attrs[.link] = link
                    attrs[.foregroundColor] = NSColor.linkColor
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attrs))
            }
            out.append(NSAttributedString(string: "\n", attributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
            ]))
            return out
        }
    }
}
