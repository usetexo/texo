import AppKit
import SwiftUI

@MainActor
protocol TranscriptViewportGeometry: AnyObject {
    func endY(in scroll: NSScrollView) -> CGFloat?
    func clipY(for id: UInt64) -> CGFloat?
    func viewportOffset(for id: UInt64) -> CGFloat?
    func captureAnchor() -> TranscriptViewportAnchor?
}

/// Message geometry shared by normal reading, tab restoration, and history prepend.
@MainActor
final class TranscriptHistoryScroll {
    private let markers = NSMapTable<NSNumber, NSView>.strongToWeakObjects()
    weak var controller: TranscriptScrollController?
    weak var nativeGeometry: (any TranscriptViewportGeometry)?
    var isRestoring: Bool { controller?.isRestoring ?? false }

    func register(_ view: TranscriptLayoutMarker, id: UInt64) {
        let key = NSNumber(value: id)
        if view.window != nil || markers.object(forKey: key)?.window == nil {
            markers.setObject(view, forKey: key)
        }
        view.onGeometryChange = { [weak self, weak view] in
            guard let self, let view else { return }
            if view.window != nil { self.markers.setObject(view, forKey: key) }
            else if self.markers.object(forKey: key) === view { self.markers.removeObject(forKey: key) }
            self.controller?.geometryChanged()
        }
        controller?.geometryChanged()
    }

    /// Position in the same coordinate space as NSClipView.bounds.
    func clipY(for id: UInt64) -> CGFloat? {
        if let nativeGeometry { return nativeGeometry.clipY(for: id) }
        guard let view = markers.object(forKey: NSNumber(value: id)), view.window != nil,
              let clip = view.enclosingScrollView?.contentView else { return nil }
        return view.convert(.zero, to: clip).y
    }

    func viewportOffset(for id: UInt64) -> CGFloat? {
        if let nativeGeometry { return nativeGeometry.viewportOffset(for: id) }
        guard let view = markers.object(forKey: NSNumber(value: id)),
              let scroll = view.enclosingScrollView, let y = clipY(for: id) else { return nil }
        return y - scroll.contentView.bounds.minY
    }

    func captureAnchor() -> TranscriptViewportAnchor? {
        if let nativeGeometry { return nativeGeometry.captureAnchor() }
        let candidates = markers.keyEnumerator().allObjects.compactMap { key -> TranscriptViewportAnchor? in
            guard let key = key as? NSNumber, let offset = viewportOffset(for: key.uint64Value) else { return nil }
            return TranscriptViewportAnchor(id: key.uint64Value, offset: offset)
        }
        return candidates.filter { $0.offset <= 0 }.max { $0.offset < $1.offset }
            ?? candidates.min { $0.offset < $1.offset }
    }


}

struct TranscriptHistoryMarker: NSViewRepresentable {
    let id: UInt64
    let history: TranscriptHistoryScroll

    func makeNSView(context: NSViewRepresentableContext<Self>) -> TranscriptLayoutMarker {
        let view = TranscriptLayoutMarker()
        history.register(view, id: id)
        return view
    }

    func updateNSView(_ view: TranscriptLayoutMarker, context: NSViewRepresentableContext<Self>) {
        history.register(view, id: id)
    }
}
