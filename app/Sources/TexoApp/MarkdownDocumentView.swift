import TexoCore
import AppKit
import SwiftUI

///
///
///
///
struct MarkdownDocumentView: NSViewRepresentable {
    let text: String

    @Environment(\.openURL) private var openURL

    nonisolated static let style = AgentProseStyle(
        bodySize: 13, lineSpacing: 0, blockSpacing: 9, itemSpacing: 3,
        foreground: AppTheme.text, strongWeight: nil, typeface: .system)

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true

        let view = AgentProseTextView()
        view.lazyLayout = true
        view.layoutManager?.allowsNonContiguousLayout = true
        view.textContainerInset = NSSize(width: 10, height: 10)
        view.autoresizingMask = [.width]
        view.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: 10)
        scroll.documentView = view

        context.coordinator.view = view
        context.coordinator.watch(scroll)
        view.onOpen = { openURL($0) }
        context.coordinator.show(text)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: NSViewRepresentableContext<Self>) {
        context.coordinator.view?.onOpen = { openURL($0) }
        context.coordinator.show(text)
    }

    func makeCoordinator() -> Keeper { Keeper() }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Keeper) {
        coordinator.stop()
    }

    nonisolated static func build(_ text: String) -> AgentProse.Built {
        var built = AgentProse.build(AgentMarkdown.parse(text), style: style, tables: true)
        built.text = fixedFonts(built.text)
        return built
    }

    ///
    nonisolated static func fixedFonts(_ text: NSAttributedString) -> NSAttributedString {
        let source = text.string as NSString
        let out = NSMutableAttributedString()
        var start = 0
        while start < source.length {
            let probe = min(source.length, start + 32 * 1024)
            let end = probe >= source.length
                ? source.length
                : NSMaxRange(source.paragraphRange(for: NSRange(location: probe, length: 0)))
            let piece = NSMutableAttributedString(
                attributedString: text.attributedSubstring(
                    from: NSRange(location: start, length: end - start)))
            piece.fixAttributes(in: NSRange(location: 0, length: piece.length))
            out.append(piece)
            start = end
        }
        return out
    }

    private struct Handoff: @unchecked Sendable { let built: AgentProse.Built }

    @MainActor
    final class Keeper {
        weak var view: AgentProseTextView?
        private var source: String?
        private var job: Task<Void, Never>?
        private var token: NSObjectProtocol?

        static let syncLimit = 64 * 1024

        func show(_ text: String) {
            guard text != source else { return }
            source = text
            job?.cancel()
            if text.utf8.count <= Self.syncLimit, let view {
                view.apply(MarkdownDocumentView.build(text))
                view.scroll(.zero)
                return
            }
            view?.apply(AgentProse.Built(
                text: NSAttributedString(string: L10n.tr("Laying out document…"), attributes: [
                    .font: NSFont.systemFont(ofSize: MacType.list),
                    .foregroundColor: NSColor(AppTheme.mutedText),
                ]),
                decorations: []))
            job = Task { @MainActor [weak self] in
                let built = await Task.detached(priority: .userInitiated) {
                    Handoff(built: MarkdownDocumentView.build(text))
                }.value.built
                guard let self, !Task.isCancelled, self.source == text, let view = self.view
                else { return }
                view.apply(built)
                view.scroll(.zero)
            }
        }

        func watch(_ scroll: NSScrollView) {
            scroll.contentView.postsBoundsChangedNotifications = true
            token = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: scroll.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let view = self?.view else { return }
                    view.needsLayout = true
                }
            }
        }

        func stop() {
            job?.cancel()
            if let token { NotificationCenter.default.removeObserver(token) }
            token = nil
        }
    }
}
