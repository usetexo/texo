import AppKit
import SwiftUI

/// Fixture bridge for standalone controller and legacy-scroll comparisons.
/// The production transcript uses TranscriptTableView, never this representable.
struct TranscriptScrollKeeper: NSViewRepresentable {
    let model: any TranscriptScrollSubject
    var jumpTicket: Int = 0
    var revision: UInt64 = 0
    var history: TranscriptHistoryScroll? = nil
    var bottomEdge: TranscriptBottomEdge? = nil
    var revealEnd: (() -> Void)? = nil
    var revealRow: ((UInt64) -> Void)? = nil

    func makeCoordinator() -> Keeper {
        Keeper(model: model, history: history, bottomEdge: bottomEdge,
               revealEnd: revealEnd, revealRow: revealRow)
    }

    func makeNSView(context: NSViewRepresentableContext<Self>) -> NSView {
        let view = TranscriptLayoutMarker()
        let keeper = context.coordinator
        view.onGeometryChange = { [weak view, weak keeper] in
            guard let view, let keeper else { return }
            keeper.adopt(from: view)
            keeper.geometryChanged()
        }
        return view
    }

    func updateNSView(_ view: NSView, context: NSViewRepresentableContext<Self>) {
        context.coordinator.adopt(from: view)
        context.coordinator.contentChanged(revision: revision)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Keeper) { coordinator.stop() }

    @MainActor
    final class Keeper {
        private let model: any TranscriptScrollSubject
        private let history: TranscriptHistoryScroll?
        private let bottomEdge: TranscriptBottomEdge?
        private let revealEnd: (() -> Void)?
        private let revealRow: ((UInt64) -> Void)?
        private weak var scroller: NSScrollView?
        private var controller: TranscriptScrollController?

        init(model: any TranscriptScrollSubject, history: TranscriptHistoryScroll? = nil,
             bottomEdge: TranscriptBottomEdge? = nil, revealEnd: (() -> Void)? = nil,
             revealRow: ((UInt64) -> Void)? = nil) {
            self.model = model
            self.history = history
            self.bottomEdge = bottomEdge
            self.revealEnd = revealEnd
            self.revealRow = revealRow
        }

        func adopt(from view: NSView) {
            guard view.window != nil else { stop(); return }
            guard let found = view.enclosingScrollView, found !== scroller else { return }
            stop()
            scroller = found
            let edge = bottomEdge
            let owner = TranscriptScrollController(model: model, atBottom: { [weak found, weak edge] in
                guard let found else { return false }
                if let edge { return edge.isVisible(in: found) }
                return found.contentView.bounds.maxY >= (found.documentView?.frame.maxY ?? .infinity) - 2
            })
            controller = owner
            owner.captureAnchor = { [weak history] in history?.captureAnchor() }
            owner.anchorY = { [weak history] anchor in history?.clipY(for: anchor.id) }
            owner.anchorExists = { [weak model] id in
                (model as? AgentStreamModel)?.rows.contains(where: { $0.id == id }) ?? true
            }
            owner.revealAnchor = { [weak self] anchor in self?.revealRow?(anchor.id) }
            owner.revealEnd = { [weak self] in self?.revealEnd?() }
            owner.endY = { [weak found, weak edge] in
                guard let found else { return nil }
                // Non-lazy native documents may supply their exact extent.
                guard let edge else { return found.contentView.documentRect.maxY }
                return edge.endY(in: found)
            }
            history?.controller = owner
            edge?.onGeometryChange = { [weak owner] in owner?.geometryChanged() }
            owner.watch(found)
        }

        func noteJump(_ ticket: Int) { controller?.contentChanged() }
        func contentChanged(revision: UInt64) { controller?.contentChanged(revision: revision) }
        func geometryChanged() { controller?.geometryChanged() }
        func stop() {
            controller?.stop()
            if history?.controller === controller { history?.controller = nil }
            controller = nil
            scroller = nil
        }
    }
}
